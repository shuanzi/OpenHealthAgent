import Foundation
import HealthKit
import OSLog
import UIKit

enum BackgroundSyncTrigger: Equatable, Sendable {
    case shortcut, healthKitObserver, backgroundAppRefresh, unlockRecovery
}

struct BackgroundSyncOutcome: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case completed(hasNewData: Bool)
        case skippedLocked
        case skippedIneligible(shouldDeregister: Bool)
        case skippedBusy
        case interrupted
        case failed
    }

    let status: Status
    let hasResidualWork: Bool
}

protocol BackgroundTaskControlling: Sendable {
    @MainActor func beginBackgroundTask(
        withName name: String, expirationHandler: @escaping @Sendable () -> Void
    ) -> UIBackgroundTaskIdentifier
    @MainActor func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier)
}

struct UIApplicationBackgroundTaskController: BackgroundTaskControlling {
    @MainActor func beginBackgroundTask(
        withName name: String, expirationHandler: @escaping @Sendable () -> Void
    ) -> UIBackgroundTaskIdentifier {
        UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: expirationHandler)
    }

    @MainActor func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) {
        UIApplication.shared.endBackgroundTask(identifier)
    }
}

// The runner owns execution, cancellation propagation, protected-store closure and foreground handoff.
typealias BackgroundSyncRunner = @Sendable (BackgroundSyncTrigger) async -> BackgroundSyncOutcome

@MainActor
final class BackgroundDeliveryCoordinator {
    private enum State { case idle, debouncing, running }
    private struct Observer {
        let sentinel: BackgroundSentinel
        let cancellation: any HealthObserverQueryCancelling
    }
    private struct DeliveryRegistration {
        let sampleType: HKSampleType
        // nil retains an attempted registration whose system result is uncertain after an error.
        var frequency: HKUpdateFrequency?
    }

    private let healthStore: any HealthBackgroundDelivering
    private let selectionStore: HealthSelectionStore
    private let backgroundTasks: any BackgroundTaskControlling
    private let debounceDuration: Duration
    private let softDeadlineDuration: Duration
    private let runner: BackgroundSyncRunner
    var onCycleStart: (@MainActor () -> Void)?
    var onCycleFinish: (@MainActor (BackgroundSyncOutcome, Int, Bool) -> Void)?
    var onRevocation: (@MainActor () -> Void)?
    var onRegistration: (@MainActor (Int, Int, [SyncLogEntry.RegistrationError]) -> Void)?
    private var retryTarget: [BackgroundSentinel]?
    var unlockRecoveryPending: Bool {
        get { selectionStore.unlockRecoveryPending }
        set { selectionStore.setUnlockRecoveryPending(newValue) }
    }
    var hasIndependentRefresh: Bool { selectionStore.backgroundDeliveryState == .enabledPendingShortcutWithExistingRefresh }
    var shortcutRecoveryOnly: Bool { selectionStore.backgroundDeliveryState == .enabledPendingShortcut || hasIndependentRefresh }
    func preserveExistingRefresh() {
        if selectionStore.backgroundDeliveryState == .enabledPendingShortcut {
            selectionStore.setBackgroundDeliveryState(.enabledPendingShortcutWithExistingRefresh)
        }
    }
    func deferLockedShortcut() { selectionStore.setUnlockRecoveryPending(true, shortcutOnly: true) }
    var hasPersistedEligibility: Bool { selectionStore.backgroundDeliveryEligible }
    nonisolated private let closeBarrier: (@Sendable () async -> Void)?
    nonisolated private let logger = Logger(subsystem: "local.openhealthagent.HealthBridge", category: "BackgroundSync")
    nonisolated private let callbackInbox = BackgroundObserverInbox()
    private var observers: [String: Observer] = [:]
    private var deliveryRegistrations: [String: DeliveryRegistration] = [:]
    var mountedObserverCount: Int { observers.count }
    var pendingCallbackCount: Int { callbackInbox.count }
    func acknowledgeLockErrors(inFirst count: Int) {
        callbackInbox.acknowledgeLockErrors(inFirst: count)
    }
    var confirmedObserverCount: Int {
        observers.filter { id, observer in deliveryRegistrations[id]?.frequency == observer.sentinel.frequency }.count
    }
    private var confirmedDisabledIdentifiers: Set<String> = []
    private var registrationGeneration: UInt64 = 0
    private var registrationTask: Task<Void, Never>?
    private var state = State.idle
    private var syncTask: Task<Void, Never>?
    private var softDeadlineTask: Task<Void, Never>?
    private var backgroundTaskID = UIBackgroundTaskIdentifier.invalid
    private var runGeneration: UInt64 = 0
    private var cancellationRequested = false

    init(
        healthStore: any HealthBackgroundDelivering,
        selectionStore: HealthSelectionStore,
        backgroundTasks: any BackgroundTaskControlling = UIApplicationBackgroundTaskController(),
        debounceDuration: Duration = .seconds(2),
        softDeadlineDuration: Duration = .seconds(20),
        closeBarrier: (@Sendable () async -> Void)? = nil,
        runner: @escaping BackgroundSyncRunner
    ) {
        self.healthStore = healthStore
        self.selectionStore = selectionStore
        self.backgroundTasks = backgroundTasks
        self.debounceDuration = debounceDuration
        self.softDeadlineDuration = softDeadlineDuration
        self.closeBarrier = closeBarrier
        self.runner = runner
    }

    deinit {
        for observer in observers.values { observer.cancellation.cancel() }
    }

    func installLaunchObserversIfEligible() {
        let core = selectionStore.selectedGroups().intersection(HealthDataGroup.coreGroups)
        let authorization = selectionStore.authorizationStates()
        if selectionStore.backgroundDeliveryEligible, !core.isEmpty,
           core.allSatisfy({ authorization[$0] != .notRequested }) {
            // Defaults only justify receiving the launch event. Class A state must
            // confirm eligibility before any persistent healthd registration changes.
            installObservers(for: HealthDataCatalog.backgroundSentinels(for: core))
        } else if selectionStore.backgroundDeliveryState != .clean {
            requestDisableAll()
        }
    }

    func syncRegistrations(for groups: Set<HealthDataGroup>, eligible: Bool) {
        let target = HealthDataCatalog.backgroundSentinels(for: groups)
        guard eligible, !target.isEmpty else {
            if observers.isEmpty, deliveryRegistrations.isEmpty,
               selectionStore.backgroundDeliveryState == .clean, registrationTask == nil { return }
            requestDisableAll()
            return
        }
        registrationGeneration &+= 1
        installObservers(for: target)
        retryTarget = nil
        if !selectionStore.backgroundDeliveryEligible { selectionStore.setBackgroundDeliveryState(.enabled) }
        enqueueRegistrationUpdate(target: target, disableAll: false)
    }

    func retryFailedRegistrations() {
        guard let target = retryTarget, hasPersistedEligibility, registrationTask == nil else { return }
        retryTarget = nil
        registrationGeneration &+= 1
        enqueueRegistrationUpdate(target: target, disableAll: false)
    }

    private func installObservers(for target: [BackgroundSentinel]) {
        let targetIDs = Set(target.map(\.sampleType.identifier))
        for identifier in observers.keys.sorted() where !targetIDs.contains(identifier) {
            observers.removeValue(forKey: identifier)?.cancellation.cancel()
        }
        for sentinel in target {
            let identifier = sentinel.sampleType.identifier
            if observers[identifier]?.sentinel.frequency == sentinel.frequency { continue }
            observers.removeValue(forKey: identifier)?.cancellation.cancel()
            let cancellation = healthStore.executeObserver(for: sentinel.sampleType) { [weak self] completion, error in
                guard let self else { completion(); return }
                self.receiveObserverUpdate(completionHandler: completion, error: error)
            }
            observers[identifier] = Observer(sentinel: sentinel, cancellation: cancellation)
        }
    }

    // Synchronous callers revoke the mirror and live queries before yielding to HealthKit.
    func requestDisableAll() {
        _ = startDisablingAll()
    }

    func disableAll() async {
        _ = startDisablingAll()
        await waitForRegistrationUpdates()
    }

    // A superseded queue entry is not a completed deregistration. Follow its replacement,
    // but let the caller stop waiting without cancelling HealthKit's independent work.
    func waitForRegistrationUpdates() async {
        while let task = registrationTask {
            let generation = registrationGeneration
            guard await BackgroundTaskWait.wait(for: task) else {
                logger.warning("background_delivery_wait_interrupted")
                return
            }
            if generation == registrationGeneration { return }
        }
    }

    private func startDisablingAll() -> Task<Void, Never> {
        registrationGeneration &+= 1
        for observer in observers.values { observer.cancellation.cancel() }
        observers.removeAll()
        retryTarget = nil
        selectionStore.setBackgroundDeliveryState(.disablePending)
        onRevocation?()
        return enqueueRegistrationUpdate(target: [], disableAll: true)
    }

    @discardableResult
    private func enqueueRegistrationUpdate(target: [BackgroundSentinel], disableAll: Bool) -> Task<Void, Never> {
        let generation = registrationGeneration
        let previous = registrationTask
        let task = Task { [self] in
            // Never let an earlier in-flight enable finish after a later disable operation.
            await previous?.value
            guard generation == registrationGeneration else { return }
            await updateRegistrations(target: target, disableAll: disableAll, generation: generation)
            if generation == registrationGeneration { registrationTask = nil }
        }
        registrationTask = task
        return task
    }

    private func updateRegistrations(target: [BackgroundSentinel], disableAll: Bool, generation: UInt64) async {
        guard generation == registrationGeneration else { return }
        if disableAll {
            for identifier in deliveryRegistrations.keys { deliveryRegistrations[identifier]?.frequency = nil }
            do {
                try await healthStore.disableAllBackgroundDelivery()
                deliveryRegistrations.removeAll()
                confirmedDisabledIdentifiers.formUnion(
                    HealthDataCatalog.backgroundSentinels(for: HealthDataGroup.coreGroups).map(\.sampleType.identifier))
                if generation == registrationGeneration { selectionStore.setBackgroundDeliveryState(.clean) }
            } catch { logger.warning("background_delivery_disable_all_failed") }
            guard generation == registrationGeneration else { return }
            return
        }

        let targetIDs = Set(target.map(\.sampleType.identifier))
        // healthd persists subscriptions across process death; the in-memory cache cannot
        // tell us which unselected types an interrupted previous process left enabled.
        var managedTypes = Dictionary(uniqueKeysWithValues:
            HealthDataCatalog.backgroundSentinels(for: HealthDataGroup.coreGroups)
                .map { ($0.sampleType.identifier, $0.sampleType) })
        for (identifier, registration) in deliveryRegistrations { managedTypes[identifier] = registration.sampleType }
        for identifier in managedTypes.keys.sorted()
        where !targetIDs.contains(identifier) && !confirmedDisabledIdentifiers.contains(identifier) {
            guard generation == registrationGeneration else { return }
            guard let sampleType = managedTypes[identifier] else { continue }
            deliveryRegistrations[identifier] = DeliveryRegistration(sampleType: sampleType, frequency: nil)
            do {
                try await healthStore.disableBackgroundDelivery(for: sampleType)
                deliveryRegistrations.removeValue(forKey: identifier)
                confirmedDisabledIdentifiers.insert(identifier)
            } catch { logger.warning("background_delivery_disable_failed") }
            guard generation == registrationGeneration else { return }
        }
        var failures = 0
        var attempted = 0
        var errors = Set<SyncLogEntry.RegistrationError>()
        for sentinel in target {
            guard generation == registrationGeneration else { return }
            let identifier = sentinel.sampleType.identifier
            if deliveryRegistrations[identifier]?.frequency == sentinel.frequency { continue }
            attempted += 1
            confirmedDisabledIdentifiers.remove(identifier)
            deliveryRegistrations[identifier] = DeliveryRegistration(sampleType: sentinel.sampleType, frequency: nil)
            do {
                try await healthStore.enableBackgroundDelivery(for: sentinel.sampleType, frequency: sentinel.frequency)
                // Track the actual completed effect even when its intent was superseded while awaiting.
                // The queued latest generation will remove it or apply the new frequency.
                deliveryRegistrations[identifier]?.frequency = sentinel.frequency
            } catch {
                logger.warning("background_delivery_enable_failed")
                failures += 1
                switch (error as? HKError)?.code {
                case .errorAuthorizationDenied, .errorAuthorizationNotDetermined: errors.insert(.authorization)
                case .errorDatabaseInaccessible: errors.insert(.locked)
                case .errorHealthDataUnavailable: errors.insert(.unavailable)
                default: errors.insert(.other)
                }
            }
            guard generation == registrationGeneration else { return }
        }
        guard attempted > 0 else { return }
        if failures > 0 { retryTarget = target }
        onRegistration?(target.count - failures, failures, errors.sorted())
    }

    nonisolated func receiveObserverUpdate(completionHandler: @escaping @Sendable () -> Void, error: (any Error)?) {
        let completion = BackgroundObserverCompletion(completionHandler)
        let disposition = callbackInbox.enqueue(completion, hasError: error != nil,
            databaseLocked: (error as? HKError)?.code == .errorDatabaseInaccessible,
            completeIdleErrorImmediately: closeBarrier == nil)
        if error != nil { logger.warning("background_observer_update_failed") }
        switch disposition {
        case .completeImmediately: completion.call()
        case .queued: break
        case .startCycle(let onlyErrors):
            // No sample metadata. Distinguish delivery to the query from a later main-actor stall.
            logger.notice("background_observer_received")
            Task { @MainActor [self] in startCycle(onlyErrors: onlyErrors) }
        }
    }

    private func startCycle(onlyErrors: Bool = false) {
        state = onlyErrors ? .running : .debouncing
        runGeneration &+= 1
        let generation = runGeneration
        cancellationRequested = false
        let started = ContinuousClock.now
        onCycleStart?()
        backgroundTaskID = backgroundTasks.beginBackgroundTask(withName: "HealthBridge.BackgroundSync") { [weak self] in
            Task { @MainActor [weak self] in self?.cancelRun(generation: generation) }
        }
        let deadlineDuration = softDeadlineDuration
        softDeadlineTask = Task { [self] in
            do { try await Task.sleep(for: deadlineDuration) }
            catch { return }
            cancelRun(generation: generation)
        }
        syncTask = Task { [self] in
            if onlyErrors {
                await closeBarrier?()
                finishRun(generation: generation,
                    outcome: .init(status: Task.isCancelled ? .interrupted : .failed, hasResidualWork: true),
                    started: started, onlyErrors: true)
                return
            }
            do { try await Task.sleep(for: debounceDuration) }
            catch {
                await closeBarrier?()
                finishRun(generation: generation, outcome: .init(status: .interrupted, hasResidualWork: true), started: started)
                return
            }
            guard !Task.isCancelled else {
                await closeBarrier?()
                finishRun(generation: generation, outcome: .init(status: .interrupted, hasResidualWork: true), started: started)
                return
            }
            state = .running
            let cycleRegistrationGeneration = registrationGeneration
            let outcome = await runner(.healthKitObserver)
            if case .skippedIneligible(shouldDeregister: true) = outcome.status,
               cycleRegistrationGeneration == registrationGeneration {
                await disableAll()
            } else if !selectionStore.backgroundDeliveryEligible {
                // Every runner outcome respects a newer revocation already in flight.
                await waitForRegistrationUpdates()
            }
            let finalOutcome = Task.isCancelled
                ? BackgroundSyncOutcome(status: .interrupted, hasResidualWork: true) : outcome
            finishRun(generation: generation, outcome: finalOutcome, started: started)
        }
    }

    private func cancelRun(generation: UInt64) {
        guard generation == runGeneration, state != .idle, !cancellationRequested else { return }
        cancellationRequested = true
        logger.warning("background_sync_deadline_reached")
        syncTask?.cancel()
    }

    private func finishRun(generation: UInt64, outcome: BackgroundSyncOutcome, started: ContinuousClock.Instant,
                           onlyErrors: Bool = false) {
        guard generation == runGeneration, state != .idle else { return }
        // The runner or injected barrier has completed protected-store cleanup or handoff.
        var callbackCount = 0
        var sawLockedError = false
        var needsSyncCycle = false
        draining: while true {
            switch callbackInbox.takeBatchOrFinishCycle(onlyErrors: onlyErrors) {
            case .batch(let completions, let locked):
                callbackCount += completions.count
                sawLockedError = sawLockedError || locked
                for completion in completions { completion.call() }
            case .finished: break draining
            case .needsSyncCycle:
                needsSyncCycle = true
                break draining
            }
        }
        // A deadline can interrupt even a mixed batch before the runner starts.
        // Preserve the lock signal independently of the execution result.
        let outcome = onlyErrors && sawLockedError && outcome.status == .failed
            ? BackgroundSyncOutcome(status: .skippedLocked, hasResidualWork: true) : outcome
        onCycleFinish?(outcome, callbackCount, sawLockedError)
        let identifier = backgroundTaskID
        backgroundTaskID = .invalid
        syncTask = nil
        state = .idle
        let elapsed = started.duration(to: .now).components
        let milliseconds = elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
        let status: String
        switch outcome.status {
        case .completed: status = "completed"
        case .skippedLocked: status = "skipped_locked"
        case .skippedIneligible: status = "skipped_ineligible"
        case .skippedBusy: status = "skipped_busy"
        case .interrupted: status = "interrupted"
        case .failed: status = "failed"
        }
        logger.notice("background_sync_finished trigger=healthkit_observer status=\(status, privacy: .public) elapsed_ms=\(milliseconds)")
        softDeadlineTask?.cancel()
        softDeadlineTask = nil
        if identifier != .invalid { backgroundTasks.endBackgroundTask(identifier) }
        // Normal events arriving during an error-only barrier retain their completions
        // and own a new sync cycle, including when the barrier's lease expired.
        if needsSyncCycle { startCycle() }
    }
}

private final class BackgroundObserverInbox: @unchecked Sendable {
    enum Disposition { case completeImmediately, queued, startCycle(onlyErrors: Bool) }
    enum Drain { case batch([BackgroundObserverCompletion], locked: Bool), finished, needsSyncCycle }
    private let lock = NSLock()
    private var isCycleActive = false
    private var pendingCompletions: [(completion: BackgroundObserverCompletion, hasError: Bool, databaseLocked: Bool)] = []

    func enqueue(_ completion: BackgroundObserverCompletion, hasError: Bool, databaseLocked: Bool,
                 completeIdleErrorImmediately: Bool) -> Disposition {
        lock.withLock {
            if !isCycleActive && hasError && completeIdleErrorImmediately { return .completeImmediately }
            pendingCompletions.append((completion, hasError, databaseLocked))
            if isCycleActive { return .queued }
            isCycleActive = true
            return .startCycle(onlyErrors: hasError)
        }
    }

    var count: Int { lock.withLock { pendingCompletions.count } }

    // Completions stay queued until the close barrier. A successful read covers only
    // lock errors already queued before it started, never callbacks arriving later.
    func acknowledgeLockErrors(inFirst count: Int) {
        lock.withLock {
            for index in pendingCompletions.indices.prefix(count) {
                pendingCompletions[index].databaseLocked = false
            }
        }
    }

    func takeBatchOrFinishCycle(onlyErrors: Bool) -> Drain {
        lock.withLock {
            if pendingCompletions.isEmpty {
                isCycleActive = false
                return .finished
            }
            let batch = pendingCompletions.filter { !onlyErrors || $0.hasError }.map(\.completion)
            if batch.isEmpty { return .needsSyncCycle }
            let locked = pendingCompletions.contains(where: \.databaseLocked)
            if onlyErrors { pendingCompletions.removeAll { $0.hasError } }
            else { pendingCompletions.removeAll() }
            return .batch(batch, locked: locked)
        }
    }
}

final class BackgroundTaskWait: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Bool?
    private var continuation: CheckedContinuation<Bool, Never>?

    static func wait(for task: Task<Void, Never>) async -> Bool {
        let wait = BackgroundTaskWait()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if wait.install(continuation) {
                    Task { await task.value; wait.resolve(true) }
                }
            }
        } onCancel: { wait.resolve(false) }
    }

    private func install(_ continuation: CheckedContinuation<Bool, Never>) -> Bool {
        let result = lock.withLock {
            if self.result == nil { self.continuation = continuation }
            return self.result
        }
        if let result { continuation.resume(returning: result); return false }
        return true
    }

    private func resolve(_ result: Bool) {
        let continuation = lock.withLock {
            guard self.result == nil else { return nil as CheckedContinuation<Bool, Never>? }
            self.result = result
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        continuation?.resume(returning: result)
    }
}

private final class BackgroundObserverCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var completion: (@Sendable () -> Void)?

    init(_ completion: @escaping @Sendable () -> Void) { self.completion = completion }

    func call() {
        let callback = lock.withLock {
            let callback = completion
            completion = nil
            return callback
        }
        callback?()
    }
}
