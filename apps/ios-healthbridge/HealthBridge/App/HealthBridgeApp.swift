import SwiftUI
import UIKit
import Combine

@main
struct HealthBridgeApp: App {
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
                    host.model.hideProcessingResults()
                    host.model.scheduleResultCacheExpiry()
                }
                .modifier(RelayForegroundPolling(model: host.model, scenePhase: scenePhase, isFixture: host.isFixture))
        }
        .onChange(of: scenePhase, initial: true) { _, newPhase in
            host.setRelayForegroundActive(newPhase == .active)
            if newPhase != .active { host.model.hideProcessingResults() }
            guard newPhase == .active,
                  ProcessInfo.processInfo.arguments.contains("--ui-test-state") == false else {
                return
            }
            host.scheduleForegroundSyncIfNeeded()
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
    static let shared = ProtectedAppHost(prepare: { signal in
        try await AppModel.prepareProductionStores(stopSignal: signal)
    })
    static let lockedSyncMessage = "受保护数据暂不可用，请解锁手机后重试同步。"
    @Published private(set) var model: AppModel
    let isFixture: Bool
    private let build: @MainActor () -> AppModel
    private let dataAvailable: @MainActor () -> Bool
    private var relayForegroundActive = false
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
    private var foregroundTaskToken: UInt64 = 0
    init(stateName: String?, build: @escaping @MainActor () -> AppModel = { .production() },
         dataAvailable: @escaping @MainActor () -> Bool = { UIApplication.shared.isProtectedDataAvailable }) {
        isFixture = stateName != nil
        self.build = build
        self.dataAvailable = dataAvailable
        prepareStores = nil
        assemble = { try AppModel.assembleProduction(prepared: $0) }
        model = stateName.map(AppModel.uiTest(stateName:)) ?? build()
        observeProtection()
    }

    init(prepare: @escaping @Sendable (SyncPauseState) async throws -> PreparedProductionStores,
         assemble: @escaping @MainActor (PreparedProductionStores) throws -> AppModel = { try AppModel.assembleProduction(prepared: $0) },
         dataAvailable: @escaping @MainActor () -> Bool = { UIApplication.shared.isProtectedDataAvailable }) {
        isFixture = false
        build = { .unavailable() }
        self.dataAvailable = dataAvailable
        prepareStores = prepare
        self.assemble = assemble
        model = .preparing()
        observeProtection()
    }

    private func observeProtection() {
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

    func prepareProtectedStoresIfNeeded() async -> Bool {
        if isFixture { return true }
        await waitForProtectionEvents()
        guard !Task.isCancelled, dataAvailable(), !protectedDataStopSignal.isPaused(), !protectionEvents.snapshot().unavailable else { return false }
        if model.isAvailable { return true }
        guard let prepareStores else { reopenProtectedStores(); return model.isAvailable }
        if let prepareTask {
            let generation = taskGeneration
            let epoch = taskLockEpoch
            let ready = await prepareTask.value
            if !ready, generation != preparationGeneration || epoch != protectionEvents.snapshot().epoch,
               !Task.isCancelled, dataAvailable(), !protectedDataStopSignal.isPaused() {
                return await prepareProtectedStoresIfNeeded()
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
                    readyModel.startNetworkMonitoring()
                    return true
                } catch {
                    await prepared.close()
                    throw error
                }
            } catch {
                let transient = generation != self.preparationGeneration || epoch != self.protectionEvents.snapshot().epoch
                    || !self.dataAvailable() || signal.isPaused()
                    || error as? HealthStateStoreError == .protectedDataUnavailable
                self.model = transient ? .preparing() : .unavailable()
                return false
            }
        }
        prepareTask = task
        return await task.value
    }

    func syncFromShortcut() async -> String {
        guard dataAvailable(), !protectedDataStopSignal.isPaused() else { return Self.lockedSyncMessage }
        if prepareStores != nil {
            guard await prepareProtectedStoresIfNeeded() else {
                return dataAvailable() && !protectedDataStopSignal.isPaused() ? await model.syncFromShortcut() : Self.lockedSyncMessage
            }
        } else { reopenProtectedStores() }
        let message = await model.syncFromShortcut()
        return dataAvailable() && !protectedDataStopSignal.isPaused() ? message : Self.lockedSyncMessage
    }

    func setRelayForegroundActive(_ active: Bool) {
        if !active { unlockRetryTask?.cancel(); unlockRetryTask = nil }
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
              dataAvailable(), !protectedDataStopSignal.isPaused(), !protectionEvents.snapshot().unavailable else { return }
        let generation = foregroundActivationGeneration
        foregroundTaskToken &+= 1
        let token = foregroundTaskToken
        foregroundSyncTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.foregroundTaskToken == token { self.foregroundSyncTask = nil } }
            guard await self.prepareProtectedStoresIfNeeded(), !Task.isCancelled,
                  self.relayForegroundActive, generation == self.foregroundActivationGeneration,
                  self.dataAvailable(), !self.protectedDataStopSignal.isPaused(), self.pendingForegroundSync else { return }
            self.pendingForegroundSync = false
            await self.model.syncOnForeground()
        }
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
        if prepareStores == nil { reopenProtectedStores() }
        scheduleForegroundSyncIfNeeded()
        model.scheduleResultCacheExpiry()
        scheduleUnlockRetryIfNeeded(epoch: epoch)
    }
    private func scheduleUnlockRetryIfNeeded(epoch: UInt64) {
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
