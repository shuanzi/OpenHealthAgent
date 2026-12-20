import SwiftUI
import UIKit
import Combine

@MainActor
final class HealthBridgeAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        if !ProcessInfo.processInfo.arguments.contains("--ui-test-state") {
            OneShotRefresh.install(on: ProtectedAppHost.shared)
            ProtectedAppHost.shared.installLaunchBackgroundObservers()
        }
        return true
    }
}

@main
struct HealthBridgeApp: App {
    @UIApplicationDelegateAdaptor(HealthBridgeAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var host: ProtectedAppHost

    @MainActor
    init() {
        let arguments = ProcessInfo.processInfo.arguments
        let stateName: String?
        if let marker = arguments.firstIndex(of: "--ui-test-state"),
           arguments.indices.contains(marker + 1) {
            stateName = arguments[marker + 1]
        } else {
            stateName = nil
        }
        _host = StateObject(wrappedValue: stateName.map { ProtectedAppHost(stateName: $0) } ?? .shared)
    }

    var body: some Scene {
        WindowGroup {
            RootView(model: host.model)
                .onAppear {
                    host.model.startNetworkMonitoring()
                }
                .onDisappear { host.model.stopNetworkMonitoring() }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                    host.model.clearDailyCache()
                    host.model.hideProcessingResults()
                    host.model.scheduleResultCacheExpiry()
                }
                .modifier(RelayForegroundPolling(model: host.model, scenePhase: scenePhase, isFixture: host.isFixture))
        }
        .onChange(of: scenePhase, initial: true) { _, newPhase in
            host.handleScenePhaseChanged(newPhase)
        }
    }
}

struct RelayForegroundPolling: ViewModifier {
    @ObservedObject var model: AppModel
    let scenePhase: ScenePhase
    let isFixture: Bool

    func body(content: Content) -> some View {
        content.task(id: ForegroundPollSchedule(modelID: ObjectIdentifier(model), scenePhase: scenePhase,
            pacedUploadUntil: model.sessionProgress.pacedUploadUntil,
            rateLimitedUntil: model.sessionProgress.rateLimitedUntil)) {
            guard scenePhase == .active, !isFixture else { return }
            while !Task.isCancelled {
                let interval = model.nextForegroundPollInterval()
                if interval > 0 {
                    do { try await Task.sleep(for: .seconds(interval)) } catch { return }
                }
                guard !Task.isCancelled, UIApplication.shared.isProtectedDataAvailable else { continue }
                // A new deadline restarts the sleeper, not the pass that just published it.
                // Scene/protection changes cancel the model's actual collection/HTTP work.
                await Task { @MainActor in await model.foregroundPollWake() }.value
            }
        }
    }
}

struct ForegroundPollSchedule: Equatable {
    let modelID: ObjectIdentifier
    let scenePhase: ScenePhase
    let pacedUploadUntil: Date?
    let rateLimitedUntil: Date?
}


private final class ProtectedDataEvents: @unchecked Sendable {
    struct Event: Sendable { let unavailable: Bool; let epoch: UInt64; let sequence: UInt64 }
    let signal = SyncPauseState()
    let stream: AsyncStream<Event>
    private let continuation: AsyncStream<Event>.Continuation
    private let lock = NSLock()
    private var epoch: UInt64 = 0
    private var sequence: UInt64 = 0
    private var unavailable = false

    init() {
        (stream, continuation) = AsyncStream<Event>.makeStream()
    }
    func record(unavailable: Bool) {
        lock.lock(); defer { lock.unlock() }
        self.unavailable = unavailable
        if unavailable { epoch &+= 1 }
        sequence &+= 1
        signal.setPaused(unavailable)
        continuation.yield(Event(unavailable: unavailable, epoch: epoch, sequence: sequence))
    }
    func snapshot() -> Event {
        lock.lock(); defer { lock.unlock() }
        return Event(unavailable: unavailable, epoch: epoch, sequence: sequence)
    }
    func finish() { continuation.finish() }
}

@MainActor
final class ProtectedAppHost: ObservableObject {
    static let shared: ProtectedAppHost = {
        let journal = SyncJournal { try AppModel.productionRoot(nil) }
        let delivery = BackgroundDeliveryCoordinator(healthStore: HealthStoreAdapter(),
            selectionStore: HealthSelectionStore(),
            closeBarrier: { await ProtectedAppHost.shared.waitForBackgroundCloseBarrier() }, runner: { trigger in
                await ProtectedAppHost.shared.runBackgroundSync(trigger: trigger)
            })
        return ProtectedAppHost(prepare: { signal in
            try await AppModel.prepareProductionStores(stopSignal: signal)
        }, assemble: { try AppModel.assembleProduction(prepared: $0, journal: journal) },
           backgroundDelivery: delivery, launchJournal: journal)
    }()
    static let lockedSyncMessage = "受保护数据暂不可用，请解锁手机后重试同步。"
    @Published private(set) var model: AppModel {
        didSet {
            oldValue.onBackgroundDeliveryStateChanged = nil
            oldValue.onRelayDrained = nil
            oldValue.onRelayBacklog = nil
            observeModelActivity()
        }
    }
    let isFixture: Bool
    private let build: @MainActor () -> AppModel
    private let dataAvailable: @MainActor () -> Bool
    @Published private var relayForegroundActive = false
    private let protectionEvents = ProtectedDataEvents()
    private var protectedDataStopSignal: SyncPauseState { protectionEvents.signal }
    private var protectionEventTask: Task<Void, Never>?
    private var unlockRetryTask: Task<Void, Never>?
    private var unlockRetryToken: UInt64 = 0
    private var processedProtectionSequence: UInt64 = 0
    private var protectionWaiters: [(UInt64, CheckedContinuation<Void, Never>)] = []
    private var protectedDataObservers: Set<AnyCancellable> = []
    private let prepareStores: (@Sendable (SyncPauseState) async throws -> PreparedProductionStores)?
    private let assemble: @MainActor (PreparedProductionStores) throws -> AppModel
    private var prepareTask: Task<Bool, Never>?
    private var preparationGeneration: UInt64 = 0
    private var taskGeneration: UInt64 = 0
    private var taskLockEpoch: UInt64 = 0
    private var foregroundActivationGeneration: UInt64 = 0
    private var pendingForegroundSync = false
    private var foregroundSyncTask: Task<Void, Never>?
    private var foregroundSyncTasks: [UInt64: Task<Void, Never>] = [:]
    private var foregroundTaskToken: UInt64 = 0
    private let backgroundTasks: any BackgroundTaskControlling
    private let backgroundDelivery: BackgroundDeliveryCoordinator?
    private let launchJournal: SyncJournal?
    private var journal: SyncJournal? { model.syncJournal ?? launchJournal }
    private var observerLog: (entry: SyncLogEntry, generation: Int)?
    var refresh: OneShotRefresh?
    private var backgroundSource: SyncLogEntry.Source?
    private var hasSeenForeground = false
    @Published private var activeBackgroundSyncCount = 0
    private var idleCloseTask: Task<Void, Never>?
    private var idleCloseTaskID = UIBackgroundTaskIdentifier.invalid
    private var idleCloseGeneration: UInt64 = 0
    private var modelActivityObserver: AnyCancellable?
    init(stateName: String?, build: @escaping @MainActor () -> AppModel = { .production() },
         dataAvailable: @escaping @MainActor () -> Bool = { UIApplication.shared.isProtectedDataAvailable },
         backgroundTasks: any BackgroundTaskControlling = UIApplicationBackgroundTaskController(),
         backgroundDelivery: BackgroundDeliveryCoordinator? = nil) {
        isFixture = stateName != nil
        self.build = build
        self.dataAvailable = dataAvailable
        self.backgroundTasks = backgroundTasks
        self.backgroundDelivery = backgroundDelivery
        prepareStores = nil
        launchJournal = nil
        assemble = { try AppModel.assembleProduction(prepared: $0) }
        model = stateName.map(AppModel.uiTest(stateName:)) ?? build()
        observeProtection()
    }

    init(prepare: @escaping @Sendable (SyncPauseState) async throws -> PreparedProductionStores,
         assemble: @escaping @MainActor (PreparedProductionStores) throws -> AppModel = { try AppModel.assembleProduction(prepared: $0) },
         dataAvailable: @escaping @MainActor () -> Bool = { UIApplication.shared.isProtectedDataAvailable },
         backgroundTasks: any BackgroundTaskControlling = UIApplicationBackgroundTaskController(),
         backgroundDelivery: BackgroundDeliveryCoordinator? = nil, launchJournal: SyncJournal? = nil) {
        self.launchJournal = launchJournal
        isFixture = false
        build = { .unavailable() }
        self.dataAvailable = dataAvailable
        self.backgroundTasks = backgroundTasks
        self.backgroundDelivery = backgroundDelivery
        prepareStores = prepare
        self.assemble = assemble
        model = .preparing()
        observeProtection()
    }

    private func diagnosticEntry(_ source: SyncLogEntry.Source) -> SyncLogEntry {
        let entry = SyncLogEntry(source: source, startedInForeground: relayForegroundActive)
        entry.foregroundSeen = hasSeenForeground
        entry.protectedDataAvailable = protectedDataReady
        entry.lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        entry.refreshAvailable = UIApplication.shared.backgroundRefreshStatus == .available
        switch UIApplication.shared.applicationState {
        case .active: entry.appState = .active
        case .inactive: entry.appState = .inactive
        case .background: entry.appState = .background
        @unknown default: entry.appState = .unknown
        }
        return entry
    }

    private func observeProtection() {
        backgroundDelivery?.onRevocation = { [weak self] in self?.refresh?.cancel() }
        backgroundDelivery?.onRegistration = { [weak self] registered, failures, errors in
            guard let self, self.model.isBackgroundRelayEligible else { return }
            let entry = self.diagnosticEntry(.registration)
            entry.registered = registered
            entry.registrationFailures = failures
            entry.registrationErrors = errors
            entry.status = failures == 0 ? .completed : .failed
            self.journal?.append(entry, available: self.protectedDataReady)
        }
        // One observer cycle spans debounce, the optional runner and the final close barrier.
        backgroundDelivery?.onCycleStart = { [weak self] in
            guard let self else { return }
            self.observerLog = (self.diagnosticEntry(.healthKitObserver), self.journal?.generation ?? 0)
        }
        backgroundDelivery?.onCycleFinish = { [weak self] outcome, callbacks, sawLockedError in
            guard let self, let log = self.observerLog else { return }
            self.observerLog = nil
            log.entry.observerCallbacks = callbacks
            self.record(log.entry, generation: log.generation, outcome: outcome, sawLockedError: sawLockedError)
        }
        observeModelActivity()
        if !isFixture {
            model.useProtectedDataStopSignal(protectedDataStopSignal)
            model.setRelayForegroundActive(false)
            let stream = protectionEvents.stream
            protectionEventTask = Task { @MainActor [weak self] in
                defer {
                    if let self {
                        let waiters = self.protectionWaiters
                        self.protectionWaiters.removeAll()
                        for (_, continuation) in waiters { continuation.resume() }
                    }
                }
                for await event in stream {
                    guard let self else { return }
                    await self.handleProtectedDataSignalChanged(unavailable: event.unavailable, epoch: event.epoch)
                    self.processedProtectionSequence = event.sequence
                    let ready = self.protectionWaiters.filter { $0.0 <= event.sequence }
                    self.protectionWaiters.removeAll { $0.0 <= event.sequence }
                    for (_, continuation) in ready { continuation.resume() }
                }
            }
            for (notification, stopped) in [
                (UIApplication.protectedDataWillBecomeUnavailableNotification, true),
                (UIApplication.protectedDataDidBecomeAvailableNotification, false)
            ] {
                let events = protectionEvents
                NotificationCenter.default.publisher(for: notification)
                    .sink { _ in events.record(unavailable: stopped) }.store(in: &protectedDataObservers)
            }
        }
    }

    private func observeModelActivity() {
        if !isFixture, let backgroundDelivery {
            model.onRelayDrained = { [weak self] readSelectedTypes in
                guard let self, let delivery = self.backgroundDelivery else { return }
                if readSelectedTypes || (delivery.shortcutRecoveryOnly && !self.model.isFamilyRelay) {
                    delivery.unlockRecoveryPending = false
                }
                if !delivery.unlockRecoveryPending { self.refresh?.cancel() }
            }
            model.onRelayBacklog = { [weak self] in self?.requestRefresh() }
            model.onBackgroundDeliveryStateChanged = { [weak backgroundDelivery] groups, eligible in
                backgroundDelivery?.syncRegistrations(for: groups, eligible: eligible)
            }
            if model.isAvailable { model.syncBackgroundDeliveryRegistration() }
        }
        modelActivityObserver = model.objectWillChange.sink { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.scheduleForegroundSyncIfNeeded()
                let closeGeneration = self.idleCloseGeneration
                if !self.relayForegroundActive, self.activeBackgroundSyncCount == 0, !self.model.isProtectedStoreBusy,
                   !self.isFixture, self.idleCloseTask == nil, await self.model.hasOpenProtectedStores,
                   closeGeneration == self.idleCloseGeneration {
                    self.ensureIdleStoreClosureIfNeeded(alreadyClosed: false)
                }
            }
        }
    }

    func installLaunchBackgroundObservers() {
        backgroundDelivery?.installLaunchObserversIfEligible()
        guard backgroundDelivery?.hasPersistedEligibility == true else { return }
        let entry = diagnosticEntry(.processLaunch)
        entry.refreshRegistered = refresh != nil
        entry.status = .completed
        // didFinishLaunching must not open the protected store. Flush after preparation or unlock.
        journal?.append(entry, available: false)
    }

    func prepareProtectedStoresIfNeeded(cancelPreparationOnCancellation: Bool = false) async -> Bool {
        if isFixture { return true }
        guard !Task.isCancelled else { return false }
        // A cancelled idle-close task may still be finishing its SQLite close. Do not reopen over it.
        if let idleCloseTask { await idleCloseTask.value }
        await waitForProtectionEvents()
        guard !Task.isCancelled, dataAvailable(), !protectedDataStopSignal.isPaused(), !protectionEvents.snapshot().unavailable else { return false }
        if model.isAvailable { return true }
        guard let prepareStores else { reopenProtectedStores(); return model.isAvailable }
        if let prepareTask {
            let generation = taskGeneration
            let epoch = taskLockEpoch
            let ready = await waitForPreparation(prepareTask, generation: generation,
                cancelOnCancellation: cancelPreparationOnCancellation)
            if !ready, generation != preparationGeneration || epoch != protectionEvents.snapshot().epoch,
               !Task.isCancelled, dataAvailable(), !protectedDataStopSignal.isPaused() {
                return await prepareProtectedStoresIfNeeded(cancelPreparationOnCancellation: cancelPreparationOnCancellation)
            }
            return ready
        }
        let generation = preparationGeneration
        let epoch = protectionEvents.snapshot().epoch
        taskGeneration = generation
        taskLockEpoch = epoch
        let signal = protectedDataStopSignal
        model = .preparing()
        let task = Task { @MainActor in
            defer { if self.taskGeneration == generation { self.prepareTask = nil } }
            let background = Task.detached(priority: .userInitiated) { try await prepareStores(signal) }
            do {
                let prepared = try await withTaskCancellationHandler {
                    try await background.value
                } onCancel: { background.cancel() }
                guard generation == self.preparationGeneration, epoch == self.protectionEvents.snapshot().epoch,
                      self.dataAvailable(), !signal.isPaused(), !Task.isCancelled else {
                    await prepared.close()
                    return false
                }
                do {
                    let readyModel = try self.assemble(prepared)
                    guard generation == self.preparationGeneration, epoch == self.protectionEvents.snapshot().epoch,
                          self.dataAvailable(), !signal.isPaused(), !Task.isCancelled else {
                        await prepared.close()
                        return false
                    }
                    readyModel.useProtectedDataStopSignal(signal)
                    readyModel.setRelayForegroundActive(self.relayForegroundActive)
                    self.model = readyModel
                    if readyModel.isBackgroundRelayEligible { self.journal?.flush() }
                    readyModel.startNetworkMonitoring()
                    return true
                } catch {
                    await prepared.close()
                    throw error
                }
            } catch {
                let transient = generation != self.preparationGeneration || epoch != self.protectionEvents.snapshot().epoch
                    || !self.dataAvailable() || signal.isPaused()
                    || Task.isCancelled || error is CancellationError
                    || error as? HealthStateStoreError == .protectedDataUnavailable
                self.model = transient ? .preparing() : .unavailable()
                return false
            }
        }
        prepareTask = task
        return await waitForPreparation(task, generation: generation, cancelOnCancellation: cancelPreparationOnCancellation)
    }

    private func waitForPreparation(_ task: Task<Bool, Never>, generation: UInt64,
                                    cancelOnCancellation: Bool) async -> Bool {
        let wait = ProtectedPreparationWait()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                wait.install(continuation)
                Task { @MainActor in wait.resolve(await task.value) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                // A caller may stop waiting without cancelling another owner's preparation.
                if !cancelOnCancellation { wait.resolve(false); return }
                guard let self else { wait.resolve(false); return }
                if self.relayForegroundActive {
                    // The foreground keeps the shared preparation; the expired caller detaches.
                    wait.resolve(false)
                } else {
                    if self.taskGeneration == generation, self.prepareTask != nil {
                        self.preparationGeneration &+= 1
                        task.cancel()
                    }
                    _ = await task.value // Includes closing unpublished prepared stores.
                    wait.resolve(false)
                }
            }
        }
    }

    private var protectedDataReady: Bool {
        dataAvailable() && !protectedDataStopSignal.isPaused() && !protectionEvents.snapshot().unavailable
    }

    private var requiresClosedProtectedStores: Bool { !relayForegroundActive || !protectedDataReady }

    func runBackgroundSync(trigger: BackgroundSyncTrigger) async -> BackgroundSyncOutcome {
        if trigger == .healthKitObserver, let observerLog {
            return await executeBackgroundSync(trigger: trigger, entry: observerLog.entry).outcome
        }
        return await backgroundSyncEnvelope(trigger: trigger).outcome
    }

    private func requestRefresh(firstLockedShortcut: Bool = false) {
        guard let refresh, let delivery = backgroundDelivery, delivery.hasPersistedEligibility,
              !model.isAvailable || model.isBackgroundRelayEligible else { return }
        // A foreground pass may establish real solo work after a locked shortcut.
        // Discard just the now-ineligible shortcut and reuse the system request.
        if model.isAvailable, !model.isFamilyRelay, delivery.shortcutRecoveryOnly, model.hasBackgroundResidualWork {
            delivery.unlockRecoveryPending = false
        }
        let generation = journal?.generation
        let entry = diagnosticEntry(.refreshRequest)
        // A repeat of the same shortcut may find its own request already queued.
        var onExisting: (@MainActor () -> Void)?
        if firstLockedShortcut {
            onExisting = { [weak self] in self?.backgroundDelivery?.preserveExistingRefresh() }
        }
        refresh.request(onExisting: onExisting) { [weak self] submitted in
            guard let self, self.journal?.generation == generation,
                  self.backgroundDelivery?.hasPersistedEligibility == true else { return }
            entry.status = submitted ? .completed : .failed
            self.journal?.append(entry, available: self.protectedDataReady)
        }
    }

    // The scheduler owns this execution window. Its expiration cancels this same worker.
    func startRefresh(completion: @escaping @MainActor (Bool) -> Void) -> Task<Void, Never> {
        Task { @MainActor in
            guard self.backgroundDelivery?.hasPersistedEligibility == true else {
                await self.waitForBackgroundCloseBarrier()
                completion(true)
                return
            }
            let result = await self.runBackgroundSync(trigger: .backgroundAppRefresh)
            if case .completed = result.status { completion(!Task.isCancelled) }
            else { completion(false) }
        }
    }

    func syncFromShortcut() async -> String {
        await backgroundSyncEnvelope(trigger: .shortcut).message
    }

    // Observer errors and cancellation during debounce never enter a sync envelope,
    // but still cannot release HealthKit's completion while background work owns SQLite.
    func waitForBackgroundCloseBarrier() async {
        guard requiresClosedProtectedStores else { return }
        repeat {
            await waitForProtectionEvents()
            guard requiresClosedProtectedStores else { return }
            if let preparation = prepareTask {
                if activeBackgroundSyncCount == 0 {
                    preparationGeneration &+= 1
                    preparation.cancel()
                }
                _ = await waitForPreparation(preparation, generation: taskGeneration, cancelOnCancellation: false)
            }
            for task in Array(foregroundSyncTasks.values) where requiresClosedProtectedStores {
                task.cancel()
                await task.value
            }
            await waitForBackgroundEnvelopes()
            await waitForProtectedStoreIdle()
        } while !Task.isCancelled && requiresClosedProtectedStores
            && (activeBackgroundSyncCount > 0 || model.isProtectedStoreBusy || prepareTask != nil || !foregroundSyncTasks.isEmpty)
        if Task.isCancelled, requiresClosedProtectedStores {
            await runUncancelledBackgroundCloseBarrier()
        }
        _ = await finishClosingProtectedStoresIfRequired(allowingCurrentEnvelope: false)
    }

    private func runUncancelledBackgroundCloseBarrier(allowingCurrentEnvelope: Bool = false) async {
        guard requiresClosedProtectedStores else { return }
        model.cancelActiveRelayWork()
        foregroundSyncTask?.cancel()
        repeat {
            await waitForProtectionEvents()
            guard requiresClosedProtectedStores else { return }
            if let preparation = prepareTask {
                preparationGeneration &+= 1
                preparation.cancel()
                _ = await preparation.value // Includes closing unpublished prepared stores.
            }
            for task in Array(foregroundSyncTasks.values) where requiresClosedProtectedStores {
                task.cancel()
                await task.value
            }
            await waitForBackgroundEnvelopes(ignoringCancellation: true, allowingCurrentEnvelope: allowingCurrentEnvelope)
            await waitForProtectedStoreIdle(ignoringCancellation: true)
        } while requiresClosedProtectedStores && (activeBackgroundSyncCount > (allowingCurrentEnvelope ? 1 : 0)
            || model.isProtectedStoreBusy || prepareTask != nil || !foregroundSyncTasks.isEmpty)
    }

    private func finishClosingProtectedStoresIfRequired(allowingCurrentEnvelope: Bool) async -> Bool {
        let allowedEnvelopes = allowingCurrentEnvelope ? 1 : 0
        while requiresClosedProtectedStores {
            await waitForProtectionEvents()
            guard requiresClosedProtectedStores else { return false }
            if activeBackgroundSyncCount > allowedEnvelopes || model.isProtectedStoreBusy
                || prepareTask != nil || !foregroundSyncTasks.isEmpty {
                await runUncancelledBackgroundCloseBarrier(allowingCurrentEnvelope: allowingCurrentEnvelope)
                continue
            }
            let hasOpenStores = await model.hasOpenProtectedStores
            guard requiresClosedProtectedStores else { return false }
            if processedProtectionSequence != protectionEvents.snapshot().sequence
                || activeBackgroundSyncCount > allowedEnvelopes || model.isProtectedStoreBusy
                || prepareTask != nil || !foregroundSyncTasks.isEmpty { continue }
            if !hasOpenStores { return true }
            await model.closeProtectedStores()
        }
        return false
    }

    private func record(_ entry: SyncLogEntry, generation: Int, outcome: BackgroundSyncOutcome,
                        sawLockedError: Bool = false) {
        guard let journal, journal.generation == generation, !model.removalActive, !model.requiresRemovalRetry else { return }
        // A locked cold launch cannot read the protected model. Only a persisted personal
        // subscription can provide evidence of the mode until preparation completes.
        let personal = model.isAvailable ? model.isRelayMode && model.syncState.relayDataMode == .personal
            : backgroundDelivery?.hasPersistedEligibility == true
        guard personal else { return }
        let blockedShortcut = entry.source == .shortcut && model.isAvailable && !model.isFamilyRelay
        let firstLockedShortcut = entry.source == .shortcut && backgroundDelivery?.unlockRecoveryPending == false
        let locked = outcome.status == .skippedLocked || sawLockedError
        if locked {
            if entry.source == .shortcut {
                if !blockedShortcut { backgroundDelivery?.deferLockedShortcut() }
            } else if entry.source == .healthKitObserver || backgroundDelivery?.shortcutRecoveryOnly != true
                        || (entry.source == .backgroundAppRefresh && backgroundDelivery?.hasIndependentRefresh == true) {
                backgroundDelivery?.unlockRecoveryPending = true
            }
        }
        switch outcome.status {
        case .completed:
            break
        case .skippedLocked where entry.startedCollection || entry.requests > 0 || entry.confirmed > 0:
            entry.status = .interrupted
        case .skippedIneligible where model.syncState.isPaused:
            entry.status = .paused
        default:
            entry.status = .init(outcome.status)
        }
        let residual = outcome.hasResidualWork || sawLockedError
        entry.hasResidualWork = residual
        journal.append(entry, available: protectedDataReady)
        // A refresh consumes its single opportunity. Busy callbacks alone never create work.
        if residual, !blockedShortcut, entry.source != .backgroundAppRefresh,
           outcome.status != .skippedBusy || sawLockedError,
           backgroundDelivery?.unlockRecoveryPending == true || model.hasBackgroundResidualWork {
            requestRefresh(firstLockedShortcut: firstLockedShortcut)
        }
        // Unlock may have arrived while the rejected invocation was closing stores.
        if locked, !blockedShortcut,
           entry.source == .healthKitObserver || entry.source == .shortcut,
           backgroundDelivery?.unlockRecoveryPending == true,
           protectedDataReady, !relayForegroundActive {
            scheduleUnlockRetryIfNeeded(epoch: protectionEvents.snapshot().epoch)
        }
    }

    private func backgroundSyncEnvelope(trigger: BackgroundSyncTrigger) async
        -> (outcome: BackgroundSyncOutcome, message: String) {
        let entry = diagnosticEntry(.init(trigger))
        let generation = journal?.generation ?? 0
        let result = await executeBackgroundSync(trigger: trigger, entry: entry)
        record(entry, generation: generation, outcome: result.outcome)
        return result
    }

    private func executeBackgroundSync(trigger: BackgroundSyncTrigger, entry: SyncLogEntry) async
        -> (outcome: BackgroundSyncOutcome, message: String) {
        guard protectedDataReady else {
            await waitForBackgroundCloseBarrier()
            return (.init(status: .skippedLocked, hasResidualWork: true), Self.lockedSyncMessage)
        }
        let enteredInForeground = relayForegroundActive
        let initialActivationGeneration = foregroundActivationGeneration
        var ownsEnvelope = false
        var didCloseProtectedStores = false
        defer {
            if ownsEnvelope {
                backgroundSource = nil
                activeBackgroundSyncCount -= 1
            }
            if relayForegroundActive && (pendingForegroundSync || !enteredInForeground
                || foregroundActivationGeneration != initialActivationGeneration) {
                pendingForegroundSync = true
                scheduleForegroundSyncIfNeeded()
            }
            ensureIdleStoreClosureIfNeeded(alreadyClosed: didCloseProtectedStores)
        }
        let wasBusy = activeBackgroundSyncCount > 0 || model.isBusy
        let busy = (outcome: BackgroundSyncOutcome(status: .skippedBusy, hasResidualWork: true),
                    message: "HealthBridge 正在执行其他操作，请稍后查看同步状态")
        if wasBusy {
            entry.busySource = backgroundSource ?? model.activeRelaySource
            if trigger == .shortcut || (relayForegroundActive && protectedDataReady) { return busy }
            // Rejected observers do not own a slot or cancel the existing idle-close lease.
            // Waiters must not count each other as running envelopes.
            repeat {
                await waitForBackgroundEnvelopes()
                await waitForProtectedStoreIdle()
            } while !Task.isCancelled && requiresClosedProtectedStores && (activeBackgroundSyncCount > 0 || model.isProtectedStoreBusy)
            if Task.isCancelled, requiresClosedProtectedStores {
                await runUncancelledBackgroundCloseBarrier()
            }
            didCloseProtectedStores = await finishClosingProtectedStoresIfRequired(allowingCurrentEnvelope: false)
            if !protectedDataReady { return (.init(status: .skippedLocked, hasResidualWork: true), Self.lockedSyncMessage) }
            if Task.isCancelled {
                return (.init(status: .interrupted, hasResidualWork: true), "同步已中断，请在 HealthBridge 查看进度")
            }
            return busy
        }
        backgroundSource = entry.source
        activeBackgroundSyncCount += 1
        ownsEnvelope = true
        cancelIdleStoreClosure()
        let result = await performBackgroundSync(trigger: trigger, entry: entry)
        if requiresClosedProtectedStores {
            if Task.isCancelled {
                await runUncancelledBackgroundCloseBarrier(allowingCurrentEnvelope: true)
            }
            didCloseProtectedStores = await finishClosingProtectedStoresIfRequired(allowingCurrentEnvelope: true)
        }
        if !protectedDataReady {
            return (.init(status: .skippedLocked, hasResidualWork: true), Self.lockedSyncMessage)
        }
        if Task.isCancelled {
            return (.init(status: .interrupted, hasResidualWork: true), "同步已中断，请在 HealthBridge 查看进度")
        }
        return result
    }

    private func performBackgroundSync(trigger: BackgroundSyncTrigger, entry: SyncLogEntry) async
        -> (outcome: BackgroundSyncOutcome, message: String) {
        guard activeBackgroundSyncCount == 1 else {
            return (.init(status: .skippedBusy, hasResidualWork: true),
                    "HealthBridge 正在执行其他操作，请稍后查看同步状态")
        }
        let ready = await prepareProtectedStoresIfNeeded(cancelPreparationOnCancellation: true)
        if Task.isCancelled {
            return (.init(status: .interrupted, hasResidualWork: true), "同步已中断，请在 HealthBridge 查看进度")
        }
        guard protectedDataReady else {
            return (.init(status: .skippedLocked, hasResidualWork: true), Self.lockedSyncMessage)
        }
        guard ready, model.isAvailable else {
            return (.init(status: .failed, hasResidualWork: true), "受保护的本机存储暂不可用，请稍后重试")
        }
        // A locked cold start knows only the subscription. Recheck the shortcut's family
        // scope before either recovery path reads HealthKit, without revoking solo observers.
        if trigger == .unlockRecovery || trigger == .backgroundAppRefresh,
           let delivery = backgroundDelivery, delivery.shortcutRecoveryOnly, !model.isFamilyRelay {
            // Resolve the scheduler handoff before deciding whose request would be revoked.
            await refresh?.settle()
            guard !Task.isCancelled, protectedDataReady else {
                return (.init(status: .interrupted, hasResidualWork: true), "同步已中断，请在 HealthBridge 查看进度")
            }
            if delivery.shortcutRecoveryOnly {
                let independent = delivery.hasIndependentRefresh
                delivery.unlockRecoveryPending = false
                if !independent { refresh?.cancel() }
                if trigger == .unlockRecovery || !independent {
                    return (.init(status: .skippedIneligible(shouldDeregister: false), hasResidualWork: false),
                            "请先在 HealthBridge 完成家庭配对")
                }
            }
        }
        // Keep the family-only wording at the shortcut entrance, outside observer eligibility.
        if model.isBusy { entry.busySource = model.activeRelaySource }
        if trigger == .shortcut, let message = model.shortcutSyncBlockMessage {
            let status: BackgroundSyncOutcome.Status = model.isBusy ? .skippedBusy : .skippedIneligible(shouldDeregister: true)
            return (.init(status: status, hasResidualWork: true), message)
        }
        guard model.isBackgroundRelayEligible else {
            return (.init(status: .skippedIneligible(shouldDeregister: true), hasResidualWork: true),
                    model.shortcutSyncBlockMessage ?? "请先在 HealthBridge 完成家庭配对")
        }
        guard !model.isBusy else {
            return (.init(status: .skippedBusy, hasResidualWork: true),
                    "HealthBridge 正在执行其他操作，请稍后查看同步状态")
        }
        let priorCallbacks = trigger == .healthKitObserver ? backgroundDelivery?.pendingCallbackCount : nil
        let collection = await model.runBackgroundRelayPass(entry: entry)
        let status: BackgroundSyncOutcome.Status
        if Task.isCancelled { status = .interrupted }
        else if !protectedDataReady { status = .skippedLocked }
        else if !model.isBackgroundRelayEligible { status = .skippedIneligible(shouldDeregister: true) }
        else if model.syncState.errorCategory != nil || model.syncState.relayLocalIssue != nil { status = .failed }
        else if collection == nil, model.collectionInterrupted { status = .interrupted }
        else { status = .completed(hasNewData: collection == .queriedSelectedTypes(hasNewData: true)) }
        // A later A2 failure changes the transport result, not which lock events
        // the completed HealthKit read covered. Keep any callbacks received since.
        if case .queriedSelectedTypes = collection, let priorCallbacks {
            backgroundDelivery?.acknowledgeLockErrors(inFirst: priorCallbacks)
        }
        let residual = model.hasBackgroundResidualWork || status == .interrupted || status == .skippedLocked || status == .failed
        return (.init(status: status, hasResidualWork: residual), model.shortcutSyncMessage(collection: collection))
    }

    func handleScenePhaseChanged(_ newPhase: ScenePhase) {
        setRelayForegroundActive(newPhase == .active)
        if newPhase == .active { scheduleForegroundSyncIfNeeded() }
        else { model.hideProcessingResults() }
        if newPhase == .background, activeBackgroundSyncCount == 0, !isFixture { scheduleIdleStoreClosure() }
        if newPhase == .background, hasSeenForeground, model.isBackgroundRelayEligible,
           let backgroundDelivery, backgroundDelivery.hasPersistedEligibility {
            let entry = diagnosticEntry(.sceneBackground)
            entry.status = .completed
            entry.mountedObservers = backgroundDelivery.mountedObserverCount
            entry.registered = backgroundDelivery.confirmedObserverCount
            journal?.append(entry, available: protectedDataReady)
        }
    }

    private func cancelIdleStoreClosure() {
        idleCloseTask?.cancel()
        if idleCloseTaskID != .invalid {
            backgroundTasks.endBackgroundTask(idleCloseTaskID)
            idleCloseTaskID = .invalid
        }
    }

    private func scheduleIdleStoreClosure() {
        cancelIdleStoreClosure()
        idleCloseGeneration &+= 1
        let generation = idleCloseGeneration
        let previous = idleCloseTask
        let foregroundTasks = Array(foregroundSyncTasks.values)
        idleCloseTaskID = backgroundTasks.beginBackgroundTask(withName: "HealthBridge.CloseStores") { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.idleCloseGeneration == generation else { return }
                self.cancelIdleStoreClosure()
            }
        }
        idleCloseTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.idleCloseGeneration == generation {
                    self.cancelIdleStoreClosure()
                    self.idleCloseTask = nil
                }
            }
            await previous?.value
            await self.waitForProtectionEvents()
            guard !Task.isCancelled, !self.relayForegroundActive, self.activeBackgroundSyncCount == 0 else { return }
            if let preparation = self.prepareTask {
                self.preparationGeneration &+= 1
                preparation.cancel()
                _ = await preparation.value
            }
            for task in foregroundTasks { await task.value }
            await self.waitForProtectedStoreIdle(includeResultOperation: true)
            guard !Task.isCancelled, !self.relayForegroundActive, self.activeBackgroundSyncCount == 0,
                  !self.model.isProtectedStoreBusy, self.prepareTask == nil, self.foregroundSyncTasks.isEmpty else { return }
            await self.model.closeProtectedStores()
        }
    }

    private func ensureIdleStoreClosureIfNeeded(alreadyClosed: Bool) {
        guard !alreadyClosed, !relayForegroundActive, activeBackgroundSyncCount == 0, !isFixture,
              idleCloseTask == nil || idleCloseTask?.isCancelled == true else { return }
        scheduleIdleStoreClosure()
    }

    private func waitForBackgroundEnvelopes(ignoringCancellation: Bool = false,
                                           allowingCurrentEnvelope: Bool = false) async {
        if ignoringCancellation {
            // AsyncStream.next() itself reacts to cancellation. Isolate this barrier's waiter
            // in an uncancelled task; foreground activation still releases it through its publisher.
            await Task { @MainActor in await self.waitForBackgroundEnvelopes(allowingCurrentEnvelope: allowingCurrentEnvelope) }.value
            return
        }
        let (events, sink) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observer = $activeBackgroundSyncCount.sink { _ in sink.yield(()) }
        let foreground = $relayForegroundActive.sink { _ in sink.yield(()) }
        let unlocked = NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)
            .sink { _ in sink.yield(()) }
        defer { observer.cancel(); foreground.cancel(); unlocked.cancel(); sink.finish() }
        var iterator = events.makeAsyncIterator()
        while activeBackgroundSyncCount > (allowingCurrentEnvelope ? 1 : 0), requiresClosedProtectedStores, !Task.isCancelled {
            guard await iterator.next() != nil else { return }
        }
    }

    private func waitForProtectedStoreIdle(includeResultOperation: Bool = false,
                                           ignoringCancellation: Bool = false) async {
        if ignoringCancellation {
            await Task { @MainActor in await self.waitForProtectedStoreIdle(includeResultOperation: includeResultOperation) }.value
            return
        }
        let (events, sink) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observer = model.objectWillChange.sink { _ in sink.yield(()) }
        let foreground = $relayForegroundActive.sink { _ in sink.yield(()) }
        let unlocked = NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)
            .sink { _ in sink.yield(()) }
        defer { observer.cancel(); foreground.cancel(); unlocked.cancel(); sink.finish() }
        var iterator = events.makeAsyncIterator()
        while model.isProtectedStoreBusy || (includeResultOperation && model.resultOperationActive),
              requiresClosedProtectedStores, !Task.isCancelled {
            guard await iterator.next() != nil else { return }
        }
    }

    func setRelayForegroundActive(_ active: Bool) {
        if active {
            hasSeenForeground = true
            cancelIdleStoreClosure()
            backgroundDelivery?.retryFailedRegistrations()
        }
        if !active, relayForegroundActive { unlockRetryTask?.cancel(); unlockRetryTask = nil }
        relayForegroundActive = active
        model.setRelayForegroundActive(active)
        guard !isFixture else { return }
        foregroundActivationGeneration &+= 1
        pendingForegroundSync = active
        foregroundSyncTask?.cancel()
        foregroundSyncTask = nil
    }

    func scheduleForegroundSyncIfNeeded() {
        guard !isFixture, relayForegroundActive, pendingForegroundSync, foregroundSyncTask == nil,
              activeBackgroundSyncCount == 0, !model.isBusy,
              dataAvailable(), !protectedDataStopSignal.isPaused(), !protectionEvents.snapshot().unavailable else { return }
        let generation = foregroundActivationGeneration
        foregroundTaskToken &+= 1
        let token = foregroundTaskToken
        foregroundSyncTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.foregroundSyncTasks.removeValue(forKey: token)
                if self.foregroundTaskToken == token { self.foregroundSyncTask = nil }
            }
            guard !Task.isCancelled else { return }
            guard await self.prepareProtectedStoresIfNeeded(), !Task.isCancelled,
                  self.relayForegroundActive, generation == self.foregroundActivationGeneration,
                  self.dataAvailable(), !self.protectedDataStopSignal.isPaused(), self.pendingForegroundSync,
                  self.activeBackgroundSyncCount == 0, !self.model.isBusy else { return }
            self.pendingForegroundSync = false
            await self.model.syncOnForeground()
        }
        foregroundSyncTasks[token] = foregroundSyncTask
    }

    private func waitForProtectionEvents() async {
        while processedProtectionSequence != protectionEvents.snapshot().sequence {
            let sequence = protectionEvents.snapshot().sequence
            await withCheckedContinuation { protectionWaiters.append((sequence, $0)) }
        }
    }

    private func handleProtectedDataSignalChanged(unavailable: Bool, epoch: UInt64) async {
        if unavailable {
            unlockRetryTask?.cancel()
            unlockRetryTask = nil
            preparationGeneration &+= 1
            if taskLockEpoch < epoch { prepareTask?.cancel() }
            foregroundSyncTask?.cancel()
            foregroundSyncTask = nil
            model.setRelayProtectedDataAvailable(false)
            #if DEBUG
            model.invalidateRM5USBCredential()
            #endif
            await model.closeProtectedStores()
            return
        }
        let available = dataAvailable() && !protectionEvents.snapshot().unavailable
        protectedDataStopSignal.setPaused(!available)
        model.setRelayProtectedDataAvailable(available)
        guard available else { return }
        journal?.flush()
        if prepareStores == nil { reopenProtectedStores() }
        scheduleForegroundSyncIfNeeded()
        model.scheduleResultCacheExpiry()
        scheduleUnlockRetryIfNeeded(epoch: epoch)
    }
    #if DEBUG
    func waitForUnlockRecovery() async {
        await waitForProtectionEvents()
        await unlockRetryTask?.value
    }
    #endif

    private func scheduleUnlockRetryIfNeeded(epoch: UInt64) {
        if !relayForegroundActive, backgroundDelivery?.unlockRecoveryPending == true {
            guard unlockRetryTask == nil, activeBackgroundSyncCount == 0 else { return }
            unlockRetryToken &+= 1
            let token = unlockRetryToken
            unlockRetryTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { if self.unlockRetryToken == token { self.unlockRetryTask = nil } }
                await self.waitForProtectionEvents()
                guard !Task.isCancelled, self.protectedDataReady, self.protectionEvents.snapshot().epoch == epoch,
                      !self.relayForegroundActive, self.backgroundDelivery?.unlockRecoveryPending == true else { return }
                let identifier = self.backgroundTasks.beginBackgroundTask(withName: "HealthBridge.UnlockRecovery") { [weak self] in
                    Task { @MainActor in
                        if self?.unlockRetryToken == token { self?.unlockRetryTask?.cancel() }
                    }
                }
                guard identifier != .invalid else { return }
                let deadline = Task { @MainActor in
                    do { try await Task.sleep(for: .seconds(20)) } catch { return }
                    if self.unlockRetryToken == token { self.unlockRetryTask?.cancel() }
                }
                defer {
                    deadline.cancel()
                    self.backgroundTasks.endBackgroundTask(identifier)
                }
                _ = await self.runBackgroundSync(trigger: .unlockRecovery)
            }
            return
        }
        unlockRetryTask?.cancel()
        unlockRetryTask = nil
        guard model.isAvailable else { return }
        let targetModel = model
        unlockRetryToken &+= 1
        let token = unlockRetryToken
        unlockRetryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.unlockRetryToken == token { self.unlockRetryTask = nil } }
            let snapshot = self.protectionEvents.snapshot()
            guard !Task.isCancelled, self.dataAvailable(), !self.protectedDataStopSignal.isPaused(),
                  !snapshot.unavailable, snapshot.epoch == epoch, self.model === targetModel else { return }
            await targetModel.retryRelayCollectionIfNeeded()
        }
    }
    deinit {
        protectionEvents.finish()
        unlockRetryTask?.cancel()
        protectionEventTask?.cancel()
        prepareTask?.cancel()
        foregroundSyncTask?.cancel()
        for task in foregroundSyncTasks.values { task.cancel() }
        idleCloseTask?.cancel()
    }
    func reopenProtectedStores() {
        guard prepareStores == nil else { return }
        guard !isFixture, !model.isAvailable, dataAvailable(), !protectedDataStopSignal.isPaused() else { return }
        model.stopNetworkMonitoring()
        model = build()
        model.useProtectedDataStopSignal(protectedDataStopSignal)
        model.setRelayForegroundActive(relayForegroundActive)
        model.startNetworkMonitoring()
    }
}

@MainActor
private final class ProtectedPreparationWait {
    private var result: Bool?
    private var continuation: CheckedContinuation<Bool, Never>?

    func install(_ continuation: CheckedContinuation<Bool, Never>) {
        if let result { continuation.resume(returning: result) }
        else { self.continuation = continuation }
    }

    func resolve(_ result: Bool) {
        guard self.result == nil else { return }
        self.result = result
        continuation?.resume(returning: result)
        continuation = nil
    }
}
