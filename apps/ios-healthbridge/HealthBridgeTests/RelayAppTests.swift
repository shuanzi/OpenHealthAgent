import XCTest
import CryptoKit
import HealthKit
import Security
import UIKit
import Combine
import SwiftUI
@testable import RelayPhone
import RelaySecurity
@testable import HealthBridge

private actor AsyncHostPreparationProbe {
    private var calls = 0
    func firstCall() -> Bool { calls += 1; return calls == 1 }
}

private actor UnpublishedHostStoresProbe {
    private(set) var prepared: PreparedProductionStores?
    func record(_ stores: PreparedProductionStores) { prepared = stores }
}

private actor ForegroundInvocationProbe {
    private(set) var count = 0
    let entered: XCTestExpectation
    init(_ entered: XCTestExpectation) { self.entered = entered }
    func record() { count += 1; entered.fulfill() }
}

private final class BackgroundPairingSecret: SecretStoring, @unchecked Sendable {
    private(set) var loads = 0
    func load(for deviceID: String) throws -> Data? {
        XCTAssertFalse(Thread.isMainThread)
        loads += 1
        return Data("synthetic-pairing-secret".utf8)
    }
    func save(_ secret: Data, for deviceID: String) throws {}
    func delete(for deviceID: String) throws {}
}

@MainActor
private final class WeakFixtureModel {
    weak var value: AppModel?
    init(_ model: AppModel) { value = model }
}

@MainActor
private enum RelayFixtureLifecycle {
    static var roots: [URL] = []
    static var controllers: [RelayPhoneController] = []
    static var models: [WeakFixtureModel] = []
    static var stores: [HealthStateStore] = []
}

private actor RefreshProbe: RefreshScheduling {
    private(set) var requests = 0
    private(set) var cancellations = 0
    private(set) var pending = false
    var fail = false
    func setFailure(_ value: Bool) { fail = value }
    func scheduleIfNeeded() async throws -> Bool {
        guard !pending else { return false }
        requests += 1
        if fail { throw PhoneOutboxError.storageUnavailable }
        pending = true
        return true
    }
    func cancel() async { pending = false; cancellations += 1 }
    func consume() { pending = false }
}

@MainActor
private final class HostBackgroundTasks: BackgroundTaskControlling {
    var names: [String] = []
    var ended: [UIBackgroundTaskIdentifier] = []
    var onEnd: (() -> Void)?
    var onBegin: ((String) -> Void)?
    private var expiration: (@Sendable () -> Void)?
    func beginBackgroundTask(withName name: String, expirationHandler: @escaping @Sendable () -> Void) -> UIBackgroundTaskIdentifier {
        names.append(name)
        expiration = expirationHandler
        onBegin?(name)
        return UIBackgroundTaskIdentifier(rawValue: names.count)
    }
    func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) { ended.append(identifier); onEnd?() }
    func expire() { expiration?() }
}

private final class HostObserverHealthStore: HealthBackgroundDelivering, @unchecked Sendable {
    private enum Failure: Error { case disableAll }
    private typealias Update = @Sendable (@escaping @Sendable () -> Void, (any Error)?) -> Void
    private let lock = NSLock()
    private var updates: [String: (UUID, Update)] = [:]
    private var enabled: Set<String> = []
    private var calls: [String] = []
    private var failDisableAll = false
    private var failEnable = false
    func setEnableFailure(_ value: Bool) { lock.withLock { failEnable = value } }
    var operations: [String] { lock.withLock { calls } }
    var activeIdentifiers: Set<String> { lock.withLock { Set(updates.keys) } }
    var enabledIdentifiers: Set<String> { lock.withLock { enabled } }
    func setDisableAllFailure(_ failure: Bool) { lock.withLock { failDisableAll = failure } }
    func executeObserver(for sampleType: HKSampleType,
        updateHandler: @escaping @Sendable (@escaping @Sendable () -> Void, (any Error)?) -> Void
    ) -> any HealthObserverQueryCancelling {
        let identifier = sampleType.identifier
        let token = UUID()
        lock.withLock { updates[identifier] = (token, updateHandler); calls.append("execute:\(identifier)") }
        return HostObserverToken { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                if self.updates[identifier]?.0 == token { self.updates.removeValue(forKey: identifier) }
                self.calls.append("stop:\(identifier)")
            }
        }
    }
    func enableBackgroundDelivery(for sampleType: HKSampleType, frequency: HKUpdateFrequency) async throws {
        if lock.withLock({ failEnable }) {
            throw NSError(domain: HKErrorDomain, code: HKError.errorAuthorizationDenied.rawValue,
                          userInfo: [NSLocalizedDescriptionKey: "private-sample"])
        }
        lock.withLock { calls.append("enable:\(sampleType.identifier)"); enabled.insert(sampleType.identifier) }
    }
    func disableBackgroundDelivery(for sampleType: HKSampleType) async throws {
        lock.withLock { calls.append("disable:\(sampleType.identifier)"); enabled.remove(sampleType.identifier) }
    }
    func disableAllBackgroundDelivery() async throws {
        let failed = lock.withLock {
            calls.append("disableAll")
            if !failDisableAll { enabled.removeAll() }
            return failDisableAll
        }
        if failed { throw Failure.disableAll }
    }
    func send(for identifier: String = HKCategoryTypeIdentifier.sleepAnalysis.rawValue,
              error: (any Error)? = nil,
              _ completion: @escaping @Sendable () -> Void) {
        let callback = lock.withLock { updates[identifier]?.1 }
        callback?(completion, error)
    }
}

private final class HostObserverToken: HealthObserverQueryCancelling, @unchecked Sendable {
    private let lock = NSLock()
    private var cancellation: (@Sendable () -> Void)?
    init(_ cancellation: @escaping @Sendable () -> Void) { self.cancellation = cancellation }
    func cancel() {
        let callback = lock.withLock { let callback = cancellation; cancellation = nil; return callback }
        callback?()
    }
}

private final class HostSyncTimeline: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []
    var values: [String] { lock.withLock { events } }
    func append(_ event: String) { lock.withLock { events.append(event) } }
}

@MainActor
private final class HostLifecycleRunner {
    weak var host: ProtectedAppHost?
    var beforeClose: (() async -> Void)?
    var afterRun: ((BackgroundSyncOutcome) async -> Void)?
    func waitForCloseBarrier() async {
        await beforeClose?()
        await host?.waitForBackgroundCloseBarrier()
    }
    func run(_ trigger: BackgroundSyncTrigger) async -> BackgroundSyncOutcome {
        guard let host else {
            XCTFail("lifecycle runner must be attached before any observer event")
            return .init(status: .failed, hasResidualWork: true)
        }
        let outcome = await host.runBackgroundSync(trigger: trigger)
        await afterRun?(outcome)
        return outcome
    }
}

@MainActor
private struct HostDeliveryFixture {
    let host: ProtectedAppHost
    let delivery: BackgroundDeliveryCoordinator
    let health: HostObserverHealthStore
    let selection: HealthSelectionStore
    let defaults: UserDefaults
    let tasks: HostBackgroundTasks
    let runner: HostLifecycleRunner
    let preparationStarted: SyncPauseState
}

@MainActor
final class RelayAppTests: XCTestCase {
    private func deliveryFixture(_ f: PersonalRelayFixture, source: any HealthStoreReading = PersonalHealthFake(),
                                 groups: Set<HealthDataGroup> = [.sleep], requested: Set<HealthDataGroup> = [.sleep],
                                 cold: Bool = false, dataAvailable: @escaping @MainActor () -> Bool = { true }) async throws -> HostDeliveryFixture {
        let domain = "RelayAppTests.lifecycle.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        let selection = HealthSelectionStore(userDefaults: defaults)
        try selection.saveSelectedGroups(groups)
        selection.markAuthorizationRequested(requested)
        let health = HostObserverHealthStore()
        let tasks = HostBackgroundTasks()
        let runner = HostLifecycleRunner()
        let delivery = BackgroundDeliveryCoordinator(healthStore: health, selectionStore: selection,
            backgroundTasks: tasks, debounceDuration: .milliseconds(1),
            closeBarrier: { await runner.waitForCloseBarrier() }, runner: { await runner.run($0) })
        let preparationStarted = SyncPauseState()
        let host: ProtectedAppHost
        if cold {
            let keychain = PhoneKeychain()
            if let pairing = f.controller.draft {
                var credentials: [(RelayKeyPurpose, String)] = [(.deviceSignature, pairing.deviceSigningKeyID), (.upload, pairing.uploadKeyID)]
                if let result = pairing.resultKeys { credentials.append((.resultRecipient, result.recipientKeyID)) }
                for (purpose, id) in credentials {
                    try keychain.saveNew(f.keys.load(warehouseID: pairing.warehouseID, purpose: purpose, keyID: id),
                        warehouseID: pairing.warehouseID, purpose: purpose, keyID: id)
                }
                addTeardownBlock { for (purpose, id) in credentials {
                    try? keychain.delete(warehouseID: pairing.warehouseID, purpose: purpose, keyID: id)
                } }
            }
            let root = f.root
            let keys = f.keys
            let personal = f.controller.mode == .personal
            let journal = SyncJournal { root }
            var hooks = PhoneFiles.Hooks()
            hooks.simulateCompleteProtection = true
            let relay = f.relay
            // A new process reads active ownership from disk, rather than reusing an
            // outbox whose immutable initial snapshot predates activation.
            let outbox = PhoneOutbox(root: root.appendingPathComponent(personal ? "personal-relay/relay-outbox" : "relay-outbox"),
                keys: keys, fileHooks: hooks, resultHooks: hooks) { try await relay.send($0) }
            host = ProtectedAppHost(prepare: { signal in
                preparationStarted.setPaused(true)
                let base = try await Self.prepareTestStores(root: root, stopSignal: signal,
                    defaults: UserDefaults(suiteName: domain)!, keys: keys)
                // Keep production preparation/assembly and its actual three SQLite actors,
                // while routing the encrypted relay traffic through the test transport.
                return PreparedProductionStores(root: base.root, syntheticState: base.syntheticState,
                    personalState: base.personalState, directState: base.directState, outbox: base.outbox,
                    syntheticOutbox: personal ? base.syntheticOutbox : outbox,
                    personalOutbox: personal ? outbox : base.personalOutbox,
                    syntheticStartup: base.syntheticStartup, personalStartup: base.personalStartup, directPairing: base.directPairing)
            }, assemble: { prepared in
                self.trackedModel(try AppModel.assembleProduction(prepared: prepared, journal: journal, healthStore: source,
                    selectionStore: selection, defaults: defaults))
            }, dataAvailable: dataAvailable, backgroundTasks: HostBackgroundTasks(), backgroundDelivery: delivery,
               launchJournal: journal)
        } else {
            let model = trackedModel(try AppModel.buildProduction(root: f.root,
                syntheticRelay: f.controller.mode == .synthetic ? f.controller : nil,
                personalRelay: f.controller.mode == .personal ? f.controller : nil,
                healthStore: source, selectionStore: selection, defaults: defaults))
            RelayFixtureLifecycle.stores += model.protectedStores
            for store in model.protectedStores { try await store.clearAnchors() }
            host = ProtectedAppHost(stateName: nil, build: { model }, dataAvailable: dataAvailable,
                backgroundTasks: HostBackgroundTasks(), backgroundDelivery: delivery)
        }
        runner.host = host
        addTeardownBlock { @MainActor in
            runner.afterRun = nil
            host.model.onBackgroundDeliveryStateChanged = nil
            health.setDisableAllFailure(false)
            delivery.syncRegistrations(for: [], eligible: false)
            await delivery.waitForRegistrationUpdates()
            UserDefaults(suiteName: domain)?.removePersistentDomain(forName: domain)
        }
        return .init(host: host, delivery: delivery, health: health, selection: selection,
            defaults: defaults, tasks: tasks, runner: runner, preparationStarted: preparationStarted)
    }

    func testReviewPacedReceiptsDoNotKeepUploadRefreshAlive() async throws {
        let clock = RelayUploadTestClock()
        let f = try PersonalRelayFixture(monotonicNow: { clock.now })
        _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
        try await f.controller.activateFamily()
        try await seedRelayQueue(f, to: 70)
        let v = try await deliveryFixture(f)
        let scheduler = RefreshProbe()
        v.host.refresh = OneShotRefresh(scheduler: scheduler)
        await v.delivery.waitForRegistrationUpdates()
        await v.host.waitForBackgroundCloseBarrier()
        await f.relay.limitNextRequest(retryAfter: 12)
        v.host.setRelayForegroundActive(true)
        await v.host.model.sync(trigger: .foreground)
        await v.host.refresh?.settle()
        let now = Date()
        clock.advance(by: 65)
        await v.host.model.pollRelayReceipts(now: now + 65)
        let initial = await scheduler.pending
        XCTAssertTrue(initial)
        XCTAssertGreaterThan(v.host.model.syncState.relayPendingUpload, 0)
        clock.advance(by: 65)
        await v.host.model.pollRelayReceipts(now: now + 130)
        await v.host.refresh?.settle()
        let last = try XCTUnwrap(v.host.model.syncJournal?.read().last)
        XCTAssertEqual(last.status, .paced)
        XCTAssertGreaterThan(last.accepted, 0)
        XCTAssertEqual(last.pending, 0)
        XCTAssertGreaterThan(v.host.model.syncState.relayAwaitingMac, 0)
        XCTAssertFalse(v.host.model.hasBackgroundResidualWork)
        let pending = await scheduler.pending
        XCTAssertFalse(pending, "only A2 GETs remain")
    }

    func testDeliveryReadCoversEarlierLockEvenWhenOldReceiptFails() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        let source = PersonalHealthFake()
        let v = try await deliveryFixture(f, source: source)
        let scheduler = RefreshProbe()
        v.host.refresh = OneShotRefresh(scheduler: scheduler)
        await v.delivery.waitForRegistrationUpdates()
        await v.host.waitForBackgroundCloseBarrier()
        let earlier = Date() - 120
        try await f.controller.collect(groups: [.sleep], healthStore: source, now: earlier)
        _ = try await f.controller.outbox.synchronize(now: earlier)
        let prior = try await f.controller.outbox.snapshot()
        XCTAssertEqual(prior.awaitingMac, 1)
        XCTAssertEqual(prior.pendingUpload, 0)
        let reads = source.queries
        await f.relay.failNextPoll()
        let done = expectation(description: "both notifications acknowledged")
        done.expectedFulfillmentCount = 2
        v.health.send { done.fulfill() }
        v.health.send(error: NSError(domain: HKErrorDomain, code: HKError.errorDatabaseInaccessible.rawValue)) { done.fulfill() }
        await fulfillment(of: [done], timeout: 5)
        await v.host.waitForUnlockRecovery()
        await v.host.refresh?.settle()
        let entries = try XCTUnwrap(v.host.model.syncJournal).read()
        let observer = try XCTUnwrap(entries.last { $0.source == .healthKitObserver })
        XCTAssertEqual(observer.status, .failed)
        XCTAssertEqual(observer.observerCallbacks, 2)
        XCTAssertEqual(observer.pending, 0)
        XCTAssertEqual(v.host.model.syncState.errorCategory, .network)
        XCTAssertFalse(v.host.model.hasBackgroundResidualWork)
        XCTAssertFalse(v.selection.unlockRecoveryPending)
        XCTAssertFalse(entries.contains { $0.source == .unlockRecovery })
        XCTAssertEqual(source.queries, reads + 1)
        let requests = await scheduler.requests
        XCTAssertEqual(requests, 0)
    }

    func testReviewSuccessfulObserverReadCoversOnlyEarlierLockErrors() async throws {
        for late in [false, true] {
            let f = try PersonalRelayFixture()
            try await f.activate()
            var available = true
            let source = PersonalHealthFake()
            let v = try await deliveryFixture(f, source: source, dataAvailable: { available })
            let scheduler = RefreshProbe()
            v.host.refresh = OneShotRefresh(scheduler: scheduler)
            await v.delivery.waitForRegistrationUpdates()
            let done = expectation(description: "normal and locked notification completed")
            done.expectedFulfillmentCount = 2
            let locked = NSError(domain: HKErrorDomain, code: HKError.errorDatabaseInaccessible.rawValue)
            if late {
                v.runner.afterRun = { [health = v.health] _ in
                    available = false
                    health.send(error: locked) { done.fulfill() }
                }
            }
            v.health.send { done.fulfill() }
            if !late { v.health.send(error: locked) { done.fulfill() } }
            await fulfillment(of: [done], timeout: 5)
            await v.host.waitForUnlockRecovery()
            await v.host.refresh?.settle()
            let pending = await scheduler.pending
            let requests = await scheduler.requests
            XCTAssertEqual(v.selection.unlockRecoveryPending, late)
            XCTAssertEqual(pending, late)
            XCTAssertEqual(requests, late ? 1 : 0)
            XCTAssertEqual(source.queries, 1)
        }
    }

    func testReviewSoloBacklogAfterLockedShortcutMayUseRefresh() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        var available = false
        let source = PersonalHealthFake()
        let v = try await deliveryFixture(f, source: source, cold: true, dataAvailable: { available })
        v.selection.setBackgroundDeliveryState(.enabled)
        v.host.installLaunchBackgroundObservers()
        let scheduler = RefreshProbe()
        v.host.refresh = OneShotRefresh(scheduler: scheduler)
        _ = await v.host.syncFromShortcut()
        await v.host.refresh?.settle()
        XCTAssertTrue(v.selection.unlockRecoveryPending)
        XCTAssertEqual(source.queries, 0)
        available = true
        let prepared = await v.host.prepareProtectedStoresIfNeeded()
        XCTAssertTrue(prepared)
        await v.host.waitForBackgroundCloseBarrier()
        await f.relay.limitNextRequest(retryAfter: 60)
        v.host.setRelayForegroundActive(true)
        await v.host.model.sync(trigger: .foreground)
        v.host.setRelayForegroundActive(false)
        await v.host.waitForBackgroundCloseBarrier()
        await v.host.refresh?.settle()
        XCTAssertGreaterThan(v.host.model.syncState.relayPendingUpload, 0)
        let pending = await scheduler.pending
        XCTAssertTrue(pending)
        let before = source.queries
        await scheduler.consume()
        let result = await v.host.runBackgroundSync(trigger: .backgroundAppRefresh)
        XCTAssertNotEqual(result.status, .skippedIneligible(shouldDeregister: false))
        XCTAssertEqual(source.queries, before + 1)
        let requests = await scheduler.requests
        XCTAssertEqual(requests, 1)
    }

    func testReviewForegroundPollShouldCancelPendingRefresh() async throws {
        let clock = RelayUploadTestClock()
        let f = try PersonalRelayFixture(monotonicNow: { clock.now })
        try await f.activate()
        try await seedRelayQueue(f, to: 2)
        let v = try await deliveryFixture(f)
        let scheduler = RefreshProbe()
        v.host.refresh = OneShotRefresh(scheduler: scheduler)
        await v.delivery.waitForRegistrationUpdates()
        await v.host.waitForBackgroundCloseBarrier()
        v.host.setRelayForegroundActive(true)
        await f.relay.limitNextRequest(retryAfter: 12)
        await v.host.model.sync(trigger: .foreground)
        await v.host.refresh?.settle()
        let before = await scheduler.pending
        let backlog = v.host.model.syncState.relayPendingUpload
        XCTAssertTrue(before)
        XCTAssertGreaterThan(backlog, 0)
        clock.advance(by: 65)
        await v.host.model.foregroundPollWake(now: Date() + 65)
        await v.host.refresh?.settle()
        let after = await scheduler.pending
        XCTAssertEqual(v.host.model.syncState.relayPendingUpload, 0)
        XCTAssertFalse(v.host.model.hasBackgroundResidualWork)
        XCTAssertFalse(v.selection.unlockRecoveryPending)
        XCTAssertFalse(after, "foreground polling emptied the queue, but scheduled refresh survives")
    }

    func testReviewInterruptedEmptySecondPass() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        let source = PersonalHealthFake()
        let v = try await deliveryFixture(f, source: source)
        let scheduler = RefreshProbe()
        v.host.refresh = OneShotRefresh(scheduler: scheduler)
        await v.delivery.waitForRegistrationUpdates()
        await v.host.waitForBackgroundCloseBarrier()
        v.host.setRelayForegroundActive(true)
        await v.host.model.sync(trigger: .foreground)
        await v.host.refresh?.settle()
        let wasPending = await scheduler.pending
        XCTAssertFalse(wasPending)
        XCTAssertFalse(v.host.model.hasBackgroundResidualWork)
        source.beforeQuery = { [weak host = v.host] in host?.setRelayForegroundActive(false) }
        let work = Task { await v.host.model.sync(trigger: .foreground) }
        _ = await work.value
        await v.host.refresh?.settle()
        XCTAssertTrue(work.isCancelled)
        XCTAssertTrue(v.host.model.collectionInterrupted)
        let scheduled = await scheduler.pending
        XCTAssertTrue(scheduled, "interrupted a new read before the first batch, no recovery request")
        source.beforeQuery = nil
        await v.host.waitForBackgroundCloseBarrier()
    }

    func testReviewMixedNotificationsExpiredBeforeReading() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        let source = PersonalHealthFake()
        let v = try await deliveryFixture(f, source: source, dataAvailable: { false })
        await v.delivery.waitForRegistrationUpdates()
        let done = expectation(description: "mixed callbacks both finished")
        done.expectedFulfillmentCount = 2
        v.tasks.onBegin = { [weak tasks = v.tasks] _ in tasks?.expire() }
        v.health.send { done.fulfill() }
        v.health.send(error: NSError(domain: HKErrorDomain, code: HKError.errorDatabaseInaccessible.rawValue)) { done.fulfill() }
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(source.queries, 0)
        XCTAssertTrue(v.selection.unlockRecoveryPending, "coalesced locked callback lost on expiration")
    }

    func testReviewLockedShortcutMustPreserveExistingSoloBacklog() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        try await seedRelayQueue(f, to: 2)
        var available = false
        let v = try await deliveryFixture(f, cold: true, dataAvailable: { available })
        v.selection.setBackgroundDeliveryState(.enabled)
        v.host.installLaunchBackgroundObservers()
        let scheduler = RefreshProbe()
        let initial = try await scheduler.scheduleIfNeeded()
        XCTAssertTrue(initial)
        v.host.refresh = OneShotRefresh(scheduler: scheduler)
        _ = await v.host.syncFromShortcut()
        await v.host.refresh?.settle()
        XCTAssertTrue(v.selection.unlockRecoveryPending)
        available = true
        let result = await v.host.runBackgroundSync(trigger: .unlockRecovery)
        await v.host.refresh?.settle()
        XCTAssertEqual(result.status, .skippedIneligible(shouldDeregister: false))
        let after = await scheduler.pending
        let left = try await f.controller.outbox.snapshot().pendingUpload
        XCTAssertEqual(left, 2)
        XCTAssertFalse(v.selection.unlockRecoveryPending)
        XCTAssertTrue(after, "shortcut canceled the pre-existing observer request")
    }

    func testReviewOverlappingReportsOnce() async throws {
        let started = expectation(description: "scheduler began")
        let gate = RelayReadGate()
        let scheduler = ReviewDoubleRequest(started, gate)
        let refresh = OneShotRefresh(scheduler: scheduler)
        var reported = [Bool]()
        refresh.request { reported.append($0) }
        await fulfillment(of: [started], timeout: 5)
        refresh.request { reported.append($0) }
        await gate.open()
        await refresh.settle()
        let pending = await scheduler.pending
        XCTAssertTrue(pending)
        XCTAssertEqual(reported, [true], "one accepted submission should yield one diagnostic")
    }

    func testDeliveryForegroundPollPreservesLockedReadAfterLastUpload() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        let v = try await deliveryFixture(f)
        let scheduler = RefreshProbe()
        v.host.refresh = OneShotRefresh(scheduler: scheduler)
        await v.delivery.waitForRegistrationUpdates()
        await v.host.waitForBackgroundCloseBarrier()
        v.host.setRelayForegroundActive(true)
        await v.host.model.sync(trigger: .foreground)
        await v.host.refresh?.settle()
        try await seedRelayQueue(f, to: 2)
        let uploads = try await f.controller.outbox.snapshot().pendingUpload
        XCTAssertGreaterThan(uploads, 0)
        v.delivery.unlockRecoveryPending = true
        _ = try await scheduler.scheduleIfNeeded()
        await v.host.model.pollRelayReceipts()
        await v.host.refresh?.settle()
        let pending = await scheduler.pending
        XCTAssertEqual(v.host.model.syncState.relayPendingUpload, 0)
        XCTAssertTrue(v.selection.unlockRecoveryPending)
        XCTAssertTrue(pending)
    }

    func testDeliveryPreexistingSoloRefreshCanRunBeforeShortcutUnlock() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        try await seedRelayQueue(f, to: 2)
        let source = PersonalHealthFake()
        var available = false
        let v = try await deliveryFixture(f, source: source, cold: true, dataAvailable: { available })
        v.selection.setBackgroundDeliveryState(.enabled)
        v.host.installLaunchBackgroundObservers()
        let scheduler = RefreshProbe()
        _ = try await scheduler.scheduleIfNeeded()
        v.host.refresh = OneShotRefresh(scheduler: scheduler)
        _ = await v.host.syncFromShortcut()
        await v.host.refresh?.settle()
        XCTAssertEqual(source.queries, 0)
        await scheduler.consume()
        available = true
        await v.host.startRefresh { success in XCTAssertTrue(success) }.value
        XCTAssertEqual(source.queries, 1)
        XCTAssertFalse(v.selection.unlockRecoveryPending)
        let remaining = try await f.controller.outbox.snapshot().pendingUpload
        XCTAssertEqual(remaining, 0)
        let requests = await scheduler.requests
        XCTAssertEqual(requests, 1)
    }

    func testDeliveryRevokedMixedLockCannotRearmOnExpiration() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        let v = try await deliveryFixture(f, dataAvailable: { false })
        await v.delivery.waitForRegistrationUpdates()
        let done = expectation(description: "both revoked callbacks acknowledged")
        done.expectedFulfillmentCount = 2
        v.tasks.onBegin = { [weak host = v.host, weak tasks = v.tasks] _ in
            host?.model.setPaused(true)
            tasks?.expire()
        }
        v.health.send { done.fulfill() }
        v.health.send(error: NSError(domain: HKErrorDomain, code: HKError.errorDatabaseInaccessible.rawValue)) { done.fulfill() }
        await fulfillment(of: [done], timeout: 5)
        await v.delivery.waitForRegistrationUpdates()
        XCTAssertFalse(v.selection.backgroundDeliveryEligible)
        XCTAssertFalse(v.selection.unlockRecoveryPending)
    }

    func testDeliveryRefreshCancellationSeparatesOverlappingRequests() async throws {
        let started = expectation(description: "first submission started")
        let gate = RelayReadGate()
        let scheduler = ReviewDoubleRequest(started, gate)
        let tasks = HostBackgroundTasks()
        let refresh = OneShotRefresh(scheduler: scheduler, backgroundTasks: tasks)
        var reports = [Bool]()
        refresh.request { _ in XCTFail("cancelled receipt") }
        await fulfillment(of: [started], timeout: 5)
        refresh.cancel()
        refresh.request { reports.append($0) }
        await gate.open()
        await refresh.settle()
        let submissions = await scheduler.submissions
        let pending = await scheduler.pending
        XCTAssertEqual(submissions, 2)
        XCTAssertTrue(pending)
        XCTAssertEqual(reports, [true])
        XCTAssertEqual(tasks.names.count, 1)
        XCTAssertEqual(tasks.ended.count, 1)
    }

    func testDeliveryRefreshOnlyForBacklogAndNoRecurringRefresh() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        try await seedRelayQueue(f, to: 24)
        let v = try await deliveryFixture(f)
        let scheduler = RefreshProbe()
        v.host.refresh = OneShotRefresh(scheduler: scheduler)
        await v.delivery.waitForRegistrationUpdates()
        let first = await v.host.runBackgroundSync(trigger: .healthKitObserver)
        XCTAssertTrue(first.hasResidualWork)
        await v.host.refresh?.settle()
        let scheduled = await scheduler.pending
        XCTAssertTrue(scheduled)
        let journal = try XCTUnwrap(v.host.model.syncJournal)
        let submission = try XCTUnwrap(journal.read().last)
        XCTAssertEqual(submission.source, .refreshRequest)
        XCTAssertEqual(submission.status, .completed)
        await scheduler.consume()
        let before = await f.relay.requestCount
        let finished = expectation(description: "refresh finishes after SQLite closes")
        let worker = v.host.startRefresh { success in
            XCTAssertTrue(success)
            finished.fulfill()
        }
        await worker.value
        await fulfillment(of: [finished], timeout: 3)
        await v.host.refresh?.settle()
        let after = await f.relay.requestCount
        let requests = await scheduler.requests
        XCTAssertEqual(after - before, 8)
        XCTAssertEqual(requests, 1)
        let pass = try XCTUnwrap(journal.read().last)
        XCTAssertEqual(pass.source, .backgroundAppRefresh)
        XCTAssertEqual(pass.hasResidualWork, true)
        for store in v.host.model.protectedStores { let open = await store.isOpen; XCTAssertFalse(open) }
    }

    func testDeliveryRefreshLockDrainPauseAndSubmissionFailure() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        var available = false
        let v = try await deliveryFixture(f, dataAvailable: { available })
        let scheduler = RefreshProbe()
        v.host.refresh = OneShotRefresh(scheduler: scheduler)
        await v.delivery.waitForRegistrationUpdates()
        _ = await v.host.runBackgroundSync(trigger: .healthKitObserver)
        await v.host.refresh?.settle()
        _ = await v.host.runBackgroundSync(trigger: .healthKitObserver)
        await v.host.refresh?.settle()
        let submissions = await scheduler.requests
        XCTAssertEqual(submissions, 1)
        available = true
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        await v.host.waitForUnlockRecovery()
        await v.host.refresh?.settle()
        let pending = await scheduler.pending
        XCTAssertFalse(pending)
        available = false
        await scheduler.setFailure(true)
        _ = await v.host.runBackgroundSync(trigger: .healthKitObserver)
        await v.host.refresh?.settle()
        available = true
        let journal = try XCTUnwrap(v.host.model.syncJournal)
        journal.flush()
        XCTAssertEqual(try journal.read().last?.source, .refreshRequest)
        XCTAssertEqual(try journal.read().last?.status, .failed)
        await scheduler.setFailure(false)
        available = false
        _ = await v.host.runBackgroundSync(trigger: .healthKitObserver)
        v.host.model.setPaused(true)
        await v.host.refresh?.settle()
        let afterPause = await scheduler.pending
        XCTAssertFalse(afterPause)
        let before = await f.relay.requestCount
        await v.host.startRefresh { success in XCTAssertTrue(success) }.value
        let after = await f.relay.requestCount
        XCTAssertEqual(after, before)
    }

    func testDeliveryInterruptedForegroundSchedulesRefreshAndDrainWithdrawsIt() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        try await seedRelayQueue(f, to: 2)
        let source = PersonalHealthFake()
        let v = try await deliveryFixture(f, source: source)
        let scheduler = RefreshProbe()
        v.host.refresh = OneShotRefresh(scheduler: scheduler)
        await v.delivery.waitForRegistrationUpdates()
        await v.host.waitForBackgroundCloseBarrier()
        v.host.setRelayForegroundActive(true)
        source.beforeQuery = { [weak host = v.host] in host?.setRelayForegroundActive(false) }
        // Each foreground activation has its own task. The interrupted read cancels its caller.
        let interrupted = Task { await v.host.model.sync(trigger: .foreground) }
        _ = await interrupted.value
        XCTAssertTrue(interrupted.isCancelled)
        XCTAssertFalse(Task.isCancelled)
        await v.host.refresh?.settle()
        let scheduled = await scheduler.pending
        XCTAssertTrue(scheduled)
        let logs = try XCTUnwrap(v.host.model.syncJournal).read()
        XCTAssertEqual(logs.first { $0.source == .foreground }?.status, .interrupted)
        source.beforeQuery = nil
        await v.host.waitForBackgroundCloseBarrier()
        v.host.setRelayForegroundActive(true)
        await v.host.model.sync(trigger: .foreground)
        await v.host.refresh?.settle()
        let pending = await scheduler.pending
        XCTAssertFalse(pending)
        XCTAssertEqual(v.host.model.syncState.relayPendingUpload, 0)
    }

    func testDeliveryRefreshExpirationReportsFailureOnceAfterClose() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        let source = PersonalHealthFake()
        let v = try await deliveryFixture(f, source: source)
        let gate = RelayReadGate()
        let entered = expectation(description: "refresh collecting")
        source.beforeQuery = { entered.fulfill(); await gate.wait() }
        let completed = expectation(description: "completion after cancellation")
        completed.assertForOverFulfill = true
        let worker = v.host.startRefresh { success in
            XCTAssertFalse(success)
            completed.fulfill()
        }
        await fulfillment(of: [entered], timeout: 4)
        worker.cancel()
        await gate.open()
        await worker.value
        await fulfillment(of: [completed], timeout: 3)
        for store in v.host.model.protectedStores { let open = await store.isOpen; XCTAssertFalse(open) }
    }

    func testDeliveryRegistrationReportsFailureAndRetriesOnlyUnconfirmedOnActivation() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        let v = try await deliveryFixture(f)
        await v.delivery.waitForRegistrationUpdates()
        let journal = try XCTUnwrap(v.host.model.syncJournal)
        let first = try XCTUnwrap(journal.read().last)
        XCTAssertEqual(first.source, .registration)
        XCTAssertEqual(first.registered, 1)
        XCTAssertEqual(first.registrationFailures, 0)
        v.health.setEnableFailure(true)
        v.delivery.syncRegistrations(for: [.sleep, .heart], eligible: true)
        await v.delivery.waitForRegistrationUpdates()
        let failed = try XCTUnwrap(journal.read().last)
        XCTAssertEqual(failed.source, .registration)
        XCTAssertEqual(failed.status, .failed)
        XCTAssertEqual(failed.registered, 1)
        XCTAssertEqual(failed.registrationFailures, 2)
        XCTAssertEqual(failed.registrationErrors, [.authorization])
        XCTAssertFalse(try String(contentsOf: journal.fileURL(), encoding: .utf8).contains("private-sample"))
        v.health.setEnableFailure(false)
        v.delivery.retryFailedRegistrations()
        await v.delivery.waitForRegistrationUpdates()
        let retry = try XCTUnwrap(journal.read().last)
        XCTAssertEqual(retry.registered, 3)
        XCTAssertEqual(retry.registrationFailures, 0)
        XCTAssertEqual(v.health.operations.filter { $0.hasPrefix("enable:") }.count, 3)
    }

    func testDeliveryBackgroundSnapshotAndLockedObserverErrorRecovery() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        let source = PersonalHealthFake()
        var available = true
        let v = try await deliveryFixture(f, source: source, dataAvailable: { available })
        await v.delivery.waitForRegistrationUpdates()
        let disk = SyncJournal(root: { f.root })
        v.host.setRelayForegroundActive(true)
        v.host.handleScenePhaseChanged(.inactive)
        v.host.handleScenePhaseChanged(.background)
        let snapshot = try XCTUnwrap(disk.read().last)
        XCTAssertEqual(snapshot.source.rawValue, "scene_background")
        let row = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
        XCTAssertEqual(row["mountedObservers"] as? Int, v.health.activeIdentifiers.count)
        XCTAssertEqual(row["registered"] as? Int, v.health.enabledIdentifiers.count)
        XCTAssertEqual(row["lowPowerMode"] as? Bool, ProcessInfo.processInfo.isLowPowerModeEnabled)
        XCTAssertEqual(row["refreshAvailable"] as? Bool, UIApplication.shared.backgroundRefreshStatus == .available)
        XCTAssertEqual(row["protectedDataAvailable"] as? Bool, true)
        available = false
        let done = expectation(description: "inaccessible observer acknowledged")
        v.health.send(error: NSError(domain: HKErrorDomain, code: HKError.errorDatabaseInaccessible.rawValue,
                                    userInfo: [NSLocalizedDescriptionKey: "private-error"])) { done.fulfill() }
        await fulfillment(of: [done], timeout: 3)
        XCTAssertTrue(v.selection.unlockRecoveryPending)
        XCTAssertEqual(source.queries, 0)
        XCTAssertEqual(try disk.read().last?.source.rawValue, "scene_background")
        available = true
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        await v.host.waitForUnlockRecovery()
        let logs = try disk.read()
        XCTAssertEqual(logs.first { $0.source == .healthKitObserver }?.status, .skippedLocked)
        XCTAssertEqual(logs.filter { $0.source == .unlockRecovery }.map(\.accepted), [1])
        XCTAssertFalse(try String(contentsOf: disk.fileURL(), encoding: .utf8).contains("private-error"))
    }

    func testDeliveryLockedShortcutSchedulesOnceAndRecoversFamilyOnly() async throws {
        for (cold, family) in [(false, true), (true, true), (false, false), (true, false)] {
            let f = try PersonalRelayFixture()
            if family {
                _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
                try await f.controller.activateFamily()
            } else { try await f.activate() }
            var available = false
            let source = PersonalHealthFake()
            let v = try await deliveryFixture(f, source: source, cold: cold, dataAvailable: { available })
            let scheduler = RefreshProbe()
            v.host.refresh = OneShotRefresh(scheduler: scheduler)
            if cold {
                v.selection.setBackgroundDeliveryState(.enabled)
                v.host.installLaunchBackgroundObservers()
            }
            await v.delivery.waitForRegistrationUpdates()
            for _ in 0..<2 {
                let message = await v.host.syncFromShortcut()
                XCTAssertEqual(message, ProtectedAppHost.lockedSyncMessage)
                await v.host.refresh?.settle()
            }
            let requests = await scheduler.requests
            XCTAssertEqual(requests, family || cold ? 1 : 0)
            XCTAssertEqual(HealthSelectionStore(userDefaults: v.defaults).unlockRecoveryPending, family || cold)
            XCTAssertFalse(v.preparationStarted.isPaused())
            XCTAssertEqual(source.queries, 0)
            let disk = SyncJournal(root: { f.root })
            XCTAssertTrue(try disk.read().isEmpty)
            available = true
            for _ in 0..<2 {
                NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
                await v.host.waitForUnlockRecovery()
            }
            await v.host.refresh?.settle()
            let pending = await scheduler.pending
            XCTAssertFalse(pending)
            XCTAssertEqual(source.queries, family ? 1 : 0)
            XCTAssertEqual(v.selection.backgroundDeliveryState, .enabled)
            let logs = try disk.read()
            XCTAssertEqual(logs.filter { $0.source == .shortcut }.map(\.status), [.skippedLocked, .skippedLocked])
            XCTAssertEqual(logs.filter { $0.source == .unlockRecovery && $0.status == .completed }.map(\.accepted), family ? [1] : [])
        }
    }

    func testDeliveryColdShortcutCannotAuthorizeSoloRefreshOrMaskObserver() async throws {
        for observer in [false, true] {
            let f = try PersonalRelayFixture()
            try await f.activate()
            var available = false
            let source = PersonalHealthFake()
            let v = try await deliveryFixture(f, source: source, cold: true, dataAvailable: { available })
            v.selection.setBackgroundDeliveryState(.enabled)
            v.host.installLaunchBackgroundObservers()
            _ = await v.host.syncFromShortcut()
            XCTAssertTrue(v.selection.unlockRecoveryPending)
            _ = await v.host.runBackgroundSync(trigger: .backgroundAppRefresh)
            if observer {
                _ = await v.host.runBackgroundSync(trigger: .healthKitObserver)
                _ = await v.host.syncFromShortcut()
            }
            available = true
            let result = await v.host.runBackgroundSync(trigger: .backgroundAppRefresh)
            XCTAssertEqual(source.queries, observer ? 1 : 0)
            if !observer { XCTAssertEqual(result.status, .skippedIneligible(shouldDeregister: false)) }
            XCTAssertEqual(v.selection.backgroundDeliveryState, .enabled)
        }
    }

    func testDeliveryLockedObserverRecoversOnceWhenUnlockedInBackground() async throws {
        for cold in [false, true] {
            let f = try PersonalRelayFixture()
            try await f.activate()
            var available = false
            let source = PersonalHealthFake()
            let v = try await deliveryFixture(f, source: source, cold: cold, dataAvailable: { available })
            if cold {
                v.selection.setBackgroundDeliveryState(.enabled)
                v.host.installLaunchBackgroundObservers()
            }
            await v.delivery.waitForRegistrationUpdates()
            let done = expectation(description: "locked observer completes")
            v.health.send { done.fulfill() }
            await fulfillment(of: [done], timeout: 5)
            XCTAssertTrue(HealthSelectionStore(userDefaults: v.defaults).unlockRecoveryPending)
            XCTAssertEqual(source.queries, 0)
            let disk = SyncJournal(root: { f.root })
            XCTAssertTrue(try disk.read().isEmpty)
            available = true
            NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
            await v.host.waitForUnlockRecovery()
            let logs = try disk.read()
            XCTAssertEqual(logs.filter { $0.source == .processLaunch }.count, cold ? 1 : 0)
            XCTAssertEqual(logs.first { $0.source == .healthKitObserver }?.status, .skippedLocked)
            XCTAssertEqual(logs.first { $0.source == .healthKitObserver }?.observerCallbacks, 1)
            let recovery = try XCTUnwrap(logs.first { $0.source == .unlockRecovery })
            XCTAssertEqual(recovery.status, .completed)
            XCTAssertEqual(recovery.accepted, 1)
            XCTAssertFalse(v.selection.unlockRecoveryPending)
            for store in v.host.model.protectedStores { let open = await store.isOpen; XCTAssertFalse(open) }
            NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
            await v.host.waitForUnlockRecovery()
            XCTAssertEqual(source.queries, 1)
        }
    }

    func testDeliveryUnlockWhileLockedCallbackIsFinishingStillRecovers() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        var available = false
        let source = PersonalHealthFake()
        let v = try await deliveryFixture(f, source: source, dataAvailable: { available })
        await v.delivery.waitForRegistrationUpdates()
        v.runner.afterRun = { outcome in
            XCTAssertEqual(outcome.status, .skippedLocked)
            available = true
            NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
            await v.host.waitForUnlockRecovery()
        }
        let done = expectation(description: "observer completes after unlock")
        v.health.send { done.fulfill() }
        await fulfillment(of: [done], timeout: 5)
        await v.host.waitForUnlockRecovery()
        XCTAssertEqual(source.queries, 1)
        XCTAssertFalse(v.selection.unlockRecoveryPending)
        let logs = try XCTUnwrap(v.host.model.syncJournal).read()
        XCTAssertEqual(logs.filter { $0.source == .unlockRecovery }.map(\.accepted), [1])
    }

    func testDeliveryRevocationClearsLockedRecoveryBeforeUnlock() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        var available = false
        let source = PersonalHealthFake()
        let v = try await deliveryFixture(f, source: source, dataAvailable: { available })
        await v.delivery.waitForRegistrationUpdates()
        _ = await v.host.runBackgroundSync(trigger: .healthKitObserver)
        XCTAssertTrue(v.selection.unlockRecoveryPending)
        v.host.model.setPaused(true)
        await v.delivery.waitForRegistrationUpdates()
        XCTAssertFalse(v.selection.unlockRecoveryPending)
        available = true
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        await v.host.waitForUnlockRecovery()
        XCTAssertEqual(source.queries, 0)
    }

    func testDeliveryLifecycleObserverUsesHostBudgetAndClosesBeforeCompletionAndTaskEnd() async throws {
        let f = try PersonalRelayFixture()
        _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
        try await f.controller.activateFamily()
        try await seedRelayQueue(f, to: 24)
        let source = HistoricalPagesFake(fullPages: 12)
        let fixture = try await deliveryFixture(f, source: source)
        await fixture.delivery.waitForRegistrationUpdates()
        let stores = fixture.host.model.protectedStores
        XCTAssertEqual(stores.count, 3)
        let timeline = HostSyncTimeline()
        let ended = expectation(description: "observer background task ended")
        fixture.runner.afterRun = { outcome in
            XCTAssertEqual(outcome, .init(status: .completed(hasNewData: true), hasResidualWork: true))
            for store in stores { let open = await store.isOpen; XCTAssertFalse(open) }
            timeline.append("storesClosed")
        }
        fixture.tasks.onEnd = { timeline.append("endBackgroundTask"); ended.fulfill() }
        let before = await f.relay.requestCount
        fixture.health.send { timeline.append("observerCompletion") }
        await fulfillment(of: [ended], timeout: 5)
        let after = await f.relay.requestCount
        XCTAssertEqual(source.queries, 1)
        XCTAssertEqual(after - before, 8)
        let logs = try XCTUnwrap(fixture.host.model.syncJournal).read()
        XCTAssertEqual(logs.map(\.source), [.registration, .healthKitObserver])
        XCTAssertEqual(logs.last?.observerCallbacks, 1)
        XCTAssertEqual(logs.last?.accepted, 8)
        XCTAssertEqual(fixture.host.model.syncState.relayAwaitingMac, 8)
        XCTAssertEqual(fixture.host.model.syncState.relayCommittedCount, 0, "do not await this round's A2")
        XCTAssertEqual(timeline.values, ["storesClosed", "observerCompletion", "endBackgroundTask"])
        XCTAssertEqual(fixture.tasks.ended.count, 1)
    }

    func testDeliveryLifecycleLegacyPairedUpgradeRegistersAfterFirstUnlockedAssembly() async throws {
        for (family, mirrored) in [(false, false), (true, false), (false, true), (true, true)] {
            let f = try PersonalRelayFixture()
            if family {
                _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
                try await f.controller.activateFamily()
            } else { try await f.activate() }
            var available = false
            let fixture = try await deliveryFixture(f, cold: true, dataAvailable: { available })
            XCTAssertEqual(fixture.selection.backgroundDeliveryState, .clean)
            if mirrored { fixture.selection.setBackgroundDeliveryState(.enabled) }
            fixture.host.installLaunchBackgroundObservers()
            let locked = await fixture.host.prepareProtectedStoresIfNeeded()
            XCTAssertFalse(locked)
            XCTAssertFalse(fixture.preparationStarted.isPaused())
            let launchIDs = mirrored ? Set(HealthDataCatalog.backgroundSentinels(for: [.sleep]).map(\.sampleType.identifier)) : []
            XCTAssertEqual(fixture.health.activeIdentifiers, launchIDs)
            await fixture.delivery.waitForRegistrationUpdates()
            XCTAssertTrue(fixture.health.operations.allSatisfy { $0.hasPrefix("execute:") },
                "cold launch may mount queries but must not change healthd registrations")
            _ = await fixture.host.runBackgroundSync(trigger: .shortcut)
            XCTAssertTrue(try SyncJournal(root: { f.root }).read().isEmpty)
            available = true
            NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
            await fixture.host.waitForUnlockRecovery()
            let prepared = await fixture.host.prepareProtectedStoresIfNeeded()
            XCTAssertTrue(prepared)
            let logs = try XCTUnwrap(fixture.host.model.syncJournal).read()
            XCTAssertEqual(logs.filter { $0.source == .shortcut }.map(\.status), mirrored ? [.skippedLocked] : [])
            XCTAssertEqual(logs.filter { $0.source == .processLaunch }.count, mirrored ? 1 : 0)
            XCTAssertTrue(fixture.preparationStarted.isPaused())
            XCTAssertTrue(fixture.host.model.isBackgroundRelayEligible)
            XCTAssertEqual(fixture.host.model.isFamilyRelay, family)
            XCTAssertEqual(fixture.selection.backgroundDeliveryState, .enabled)
            await fixture.delivery.waitForRegistrationUpdates()
            let expected = Set(HealthDataCatalog.backgroundSentinels(for: [.sleep]).map(\.sampleType.identifier))
            XCTAssertEqual(fixture.health.activeIdentifiers, expected)
            XCTAssertEqual(fixture.health.enabledIdentifiers, expected)
        }
    }

    func testDeliveryLifecyclePairingActivationRegistersFamilyAndPersonal() async throws {
        for family in [false, true] {
            let f = try PersonalRelayFixture()
            if family { _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600)) }
            let fixture = try await deliveryFixture(f)
            XCTAssertTrue(fixture.health.operations.isEmpty)
            await fixture.host.waitForBackgroundCloseBarrier()
            let activated: Bool
            if family { activated = await fixture.host.model.activateFamilyPairing() }
            else {
                let started = await fixture.host.model.startRelaySetup(mode: .personal)
                XCTAssertTrue(started)
                await fixture.host.waitForBackgroundCloseBarrier()
                XCTAssertTrue(fixture.host.model.updateSelection([.sleep]))
                fixture.host.model.previewRelayPairing(offerText: f.offerText)
                await fixture.host.model.prepareRelayPairing(offerText: f.offerText, fingerprintVerified: true)
                await fixture.host.waitForBackgroundCloseBarrier()
                activated = await fixture.host.model.activateRelayPairing(
                    uploadKey: RelayEnvelope.base64(Data(repeating: 0x45, count: 32)), locallyVerified: true)
            }
            XCTAssertTrue(activated, fixture.host.model.pairingValidationMessage ?? "activation")
            await fixture.delivery.waitForRegistrationUpdates()
            XCTAssertEqual(fixture.selection.backgroundDeliveryState, .enabled)
            XCTAssertEqual(fixture.health.activeIdentifiers, Set(HealthDataCatalog.backgroundSentinels(for: [.sleep]).map(\.sampleType.identifier)))
        }
    }

    func testDeliveryLifecycleSelectionRequiresAuthorizationThenRestoresAndRemovesOnlyHeart() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        let source = PersonalHealthFake()
        let fixture = try await deliveryFixture(f, source: source)
        await fixture.delivery.waitForRegistrationUpdates()
        await fixture.host.waitForBackgroundCloseBarrier()
        XCTAssertTrue(fixture.host.model.updateSelection([.sleep, .heart]))
        XCTAssertEqual(fixture.selection.backgroundDeliveryState, .disablePending)
        XCTAssertTrue(fixture.health.activeIdentifiers.isEmpty)
        await fixture.delivery.waitForRegistrationUpdates()
        XCTAssertEqual(fixture.selection.backgroundDeliveryState, .clean)
        // These settings actions wait for the background idle-close phase, which
        // now correctly participates in isBusy until all SQLite handles close.
        await fixture.host.waitForBackgroundCloseBarrier()
        XCTAssertFalse(fixture.host.model.isBusy)
        await fixture.host.model.requestAuthorization()
        await fixture.delivery.waitForRegistrationUpdates()
        await fixture.host.waitForBackgroundCloseBarrier()
        XCTAssertEqual(source.authorizationCalls, 1)
        XCTAssertEqual(fixture.selection.backgroundDeliveryState, .enabled)
        XCTAssertEqual(fixture.health.enabledIdentifiers,
            Set(HealthDataCatalog.backgroundSentinels(for: [.sleep, .heart]).map(\.sampleType.identifier)))
        let before = fixture.health.operations.count
        XCTAssertTrue(fixture.host.model.updateSelection([.sleep]))
        await fixture.delivery.waitForRegistrationUpdates()
        let delta = Array(fixture.health.operations.dropFirst(before))
        let heartIDs = HealthDataCatalog.backgroundSentinels(for: [.heart]).map(\.sampleType.identifier)
        XCTAssertEqual(Set(delta), Set(heartIDs.flatMap { ["stop:\($0)", "disable:\($0)"] }))
        XCTAssertEqual(delta.count, 4)
        XCTAssertEqual(fixture.selection.backgroundDeliveryState, .enabled)
    }

    func testDeliveryLifecycleSyntheticAndDirectStayCleanWithoutAnyHealthKitRegistration() async throws {
        for (synthetic, cold) in [(false, false), (true, false), (false, true), (true, true)] {
            let f = try PersonalRelayFixture(mode: synthetic ? .synthetic : .personal)
            if synthetic { try await f.activate() }
            let fixture = try await deliveryFixture(f, cold: cold)
            fixture.host.installLaunchBackgroundObservers()
            if cold {
                XCTAssertTrue(fixture.health.operations.isEmpty)
                let prepared = await fixture.host.prepareProtectedStoresIfNeeded()
                XCTAssertTrue(prepared)
            }
            XCTAssertEqual(fixture.host.model.isRelayMode, synthetic)
            _ = await fixture.host.syncFromShortcut()
            XCTAssertTrue(try XCTUnwrap(fixture.host.model.syncJournal).read().isEmpty)
            fixture.host.model.setPaused(true)
            fixture.host.model.setPaused(false)
            await fixture.host.model.removeLocalData(.deleteLocal)
            await fixture.host.waitForBackgroundCloseBarrier()
            let switched = await fixture.host.model.startRelaySetup(mode: .synthetic)
            XCTAssertTrue(switched)
            await fixture.host.waitForBackgroundCloseBarrier()
            XCTAssertTrue(fixture.host.model.startDirectSetup())
            await fixture.delivery.waitForRegistrationUpdates()
            XCTAssertEqual(fixture.selection.backgroundDeliveryState, .clean)
            XCTAssertTrue(fixture.health.operations.isEmpty)
        }
    }

    func testDeliveryLifecyclePauseResumeDisconnectAndDeleteFailureColdCleanup() async throws {
        let f = try PersonalRelayFixture()
        _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
        try await f.controller.activateFamily()
        let fixture = try await deliveryFixture(f)
        await fixture.delivery.waitForRegistrationUpdates()
        fixture.host.model.setPaused(true)
        XCTAssertEqual(fixture.selection.backgroundDeliveryState, .disablePending)
        XCTAssertTrue(fixture.health.activeIdentifiers.isEmpty)
        await fixture.delivery.waitForRegistrationUpdates()
        XCTAssertEqual(fixture.selection.backgroundDeliveryState, .clean)
        fixture.host.model.setPaused(false)
        await fixture.delivery.waitForRegistrationUpdates()
        XCTAssertEqual(fixture.selection.backgroundDeliveryState, .enabled)
        await fixture.host.waitForBackgroundCloseBarrier()
        XCTAssertFalse(fixture.host.model.isBusy)
        await fixture.host.model.removeLocalData(.disconnect)
        await fixture.delivery.waitForRegistrationUpdates()
        await fixture.host.waitForBackgroundCloseBarrier()
        XCTAssertFalse(fixture.host.model.syncState.isPaired)
        XCTAssertEqual(fixture.selection.backgroundDeliveryState, .clean)
        XCTAssertTrue(fixture.health.enabledIdentifiers.isEmpty)
        await fixture.host.model.removeLocalData(.deleteLocal)
        await fixture.delivery.waitForRegistrationUpdates()
        await fixture.host.waitForBackgroundCloseBarrier()
        let before = fixture.health.operations.count
        let switched = await fixture.host.model.startRelaySetup(mode: .synthetic)
        XCTAssertTrue(switched)
        XCTAssertTrue(fixture.host.model.startDirectSetup())
        await fixture.delivery.waitForRegistrationUpdates()
        XCTAssertEqual(fixture.health.operations.count, before, "clean mode changes never touch HealthKit")

        let deleting = try PersonalRelayFixture()
        try await deleting.activate()
        let failed = try await deliveryFixture(deleting)
        await failed.delivery.waitForRegistrationUpdates()
        await failed.host.waitForBackgroundCloseBarrier()
        failed.health.setDisableAllFailure(true)
        await failed.host.model.removeLocalData(.deleteLocal)
        await failed.delivery.waitForRegistrationUpdates()
        XCTAssertEqual(failed.selection.backgroundDeliveryState, .disablePending,
            "selection.clear must preserve the failed healthd deregistration")
        XCTAssertTrue(failed.health.activeIdentifiers.isEmpty)
        XCTAssertFalse(failed.host.model.isRelayMode)
        let coldHealth = HostObserverHealthStore()
        let cold = BackgroundDeliveryCoordinator(healthStore: coldHealth, selectionStore: failed.selection,
            backgroundTasks: HostBackgroundTasks(), runner: { _ in XCTFail("cleanup never runs sync"); return .init(status: .failed, hasResidualWork: true) })
        cold.installLaunchObserversIfEligible()
        await cold.waitForRegistrationUpdates()
        XCTAssertEqual(coldHealth.operations, ["disableAll"])
        XCTAssertEqual(failed.selection.backgroundDeliveryState, .clean)
    }

    func testDeliveryLifecycleStaleMirrorSelfHealsButRemote401KeepsRegistration() async throws {
        for paused in [false, true] {
            let f = try PersonalRelayFixture()
            if paused { try await f.activate() }
            let fixture = try await deliveryFixture(f, cold: true)
            if paused {
                BridgeRemovalController(defaults: fixture.defaults, pairing: PairingStore(userDefaults: fixture.defaults),
                    secrets: KeychainSecretStore(), deleteFiles: {}).savePaused(true)
            }
            // Simulate a previously enabled defaults mirror whose Class A pairing no longer qualifies.
            fixture.selection.setBackgroundDeliveryState(.enabled)
            fixture.host.installLaunchBackgroundObservers()
            await fixture.delivery.waitForRegistrationUpdates()
            XCTAssertFalse(fixture.health.activeIdentifiers.isEmpty)
            XCTAssertTrue(fixture.health.operations.allSatisfy { $0.hasPrefix("execute:") })
            let ended = expectation(description: "stale mirror deregistered")
            fixture.runner.afterRun = { outcome in
                XCTAssertEqual(outcome.status, .skippedIneligible(shouldDeregister: true))
            }
            fixture.tasks.onEnd = { ended.fulfill() }
            fixture.health.send {}
            await fulfillment(of: [ended], timeout: 5)
            XCTAssertEqual(fixture.selection.backgroundDeliveryState, .clean)
            XCTAssertTrue(fixture.health.activeIdentifiers.isEmpty)
            XCTAssertTrue(fixture.health.enabledIdentifiers.isEmpty)
            XCTAssertFalse(fixture.health.operations.contains { $0.hasPrefix("enable:") },
                "a stale defaults mirror never authorizes persistent enable")
        }

        let f = try PersonalRelayFixture()
        try await f.activate()
        let fixture = try await deliveryFixture(f)
        await fixture.delivery.waitForRegistrationUpdates()
        await f.relay.revoke(pairing: try XCTUnwrap(f.controller.draft))
        let before = fixture.health.operations.count
        let ended = expectation(description: "401 cycle finished")
        fixture.runner.afterRun = { outcome in XCTAssertEqual(outcome.status, .failed) }
        fixture.tasks.onEnd = { ended.fulfill() }
        fixture.health.send {}
        await fulfillment(of: [ended], timeout: 5)
        XCTAssertTrue(fixture.host.model.isBackgroundRelayEligible)
        XCTAssertEqual(fixture.selection.backgroundDeliveryState, .enabled)
        XCTAssertFalse(fixture.health.activeIdentifiers.isEmpty)
        XCTAssertEqual(fixture.health.operations.count, before, "network credentials are not local eligibility")
    }

    private func backgroundHost(_ f: PersonalRelayFixture, source: any HealthStoreReading,
                                tasks: HostBackgroundTasks? = nil,
                                dataAvailable: @escaping @MainActor () -> Bool = { true },
                                networkMonitor: NetworkMonitor = NetworkMonitor()) async throws -> ProtectedAppHost {
        let domain = "RelayAppTests.background.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        addTeardownBlock { UserDefaults(suiteName: domain)?.removePersistentDomain(forName: domain) }
        let selection = HealthSelectionStore(userDefaults: defaults)
        try selection.saveSelectedGroups([.sleep])
        selection.markAuthorizationRequested([.sleep])
        let model = trackedModel(try AppModel.buildProduction(root: f.root, personalRelay: f.controller,
            healthStore: source, selectionStore: selection, defaults: defaults, networkMonitor: networkMonitor))
        RelayFixtureLifecycle.stores += model.protectedStores
        XCTAssertEqual(model.protectedStores.count, 3)
        for store in model.protectedStores { try await store.clearAnchors() }
        return ProtectedAppHost(stateName: nil, build: { model }, dataAvailable: dataAvailable, backgroundTasks: tasks ?? HostBackgroundTasks())
    }

    func testArchitectureLockedObserverWaitsForProtectionClosureEvenWithForegroundFlagAndExpiration() async throws {
        for foreground in [false, true] {
            for mode in ["normal", "softDeadline", "systemExpiration"] {
                let f = try PersonalRelayFixture()
                try await f.activate()
                let source = PersonalHealthFake()
                var available = true
                let host = try await backgroundHost(f, source: source, dataAvailable: { available })
                host.setRelayForegroundActive(foreground)
                let stores = host.model.protectedStores
                let gate = RelayReadGate()
                let gated = SyncPauseState()
                let firstClosed = expectation(description: "lock event closed only the first database")
                host.model.afterClosingProtectedStore = { index in
                    if index == 0, !gated.isPaused() {
                        gated.setPaused(true)
                        firstClosed.fulfill()
                        await gate.wait()
                    }
                }
                available = false
                NotificationCenter.default.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
                await fulfillment(of: [firstClosed], timeout: 3)
                for (index, store) in stores.enumerated() {
                    let open = await store.isOpen
                    XCTAssertEqual(open, index != 0)
                }
                let timeline = HostSyncTimeline()
                let health = HostObserverHealthStore()
                let tasks = HostBackgroundTasks()
                let domain = "RelayAppTests.lockBarrier.\(UUID().uuidString)"
                let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
                let entered = expectation(description: "observer enters locked Host")
                let expired = XCTestExpectation(description: "observer deadline fires while protection event is closing")
                let completed = expectation(description: "locked observer completion follows all closes")
                let ended = expectation(description: "locked observer lease ends last")
                let premature = expectation(description: "locked fast return cannot bypass protection event closure")
                premature.isInverted = true
                tasks.onEnd = { timeline.append("endBackgroundTaskCalled"); ended.fulfill() }
                let delivery = BackgroundDeliveryCoordinator(healthStore: health,
                    selectionStore: HealthSelectionStore(userDefaults: defaults), backgroundTasks: tasks,
                    debounceDuration: .zero, softDeadlineDuration: mode == "softDeadline" ? .milliseconds(20) : .seconds(2),
                    closeBarrier: { await host.waitForBackgroundCloseBarrier() }, runner: { trigger in
                        let outcome = await withTaskCancellationHandler {
                            entered.fulfill()
                            return await host.runBackgroundSync(trigger: trigger)
                        } onCancel: { expired.fulfill() }
                        XCTAssertEqual(outcome.status, .skippedLocked)
                        for store in stores { let open = await store.isOpen; XCTAssertFalse(open) }
                        timeline.append("storesClosed")
                        return outcome
                    })
                addTeardownBlock {
                    await gate.open()
                    await delivery.disableAll()
                    UserDefaults(suiteName: domain)?.removePersistentDomain(forName: domain)
                }
                delivery.syncRegistrations(for: [.sleep], eligible: true)
                health.send {
                    if !timeline.values.contains("storesClosed") { premature.fulfill() }
                    timeline.append("observerCompletionCalled"); completed.fulfill()
                }
                await fulfillment(of: [entered], timeout: 3)
                if mode == "systemExpiration" { tasks.expire() }
                if mode != "normal" { await fulfillment(of: [expired], timeout: 3) }
                await fulfillment(of: [premature], timeout: 0.03)
                XCTAssertTrue(tasks.ended.isEmpty)
                let stillOpen = await stores[1].isOpen
                XCTAssertTrue(stillOpen)
                await gate.open()
                await fulfillment(of: [completed, ended], timeout: 3)
                XCTAssertEqual(timeline.values, ["storesClosed", "observerCompletionCalled", "endBackgroundTaskCalled"])
                XCTAssertEqual(tasks.ended.count, 1)
                XCTAssertEqual(source.queries, 0)
                XCTAssertFalse(host.model.isClosingProtectedStores)
                host.model.afterClosingProtectedStore = nil
                host.setRelayForegroundActive(false)
                available = true
                NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
            }
        }
    }

    func testArchitectureLockedObserverWaitsForUnpublishedPreparationCleanup() async throws {
        for mode in ["normal", "softDeadline", "systemExpiration"] {
            let root = temporaryRoot()
            let probe = UnpublishedHostStoresProbe()
            let gate = RelayReadGate()
            let opened = expectation(description: "unpublished preparation owns three SQLite connections")
            let cancelled = expectation(description: "lock cancels unpublished preparation")
            var available = true
            let source = PersonalHealthFake()
            let host = ProtectedAppHost(prepare: { signal in
                let prepared = try await Self.prepareTestStores(root: root, stopSignal: signal)
                for store in [prepared.syntheticState, prepared.personalState, prepared.directState] {
                    try await store.clearAnchors()
                }
                await probe.record(prepared)
                await withTaskCancellationHandler { opened.fulfill(); await gate.wait() }
                onCancel: { cancelled.fulfill() }
                return prepared
            }, assemble: { _ in XCTFail("locked preparation cannot publish"); return .unavailable() },
                dataAvailable: { available }, backgroundTasks: HostBackgroundTasks())
            host.setRelayForegroundActive(true)
            let preparing = Task { await host.prepareProtectedStoresIfNeeded() }
            await fulfillment(of: [opened], timeout: 3)
            let captured = await probe.prepared
            let prepared = try XCTUnwrap(captured)
            let stores = [prepared.syntheticState, prepared.personalState, prepared.directState]
            available = false
            NotificationCenter.default.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
            await fulfillment(of: [cancelled], timeout: 3)
            let domain = "RelayAppTests.lockedUnpublished.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
            let health = HostObserverHealthStore()
            let tasks = HostBackgroundTasks()
            let timeline = HostSyncTimeline()
            let entered = expectation(description: "observer reaches locked fast-return barrier")
            let expired = XCTestExpectation(description: "deadline while unpublished stores remain open")
            let completed = expectation(description: "observer completion follows unpublished cleanup")
            let ended = expectation(description: "observer lease ends last")
            let premature = expectation(description: "locked observer cannot release unpublished handles early")
            premature.isInverted = true
            tasks.onEnd = { timeline.append("endBackgroundTaskCalled"); ended.fulfill() }
            let delivery = BackgroundDeliveryCoordinator(healthStore: health,
                selectionStore: HealthSelectionStore(userDefaults: defaults), backgroundTasks: tasks,
                debounceDuration: .zero, softDeadlineDuration: mode == "softDeadline" ? .milliseconds(20) : .seconds(2),
                closeBarrier: { await host.waitForBackgroundCloseBarrier() }, runner: { trigger in
                    let outcome = await withTaskCancellationHandler {
                        entered.fulfill()
                        return await host.runBackgroundSync(trigger: trigger)
                    } onCancel: { expired.fulfill() }
                    XCTAssertEqual(outcome.status, .skippedLocked)
                    for store in stores { let open = await store.isOpen; XCTAssertFalse(open) }
                    timeline.append("storesClosed")
                    return outcome
                })
            addTeardownBlock {
                await gate.open()
                _ = await preparing.value
                await delivery.disableAll()
                UserDefaults(suiteName: domain)?.removePersistentDomain(forName: domain)
            }
            delivery.syncRegistrations(for: [.sleep], eligible: true)
            health.send {
                if !timeline.values.contains("storesClosed") { premature.fulfill() }
                timeline.append("observerCompletionCalled"); completed.fulfill()
            }
            await fulfillment(of: [entered], timeout: 3)
            if mode == "systemExpiration" { tasks.expire() }
            if mode != "normal" { await fulfillment(of: [expired], timeout: 3) }
            await fulfillment(of: [premature], timeout: 0.03)
            XCTAssertTrue(tasks.ended.isEmpty)
            XCTAssertTrue(host.model.isPreparingStorage)
            for store in stores { let open = await store.isOpen; XCTAssertTrue(open) }
            await gate.open()
            await fulfillment(of: [completed, ended], timeout: 3)
            let installed = await preparing.value
            XCTAssertFalse(installed)
            XCTAssertEqual(timeline.values, ["storesClosed", "observerCompletionCalled", "endBackgroundTaskCalled"])
            XCTAssertEqual(tasks.ended.count, 1)
            XCTAssertEqual(source.queries, 0)
            host.setRelayForegroundActive(false)
            available = true
            NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        }
    }

    func testArchitectureLockDuringObserverRunClosesStoresBeforeCompletionWhileForegroundFlagRemainsActive() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        let source = PersonalHealthFake()
        var available = true
        let host = try await backgroundHost(f, source: source, dataAvailable: { available })
        host.setRelayForegroundActive(true)
        let stores = host.model.protectedStores
        let reading = expectation(description: "observer run has begun reading")
        let readGate = RelayReadGate()
        source.beforeQuery = { reading.fulfill(); await readGate.wait() }
        let closing = expectation(description: "protection close is suspended after the first store")
        let closeGate = RelayReadGate()
        let gated = SyncPauseState()
        host.model.afterClosingProtectedStore = { index in
            if index == 0, !gated.isPaused() { gated.setPaused(true); closing.fulfill(); await closeGate.wait() }
        }
        let domain = "RelayAppTests.lockDuringRun.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        let health = HostObserverHealthStore()
        let tasks = HostBackgroundTasks()
        let timeline = HostSyncTimeline()
        let completed = expectation(description: "running observer completes after lock cleanup")
        let ended = expectation(description: "running observer lease ends last")
        let premature = expectation(description: "foreground flag cannot bypass lock cleanup")
        premature.isInverted = true
        tasks.onEnd = { timeline.append("endBackgroundTaskCalled"); ended.fulfill() }
        let delivery = BackgroundDeliveryCoordinator(healthStore: health,
            selectionStore: HealthSelectionStore(userDefaults: defaults), backgroundTasks: tasks,
            debounceDuration: .zero, closeBarrier: { await host.waitForBackgroundCloseBarrier() }, runner: { trigger in
                let outcome = await host.runBackgroundSync(trigger: trigger)
                XCTAssertEqual(outcome.status, .skippedLocked)
                for store in stores { let open = await store.isOpen; XCTAssertFalse(open) }
                timeline.append("storesClosed")
                return outcome
            })
        addTeardownBlock {
            await readGate.open(); await closeGate.open()
            await delivery.disableAll()
            UserDefaults(suiteName: domain)?.removePersistentDomain(forName: domain)
        }
        delivery.syncRegistrations(for: [.sleep], eligible: true)
        health.send {
            if !timeline.values.contains("storesClosed") { premature.fulfill() }
            timeline.append("observerCompletionCalled"); completed.fulfill()
        }
        await fulfillment(of: [reading], timeout: 3)
        available = false
        NotificationCenter.default.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        await fulfillment(of: [closing], timeout: 3)
        await readGate.open()
        await fulfillment(of: [premature], timeout: 0.03)
        XCTAssertTrue(tasks.ended.isEmpty)
        await closeGate.open()
        await fulfillment(of: [completed, ended], timeout: 3)
        XCTAssertEqual(timeline.values, ["storesClosed", "observerCompletionCalled", "endBackgroundTaskCalled"])
        XCTAssertEqual(tasks.ended.count, 1)
        XCTAssertEqual(source.queries, 1)
        host.model.afterClosingProtectedStore = nil
        host.setRelayForegroundActive(false)
        available = true
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
    }

    func testArchitectureDirectNetworkRestoreResumesWhileInactiveOnlyAfterStoreClosure() async throws {
        let f = try PersonalRelayFixture(mode: .synthetic)
        let store = f.controller.healthState
        try await store.clearAnchors()
        let monitor = NetworkMonitor()
        let configuration = PairingConfiguration(serverURL: URL(string: "http://127.0.0.1:8000")!, deviceID: "direct-network-test")
        let initial = SyncViewState(isPaired: true, authorizationStates: [.sleep: .requested])
        let allowed = SyncPauseState()
        let events = HostSyncTimeline()
        let premature = expectation(description: "direct network restore cannot enter sync while SQLite is closing")
        premature.isInverted = true
        let restored = expectation(description: "inactive direct mode still reaches coordinator networkRestored sync")
        let coordinator = SyncCoordinator(initialState: initial, loadPairing: { configuration }, loadSecret: { _ in Data([1]) },
            collect: { _, _ in
                if !allowed.isPaused() { premature.fulfill() }
                try await store.clearAnchors()
                events.append("collect")
            }, synchronizeRemote: { _, _, trigger in
                XCTAssertEqual(trigger, .networkRestored)
                events.append("networkRestored")
                restored.fulfill()
                return ServerSyncStatus(deviceID: configuration.deviceID, lastBatchAt: nil, lastSuccessAt: nil,
                    serverProcessingBacklogCount: 0, serverStatus: "ready")
            }, localPendingCount: { 0 })
        let model = trackedModel(AppModel(coordinator: coordinator, initialState: initial, selectedGroups: [.sleep],
            pairingConfiguration: configuration, authorizationRequest: { _ in [:] }, selectionSave: { _ in },
            pairingValidate: { _, _ in }, pairingCommit: { _, _ in }, retryFailedItems: {},
            networkMonitor: monitor, relayController: f.controller))
        XCTAssertFalse(model.isRelayMode)
        XCTAssertEqual(model.protectedStores.count, 1)
        model.setRelayForegroundActive(false)
        model.startNetworkMonitoring()
        XCTAssertTrue(model.isNetworkMonitoring)
        let callback = try XCTUnwrap(monitor.onNetworkRestored)
        let gate = RelayReadGate()
        let partialClose = expectation(description: "real SQLite closed while closeProtectedStores is still active")
        model.afterClosingProtectedStore = { _ in partialClose.fulfill(); await gate.wait() }
        let closing = Task { await model.closeProtectedStores() }
        addTeardownBlock { @MainActor in
            await gate.open()
            await closing.value
            model.afterClosingProtectedStore = nil
            model.stopNetworkMonitoring()
        }
        await fulfillment(of: [partialClose], timeout: 3)
        XCTAssertTrue(model.isClosingProtectedStores)
        let finished = expectation(description: "inactive direct network sync finishes")
        let observer = model.$syncOperationActive.dropFirst().sink {
            if !allowed.isPaused() { premature.fulfill() }
            if !$0 { finished.fulfill() }
        }
        callback()
        await fulfillment(of: [premature], timeout: 0.03)
        XCTAssertFalse(model.syncOperationActive)
        XCTAssertTrue(events.values.isEmpty)
        let closed = await store.isOpen
        XCTAssertFalse(closed)
        await gate.open()
        await closing.value
        XCTAssertFalse(model.isClosingProtectedStores)
        allowed.setPaused(true)
        callback()
        await fulfillment(of: [restored, finished], timeout: 3)
        XCTAssertEqual(events.values, ["collect", "networkRestored"])
        let reopened = await store.isOpen
        XCTAssertTrue(reopened)
        XCTAssertTrue(model.syncState.isPaired)
        XCTAssertNil(model.syncState.errorCategory)
        model.afterClosingProtectedStore = nil
        withExtendedLifetime(observer) {}
    }

    func testArchitectureNetworkRestoreCannotReopenStoresDuringCloseOrAfterBackgroundCompletion() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        let source = PersonalHealthFake()
        let monitor = NetworkMonitor()
        let host = try await backgroundHost(f, source: source, networkMonitor: monitor)
        host.model.startNetworkMonitoring()
        XCTAssertTrue(host.model.isNetworkMonitoring)
        let stores = host.model.protectedStores
        let gate = RelayReadGate()
        let gated = SyncPauseState()
        let partialClose = expectation(description: "personal database closed while direct database remains open")
        host.model.afterClosingProtectedStore = { index in
            if index == 1, !gated.isPaused() {
                gated.setPaused(true)
                partialClose.fulfill()
                await gate.wait()
            }
        }
        let health = HostObserverHealthStore()
        let tasks = HostBackgroundTasks()
        let timeline = HostSyncTimeline()
        let domain = "RelayAppTests.networkCloseRace.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        let completed = expectation(description: "observer completion after atomic close phase")
        let ended = expectation(description: "observer lease ends after completion")
        tasks.onEnd = { timeline.append("endBackgroundTaskCalled"); ended.fulfill() }
        let delivery = BackgroundDeliveryCoordinator(healthStore: health,
            selectionStore: HealthSelectionStore(userDefaults: defaults), backgroundTasks: tasks,
            debounceDuration: .zero, closeBarrier: { await host.waitForBackgroundCloseBarrier() }, runner: { trigger in
                let outcome = await host.runBackgroundSync(trigger: trigger)
                for store in stores { let open = await store.isOpen; XCTAssertFalse(open) }
                timeline.append("storesClosed")
                return outcome
            })
        addTeardownBlock { @MainActor in
            await gate.open()
            host.model.afterClosingProtectedStore = nil
            host.model.stopNetworkMonitoring()
            await delivery.disableAll()
            UserDefaults(suiteName: domain)?.removePersistentDomain(forName: domain)
        }
        delivery.syncRegistrations(for: [.sleep], eligible: true)
        health.send { timeline.append("observerCompletionCalled"); completed.fulfill() }
        await fulfillment(of: [partialClose], timeout: 3)
        XCTAssertTrue(host.model.isBusy)
        XCTAssertTrue(host.model.isProtectedStoreBusy)
        XCTAssertEqual(host.model.closingProtectedStoresCount, 1)
        let personalOpen = await f.controller.healthState.isOpen
        let directOpen = await stores[2].isOpen
        XCTAssertFalse(personalOpen)
        XCTAssertTrue(directOpen)
        let count = source.queries
        let reentrant = await host.model.sync(trigger: .networkRestored)
        XCTAssertNil(reentrant)
        let unexpected = expectation(description: "network callbacks cannot query while closing or in background")
        unexpected.isInverted = true
        source.beforeQuery = { unexpected.fulfill() }
        monitor.onNetworkRestored?()
        await fulfillment(of: [unexpected], timeout: 0.03)
        XCTAssertEqual(source.queries, count)
        let stillClosed = await f.controller.healthState.isOpen
        XCTAssertFalse(stillClosed)
        XCTAssertTrue(tasks.ended.isEmpty)
        await gate.open()
        await fulfillment(of: [completed, ended], timeout: 3)
        XCTAssertEqual(timeline.values, ["storesClosed", "observerCompletionCalled", "endBackgroundTaskCalled"])
        XCTAssertEqual(tasks.ended.count, 1)
        XCTAssertFalse(host.model.isClosingProtectedStores)
        let backgroundQuery = expectation(description: "background network restore never reopens closed stores")
        backgroundQuery.isInverted = true
        source.beforeQuery = { backgroundQuery.fulfill() }
        monitor.onNetworkRestored?()
        await fulfillment(of: [backgroundQuery], timeout: 0.03)
        for store in stores { let open = await store.isOpen; XCTAssertFalse(open) }
        XCTAssertEqual(source.queries, count)
        let foregroundRead = expectation(description: "network restoration works again in unlocked foreground")
        let foregroundFinished = expectation(description: "foreground network sync finishes")
        let observer = host.model.$syncOperationActive.dropFirst().sink { if !$0 { foregroundFinished.fulfill() } }
        source.beforeQuery = { foregroundRead.fulfill() }
        host.setRelayForegroundActive(true)
        monitor.onNetworkRestored?()
        await fulfillment(of: [foregroundRead, foregroundFinished], timeout: 4)
        XCTAssertGreaterThan(source.queries, count)
        host.setRelayForegroundActive(false)
        host.model.afterClosingProtectedStore = nil
        withExtendedLifetime(observer) {}
    }

    func testBackgroundSharesEightRequestsWithThirtySixDueReceipts() async throws {
        for shortcut in [false, true] {
            for pending in [1, 8] {
                let f = try PersonalRelayFixture()
                _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
                try await f.controller.activateFamily()
                let old = Date() - 120
                try await seedRelayQueue(f, to: 36, now: old)
                let initial = try await f.controller.outbox.synchronizePass(maxRequests: 36, now: old)
                XCTAssertEqual(initial.snapshot.awaitingMac, 36)
                // The HealthKit read adds one more upload in the actual background entry point.
                try await seedRelayQueue(f, to: 36 + pending - 1)
                let host = try await backgroundHost(f, source: PersonalHealthFake())
                let before = await f.relay.requestCount
                if shortcut {
                    _ = await host.syncFromShortcut()
                } else {
                    _ = await host.runBackgroundSync(trigger: .healthKitObserver)
                }
                let methods = await f.relay.methods.dropFirst(before)
                let expected = pending == 1 ? ["POST"] + Array(repeating: "GET", count: 7)
                    : Array(repeating: ["POST", "GET"], count: 4).flatMap { $0 }
                XCTAssertEqual(Array(methods), expected)
                XCTAssertEqual(host.model.syncState.relayPendingUpload, pending == 1 ? 0 : 4)
                let entry = try XCTUnwrap(SyncJournal(root: { f.root }).read().last)
                XCTAssertEqual(entry.source, shortcut ? .shortcut : .healthKitObserver)
                XCTAssertFalse(entry.startedInForeground)
                XCTAssertEqual(entry.status, .completed)
                XCTAssertEqual(entry.requests, 8)
                XCTAssertEqual(entry.uploads, pending == 1 ? 1 : 4)
                XCTAssertEqual(entry.accepted, entry.uploads)
                XCTAssertEqual(entry.confirmed, 0)
                XCTAssertEqual(entry.pending, pending == 1 ? 0 : 4)
                XCTAssertEqual(entry.awaiting, 36 + entry.uploads)
            }
        }
    }

    func testSyncJournalCapturesObserverAtStartAndDropsDeletedCycles() async throws {
        for deleting in [false, true] {
            let f = try PersonalRelayFixture()
            try await f.activate()
            let fixture = try await deliveryFixture(f)
            let journal = try XCTUnwrap(fixture.host.model.syncJournal)
            let gate = RelayReadGate()
            let entered = expectation(description: "observer closing")
            let done = expectation(description: "observer released")
            fixture.runner.beforeClose = { entered.fulfill(); await gate.wait() }
            if deleting {
                fixture.tasks.onBegin = { [weak tasks = fixture.tasks] _ in tasks?.expire() }
            }
            fixture.delivery.receiveObserverUpdate(completionHandler: { done.fulfill() },
                error: deleting ? nil : PhoneOutboxError.storageUnavailable)
            await fulfillment(of: [entered], timeout: 3)
            if deleting {
                await fixture.host.model.removeLocalData(.deleteLocal)
                XCTAssertFalse(fixture.host.model.requiresRemovalRetry)
            } else {
                try await Task.sleep(for: .milliseconds(20))
                fixture.host.setRelayForegroundActive(true)
            }
            await gate.open()
            await fulfillment(of: [done], timeout: 3)
            fixture.host.setRelayForegroundActive(false)
            let entries = try journal.read()
            if deleting {
                XCTAssertTrue(entries.isEmpty)
            } else {
                let entry = try XCTUnwrap(entries.first { $0.source == .healthKitObserver })
                XCTAssertEqual(entry.status, .failed)
                XCTAssertFalse(entry.startedInForeground)
                XCTAssertGreaterThanOrEqual(entry.elapsedMS, 15)
            }
        }
    }

    func testSyncJournalDistinguishesLockDuringRequestAndForegroundRecovery() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        let source = PersonalHealthFake()
        let lock = SyncPauseState()
        let host = try await backgroundHost(f, source: source, dataAvailable: { !lock.isPaused() })
        let journal = try XCTUnwrap(host.model.syncJournal)
        await f.relay.observeRequests { lock.setPaused(true) }
        _ = await host.runBackgroundSync(trigger: .healthKitObserver)
        XCTAssertTrue(try journal.read().isEmpty)
        lock.setPaused(false)
        journal.flush()
        let interrupted = try XCTUnwrap(journal.read().last)
        XCTAssertEqual(interrupted.requests, 1)
        XCTAssertEqual(interrupted.status, .interrupted)
        await f.relay.observeRequests {}
        source.queryError = PhoneOutboxError.storageUnavailable
        _ = await host.runBackgroundSync(trigger: .healthKitObserver)
        XCTAssertNotNil(host.model.syncState.relayLocalIssue)
        try await seedRelayQueue(f, to: 2)
        host.setRelayForegroundActive(true)
        await host.model.syncOnForeground()
        let recovery = try XCTUnwrap(journal.read().last)
        XCTAssertEqual(recovery.source, .foreground)
        XCTAssertGreaterThan(recovery.uploads, 0)
        host.setRelayForegroundActive(false)
    }

    func testSyncJournalLockWhileReadingBeforeHTTPIsInterrupted() async throws {
        let f = try PersonalRelayFixture()
        _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
        try await f.controller.activateFamily()
        let source = PersonalHealthFake()
        let lock = SyncPauseState()
        source.beforeQuery = { lock.setPaused(true) }
        source.queryError = CancellationError()
        let host = try await backgroundHost(f, source: source, dataAvailable: { !lock.isPaused() })
        _ = await host.syncFromShortcut()
        let journal = try XCTUnwrap(host.model.syncJournal)
        XCTAssertEqual(source.queries, 1)
        XCTAssertTrue(try journal.read().isEmpty)
        lock.setPaused(false)
        journal.flush()
        let entry = try XCTUnwrap(journal.read().last)
        XCTAssertEqual(entry.source, .shortcut)
        XCTAssertEqual(entry.requests, 0)
        XCTAssertEqual(entry.status, .interrupted)
    }

    func testSyncJournalCombinesReceiptPassAndSuccessfulCollectionRecovery() async throws {
        for foreground in [true, false] {
            let f = try PersonalRelayFixture()
            try await f.activate()
            let source = PersonalHealthFake()
            source.queryError = PhoneOutboxError.storageUnavailable
            do {
                _ = try await f.controller.collect(groups: [.sleep], healthStore: source, now: Date() - 120)
                XCTFail("expected a persisted collection failure")
            } catch { XCTAssertNotNil(f.controller.collectionFailure) }
            source.queryError = nil
            try await seedRelayQueue(f, to: 1)
            let host = try await backgroundHost(f, source: source)
            XCTAssertNotNil(host.model.syncState.relayLocalIssue)
            host.model.setRelayForegroundActive(foreground)
            if foreground { await host.model.syncOnForeground() }
            else { await host.model.sync(trigger: .networkRestored) }
            XCTAssertNil(host.model.syncState.relayLocalIssue)
            let logs = try XCTUnwrap(host.model.syncJournal).read()
            XCTAssertEqual(logs.count, 1)
            let entry = try XCTUnwrap(logs.last)
            XCTAssertEqual(entry.source, foreground ? .foreground : .networkRestored)
            XCTAssertEqual(entry.status, .completed)
            XCTAssertEqual(entry.requests, foreground ? 2 : 1)
            XCTAssertEqual(entry.accepted, entry.requests)
            XCTAssertEqual(entry.pending, foreground ? 0 : 1)
            XCTAssertEqual(entry.awaiting, entry.accepted)
        }
    }

    func testSyncJournalDropsEarlierQueueSnapshotOnCancellationAfterEnqueue() async throws {
        let writes = RelayBatchWriteFailure()
        let f = try PersonalRelayFixture(writeFailure: writes)
        try await f.activate()
        let source = PersonalHealthFake()
        source.queryError = PhoneOutboxError.storageUnavailable
        do {
            _ = try await f.controller.collect(groups: [.sleep], healthStore: source, now: Date() - 120)
            XCTFail("expected collection failure")
        } catch { XCTAssertNotNil(f.controller.collectionFailure) }
        source.queryError = nil
        try await seedRelayQueue(f, to: 1)
        let host = try await backgroundHost(f, source: source)
        // First persist A1 for the old batch, then enqueue one page before cancellation.
        writes.cancelTask(afterSuccessfulPublishes: 2)
        let recovery = Task { await host.model.sync(trigger: .networkRestored) }
        _ = await recovery.value
        XCTAssertTrue(recovery.isCancelled)
        let snapshot = try await f.controller.outbox.snapshot()
        XCTAssertEqual(snapshot.pendingUpload, 1)
        let logs = try XCTUnwrap(host.model.syncJournal).read()
        XCTAssertEqual(logs.count, 1)
        let entry = try XCTUnwrap(logs.last)
        XCTAssertEqual(entry.status, .interrupted)
        XCTAssertEqual(entry.requests, 1)
        XCTAssertEqual(entry.accepted, 1)
        XCTAssertNil(entry.pending)
        XCTAssertNil(entry.awaiting)
        XCTAssertNil(entry.attention)
    }

    func testSyncJournalLocksBuffersFlushesAndDeletesWithoutReplaying() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        var available = false
        let host = try await backgroundHost(f, source: PersonalHealthFake(), dataAvailable: { available })
        let disk = SyncJournal(root: { f.root })
        _ = await host.runBackgroundSync(trigger: .healthKitObserver)
        XCTAssertTrue(try disk.read().isEmpty)
        available = true
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        await host.waitForBackgroundCloseBarrier()
        let locked = try XCTUnwrap(disk.read().last)
        XCTAssertEqual(locked.status, .skippedLocked)
        XCTAssertEqual(locked.requests, 0)
        XCTAssertNil(locked.pending)
        let journal = try XCTUnwrap(host.model.syncJournal)
        journal.append(.init(source: .shortcut, startedInForeground: false), available: false)
        await host.model.removeLocalData(.deleteLocal)
        XCTAssertFalse(host.model.requiresRemovalRetry)
        journal.flush()
        XCTAssertTrue(try disk.read().isEmpty)
    }

    func testSyncJournalRotationSecurityAndFieldAllowlist() throws {
        let root = temporaryRoot()
        var resolutions = 0
        let journal = SyncJournal(root: { resolutions += 1; return root })
        for index in 0..<105 {
            let entry = SyncLogEntry(source: .healthKitObserver, startedInForeground: false)
            entry.requests = index
            journal.append(entry, available: false)
        }
        XCTAssertEqual(resolutions, 0)
        journal.flush()
        journal.append(.init(source: .shortcut, startedInForeground: false), available: true)
        let disk = SyncJournal(root: { root })
        let entries = try disk.read()
        XCTAssertEqual(entries.count, 100)
        XCTAssertEqual(entries.first?.requests, 6)
        XCTAssertEqual(entries.last?.source, .shortcut)
        let url = try disk.fileURL()
        try ProtectedFileStore.verifySecurity(of: url, permissions: 0o600)
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        let allowed: Set<String> = ["startedAt", "source", "startedInForeground", "status", "elapsedMS",
                                    "requests", "uploads", "accepted", "confirmed", "pending", "awaiting",
                                    "attention", "hasResidualWork"]
        for row in rows { XCTAssertTrue(Set(row.keys).isSubset(of: allowed)) }
    }

    func testSyncJournalCapturesPartialFailureAndFreshForegroundCounters() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        let host = try await backgroundHost(f, source: PersonalHealthFake())
        await f.relay.failNextUpload()
        _ = await host.runBackgroundSync(trigger: .healthKitObserver)
        let disk = SyncJournal(root: { f.root })
        let failed = try XCTUnwrap(disk.read().last)
        XCTAssertEqual(failed.status, .failed)
        XCTAssertEqual(failed.requests, 1)
        XCTAssertEqual(failed.uploads, 1)
        XCTAssertEqual(failed.accepted, 0)
        XCTAssertEqual(failed.pending, 1)
        host.setRelayForegroundActive(true)
        await host.model.syncOnForeground()
        let fresh = try XCTUnwrap(disk.read().last)
        XCTAssertEqual(fresh.source, .foreground)
        XCTAssertTrue(fresh.startedInForeground)
        XCTAssertEqual(fresh.requests, 0)
        XCTAssertEqual(fresh.uploads, 0)
        host.setRelayForegroundActive(false)
    }

    func testBackgroundHostAndShortcutUseOnePageEightRequestsAndCloseAllStoresBeforeReturning() async throws {
        for shortcut in [false, true] {
            let f = try PersonalRelayFixture()
            _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
            try await f.controller.activateFamily()
            try await seedRelayQueue(f, to: 24)
            let source = HistoricalPagesFake(fullPages: 12)
            let host = try await backgroundHost(f, source: source)
            let before = await f.relay.requestCount
            if shortcut {
                let message = await host.syncFromShortcut()
                XCTAssertTrue(message.contains("还有数据待读取"), message)
            } else {
                let outcome = await host.runBackgroundSync(trigger: .healthKitObserver)
                XCTAssertEqual(outcome, .init(status: .completed(hasNewData: true), hasResidualWork: true))
            }
            let after = await f.relay.requestCount
            XCTAssertEqual(after - before, 8)
            XCTAssertEqual(source.queries, 1)
            XCTAssertTrue(host.model.collectionPending)
            XCTAssertEqual(host.model.syncState.relayAwaitingMac, 8)
            XCTAssertEqual(host.model.syncState.relayCommittedCount, 0, "A1 must return without waiting for this pass's A2")
            for store in host.model.protectedStores {
                let open = await store.isOpen
                XCTAssertFalse(open)
                _ = try await store.anchor(for: HKCategoryTypeIdentifier.sleepAnalysis.rawValue)
                let reopened = await store.isOpen
                XCTAssertTrue(reopened, "closed stores reopen on their next read")
            }
            let again = await host.runBackgroundSync(trigger: .healthKitObserver)
            XCTAssertEqual(again.status, .completed(hasNewData: true))
            XCTAssertEqual(source.queries, 2)
            for store in host.model.protectedStores { let open = await store.isOpen; XCTAssertFalse(open) }
        }
    }

    func testBackgroundHostSupportsSinglePersonalRelayAndKeepsShortcutFamilyGuard() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        let source = HistoricalPagesFake(fullPages: 12)
        let host = try await backgroundHost(f, source: source)
        XCTAssertTrue(host.model.isBackgroundRelayEligible)
        XCTAssertFalse(host.model.isFamilyRelay)
        let shortcut = await host.syncFromShortcut()
        XCTAssertEqual(shortcut, "请先在 HealthBridge 完成家庭配对")
        let directShortcut = await host.model.syncFromShortcut()
        XCTAssertEqual(directShortcut, shortcut)
        XCTAssertEqual(source.queries, 0)
        let outcome = await host.runBackgroundSync(trigger: .healthKitObserver)
        XCTAssertEqual(outcome.status, .completed(hasNewData: true))
        XCTAssertEqual(source.queries, 1)
        for store in host.model.protectedStores { let open = await store.isOpen; XCTAssertFalse(open) }
    }

    func testPersonalForegroundManualAndNetworkRestoredKeepTenPageCollectionBudget() async throws {
        for trigger in [SyncTrigger.foreground, .manual, .networkRestored] {
            let f = try PersonalRelayFixture()
            try await f.activate()
            let source = HistoricalPagesFake(fullPages: 12)
            let model = relayIssueModel(f, source: source)
            _ = await model.sync(trigger: trigger)
            XCTAssertEqual(source.queries, 10, "\(trigger) must keep its own foreground pagination budget")
            XCTAssertTrue(model.collectionPending)
        }
    }

    func testBackgroundHostAndShortcutHandOffToFullForegroundPassWithoutClosingStores() async throws {
        for shortcut in [false, true] {
            let f = try PersonalRelayFixture()
            _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
            try await f.controller.activateFamily()
            let source = HistoricalPagesFake(fullPages: 12)
            let host = try await backgroundHost(f, source: source)
            let backgroundEntered = expectation(description: "background page waits")
            let foregroundEntered = expectation(description: "foreground immediately takes over")
            let backgroundGate = RelayReadGate()
            let foregroundGate = RelayReadGate()
            source.beforeQuery = {
                if source.queries == 1 { backgroundEntered.fulfill(); await backgroundGate.wait() }
                if source.queries == 2 { foregroundEntered.fulfill(); await foregroundGate.wait() }
            }
            let work = Task {
                if shortcut { _ = await host.syncFromShortcut() }
                else { _ = await host.runBackgroundSync(trigger: .healthKitObserver) }
            }
            await fulfillment(of: [backgroundEntered], timeout: 3)
            host.handleScenePhaseChanged(.active)
            await backgroundGate.open()
            await work.value
            await fulfillment(of: [foregroundEntered], timeout: 3)
            for store in host.model.protectedStores { let open = await store.isOpen; XCTAssertTrue(open) }
            let drained = expectation(description: "full foreground pass drains more than eight uploads")
            let observer = host.model.$syncOperationActive.dropFirst().sink { if !$0 { drained.fulfill() } }
            await foregroundGate.open()
            await fulfillment(of: [drained], timeout: 6)
            XCTAssertEqual(source.queries, 11, "one background page followed by ten foreground pages")
            XCTAssertEqual(host.model.syncState.relayPendingUpload, 0, "foreground drains all eleven new batches")
            XCTAssertEqual(host.model.syncState.relayAwaitingMac, 11)
            for store in host.model.protectedStores { let open = await store.isOpen; XCTAssertTrue(open) }
            host.setRelayForegroundActive(false)
            withExtendedLifetime(observer) {}
        }
    }

    func testBackgroundHostCancellationWhilePreparingClosesUnpublishedStoresBeforeReturning() async throws {
        let prepared = try await Self.prepareTestStores(root: temporaryRoot())
        let stores = [prepared.syntheticState, prepared.personalState, prepared.directState]
        let entered = expectation(description: "prepare has opened all stores")
        let cancelled = expectation(description: "cancellation reaches preparation task")
        let gate = RelayReadGate()
        let host = ProtectedAppHost(prepare: { _ in
            await withTaskCancellationHandler {
                entered.fulfill()
                await gate.wait()
            } onCancel: { cancelled.fulfill() }
            return prepared
        }, assemble: { _ in XCTFail("cancelled preparation must not publish"); return .unavailable() }, dataAvailable: { true })
        let task = Task { await host.runBackgroundSync(trigger: .healthKitObserver) }
        await fulfillment(of: [entered], timeout: 3)
        task.cancel()
        await fulfillment(of: [cancelled], timeout: 3)
        await gate.open()
        let outcome = await task.value
        XCTAssertEqual(outcome, .init(status: .interrupted, hasResidualWork: true))
        for store in stores { let open = await store.isOpen; XCTAssertFalse(open) }
        XCTAssertTrue(host.model.isPreparingStorage)
    }

    func testSceneBackgroundClosesIdleStoresWithLeaseAndSkipsActiveBackgroundEnvelope() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        let source = HistoricalPagesFake(fullPages: 12)
        let tasks = HostBackgroundTasks()
        let host = try await backgroundHost(f, source: source, tasks: tasks)
        let closed = expectation(description: "close lease ended")
        tasks.onEnd = { closed.fulfill() }
        host.handleScenePhaseChanged(.background)
        await fulfillment(of: [closed], timeout: 3)
        XCTAssertEqual(tasks.names, ["HealthBridge.CloseStores"])
        XCTAssertEqual(tasks.ended.count, 1)
        for store in host.model.protectedStores { let open = await store.isOpen; XCTAssertFalse(open) }
        for store in host.model.protectedStores { _ = try await store.anchor(for: "reopen") }
        let entered = expectation(description: "background envelope owns stores")
        let gate = RelayReadGate()
        source.beforeQuery = { entered.fulfill(); await gate.wait() }
        let work = Task { await host.runBackgroundSync(trigger: .healthKitObserver) }
        await fulfillment(of: [entered], timeout: 3)
        host.handleScenePhaseChanged(.background)
        XCTAssertEqual(tasks.names.count, 1, "an active envelope owns its own final closure")
        for store in host.model.protectedStores { let open = await store.isOpen; XCTAssertTrue(open) }
        await gate.open()
        _ = await work.value
        for store in host.model.protectedStores { let open = await store.isOpen; XCTAssertFalse(open) }
    }

    func testSceneBackgroundWaitsForCancelledForegroundAndExpirationEndsLeaseExactlyOnce() async throws {
        for expire in [false, true] {
            let f = try PersonalRelayFixture()
            try await f.activate()
            let source = HistoricalPagesFake(fullPages: 12)
            let tasks = HostBackgroundTasks()
            let host = try await backgroundHost(f, source: source, tasks: tasks)
            let entered = expectation(description: "foreground query is in flight")
            let gate = RelayReadGate()
            source.beforeQuery = { entered.fulfill(); await gate.wait() }
            host.handleScenePhaseChanged(.active)
            await fulfillment(of: [entered], timeout: 3)
            let ended = expectation(description: "idle close lease ends once")
            tasks.onEnd = { ended.fulfill() }
            host.handleScenePhaseChanged(.background)
            XCTAssertEqual(tasks.names, ["HealthBridge.CloseStores"])
            XCTAssertTrue(tasks.ended.isEmpty)
            if expire {
                tasks.expire()
                await fulfillment(of: [ended], timeout: 3)
                tasks.onEnd = nil
            }
            await gate.open()
            if !expire {
                await fulfillment(of: [ended], timeout: 3)
                tasks.onEnd = nil
            }
            else {
                // Reentering foreground must also wait for the cancelled close task to unwind.
                source.beforeQuery = nil
                host.handleScenePhaseChanged(.active)
                let ready = await host.prepareProtectedStoresIfNeeded()
                XCTAssertTrue(ready)
                // Reactivation can start a new foreground task. Drain that task and its
                // new close lease before leaving this test; the expired lease remains exact-once.
                let reclosed = expectation(description: "reactivated work and its close lease settle")
                host.handleScenePhaseChanged(.background)
                let closingID = UIBackgroundTaskIdentifier(rawValue: tasks.names.count)
                tasks.onEnd = { if tasks.ended.last == closingID { reclosed.fulfill() } }
                await fulfillment(of: [reclosed], timeout: 3)
                tasks.onEnd = nil
            }
            XCTAssertEqual(tasks.ended.filter { $0.rawValue == 1 }.count, 1)
            XCTAssertEqual(tasks.ended.count, Set(tasks.ended.map(\.rawValue)).count)
            XCTAssertEqual(Set(tasks.ended.map(\.rawValue)), Set(1...tasks.names.count))
            for store in host.model.protectedStores { let open = await store.isOpen; XCTAssertFalse(open) }
        }
    }

    func testBackgroundHostRemote401FailsWithoutDeregisteringLocalPersonalPairing() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        let host = try await backgroundHost(f, source: PersonalHealthFake())
        await f.relay.revoke(pairing: try XCTUnwrap(f.controller.draft))
        let outcome = await host.runBackgroundSync(trigger: .healthKitObserver)
        XCTAssertEqual(outcome.status, .failed)
        XCTAssertTrue(outcome.hasResidualWork)
        XCTAssertTrue(host.model.isBackgroundRelayEligible)
        for store in host.model.protectedStores { let open = await store.isOpen; XCTAssertFalse(open) }
    }

    func testSceneBackgroundPendingClosureDoesNotCloseStoresAfterForegroundReactivation() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        let source = HistoricalPagesFake(fullPages: 12)
        let tasks = HostBackgroundTasks()
        let host = try await backgroundHost(f, source: source, tasks: tasks)
        let first = expectation(description: "old foreground query waits")
        let second = expectation(description: "new foreground query takes over")
        let oldGate = RelayReadGate()
        let newGate = RelayReadGate()
        source.beforeQuery = {
            if source.queries == 1 { first.fulfill(); await oldGate.wait() }
            if source.queries == 2 { second.fulfill(); await newGate.wait() }
        }
        host.handleScenePhaseChanged(.active)
        await fulfillment(of: [first], timeout: 3)
        host.handleScenePhaseChanged(.background)
        host.handleScenePhaseChanged(.active)
        XCTAssertEqual(tasks.ended.count, 1)
        await oldGate.open()
        await fulfillment(of: [second], timeout: 3)
        for store in host.model.protectedStores { let open = await store.isOpen; XCTAssertTrue(open) }
        let finished = expectation(description: "new foreground finishes")
        let observer = host.model.$syncOperationActive.dropFirst().sink { if !$0 { finished.fulfill() } }
        await newGate.open()
        await fulfillment(of: [finished], timeout: 6)
        XCTAssertEqual(source.queries, 11)
        XCTAssertEqual(tasks.ended.count, 1)
        host.setRelayForegroundActive(false)
        withExtendedLifetime(observer) {}
    }

    func testSceneBackgroundWaitsForForegroundTaskEvenBeforeModelBecomesBusy() async throws {
        let mailbox = FamilyMailboxTestRelay()
        let f = try PersonalRelayFixture(mailbox: mailbox)
        _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
        try await f.controller.activateFamily()
        let tasks = HostBackgroundTasks()
        let host = try await backgroundHost(f, source: PersonalHealthFake(), tasks: tasks)
        let entered = expectation(description: "foreground startup awaits mailbox cleanup before isBusy")
        let gate = RelayReadGate()
        mailbox.beforeDiscard = { entered.fulfill(); await gate.wait() }
        host.handleScenePhaseChanged(.active)
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertFalse(host.model.isBusy)
        let premature = expectation(description: "store close cannot overtake foreground startup")
        premature.isInverted = true
        tasks.onEnd = { premature.fulfill() }
        host.handleScenePhaseChanged(.background)
        await fulfillment(of: [premature], timeout: 0.03)
        XCTAssertTrue(tasks.ended.isEmpty)
        for store in host.model.protectedStores { let open = await store.isOpen; XCTAssertTrue(open) }
        let closed = expectation(description: "foreground task exited before closing stores")
        tasks.onEnd = { closed.fulfill() }
        await gate.open()
        await fulfillment(of: [closed], timeout: 3)
        for store in host.model.protectedStores { let open = await store.isOpen; XCTAssertFalse(open) }
        XCTAssertEqual(tasks.ended.count, 1)
    }

    func testBackgroundHostHealthDatabaseLockIsTransientAndClosesAllStores() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        let source = PersonalHealthFake()
        source.queryError = NSError(domain: HKErrorDomain, code: HKError.errorDatabaseInaccessible.rawValue)
        let host = try await backgroundHost(f, source: source)
        let outcome = await host.runBackgroundSync(trigger: .healthKitObserver)
        XCTAssertEqual(outcome, .init(status: .interrupted, hasResidualWork: true))
        XCTAssertNil(host.model.syncState.relayLocalIssue)
        XCTAssertNil(host.model.syncState.errorCategory)
        for store in host.model.protectedStores { let open = await store.isOpen; XCTAssertFalse(open) }
    }

    func testBackgroundHostLocalIneligibilityLockedAndBusyOutcomes() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        for restriction in ["unpaired", "paused", "authorization", "synthetic", "removal", "direct"] {
            let source = PersonalHealthFake()
            let model = relayIssueModel(f, source: source, paired: restriction != "unpaired", paused: restriction == "paused",
                authorizationStates: restriction == "authorization" ? [:] : [.sleep: .requested],
                pendingRemoval: { restriction == "removal" }, isRelay: restriction != "direct",
                dataMode: restriction == "synthetic" ? .synthetic : .personal)
            let host = ProtectedAppHost(stateName: nil, build: { model }, dataAvailable: { true })
            let outcome = await host.runBackgroundSync(trigger: .healthKitObserver)
            XCTAssertEqual(outcome.status, .skippedIneligible(shouldDeregister: true), restriction)
            XCTAssertEqual(source.queries, 0)
        }
        let locked = ProtectedAppHost(prepare: { _ in XCTFail("locked must not prepare"); throw CancellationError() }, dataAvailable: { false })
        let lockedOutcome = await locked.runBackgroundSync(trigger: .healthKitObserver)
        XCTAssertEqual(lockedOutcome, .init(status: .skippedLocked, hasResidualWork: true))
        let failed = ProtectedAppHost(prepare: { _ in throw HealthStateStoreError.invalidDatabase }, dataAvailable: { true })
        let failedOutcome = await failed.runBackgroundSync(trigger: .healthKitObserver)
        XCTAssertEqual(failedOutcome, .init(status: .failed, hasResidualWork: true))
        let source = HistoricalPagesFake(fullPages: 12)
        let host = try await backgroundHost(f, source: source)
        let entered = expectation(description: "first envelope owns the pass")
        let gate = RelayReadGate()
        source.beforeQuery = { entered.fulfill(); await gate.wait() }
        let first = Task { await host.runBackgroundSync(trigger: .healthKitObserver) }
        await fulfillment(of: [entered], timeout: 3)
        let busy = await host.runBackgroundSync(trigger: .shortcut)
        XCTAssertEqual(busy, .init(status: .skippedBusy, hasResidualWork: true))
        let entries = try XCTUnwrap(host.model.syncJournal).read()
        XCTAssertEqual(entries.last?.source, .shortcut)
        XCTAssertEqual(entries.last?.status, .skippedBusy)
        XCTAssertEqual(entries.last?.requests, 0)
        XCTAssertNil(entries.last?.pending)
        XCTAssertTrue(host.model.isBackgroundRelayEligible, "busy is never local ineligibility")
        await gate.open()
        _ = await first.value
    }

    func testSyncJournalRetainsAcknowledgedUploadOnInterruptedPollAndSeparatesA2() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        let old = Date() - 120
        try await seedRelayQueue(f, to: 1, now: old)
        _ = try await f.controller.outbox.synchronizePass(now: old)
        let host = try await backgroundHost(f, source: PersonalHealthFake())
        let disk = SyncJournal(root: { f.root })
        await f.relay.cancelNextPoll()
        let outcome = await Task { await host.runBackgroundSync(trigger: .healthKitObserver) }.value
        XCTAssertEqual(outcome.status, .interrupted)
        let first = try XCTUnwrap(disk.read().last)
        XCTAssertEqual(first.status, .interrupted)
        XCTAssertEqual(first.requests, 2)
        XCTAssertEqual(first.uploads, 1)
        XCTAssertEqual(first.accepted, 1)
        XCTAssertEqual(first.confirmed, 0)
        try await f.relay.commit(pairing: XCTUnwrap(f.controller.draft), receiptKey: f.receipt)
        _ = await host.runBackgroundSync(trigger: .healthKitObserver)
        let second = try XCTUnwrap(disk.read().last)
        XCTAssertEqual(second.confirmed, 1)
        XCTAssertEqual(second.uploads, 0)
        XCTAssertEqual(second.accepted, 0)
        XCTAssertEqual(second.awaiting, 1)
    }

    func testSyncJournalDoesNotBlockSyncOnWriteFailureAndRecovers() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        let host = try await backgroundHost(f, source: PersonalHealthFake())
        let journal = try XCTUnwrap(host.model.syncJournal)
        let directory = try journal.fileURL().deletingLastPathComponent()
        try Data().write(to: directory)
        let outcome = await host.runBackgroundSync(trigger: .healthKitObserver)
        XCTAssertEqual(outcome.status, .completed(hasNewData: true))
        try FileManager.default.removeItem(at: directory)
        journal.flush()
        let record = try XCTUnwrap(journal.read().last)
        XCTAssertEqual(record.accepted, 1)
        XCTAssertEqual(record.awaiting, 1)
        await f.relay.limitNextRequest(retryAfter: 45)
        try await seedRelayQueue(f, to: 2)
        _ = await host.runBackgroundSync(trigger: .healthKitObserver)
        let limited = try XCTUnwrap(journal.read().last)
        XCTAssertEqual(limited.status, .rateLimited)
        XCTAssertEqual(limited.uploads, 1)
        XCTAssertEqual(limited.accepted, 0)
    }

    func testBackgroundHostBusyObserversWaitForShortcutOrNetworkWorkAndCloseBeforeReturning() async throws {
        for (shortcut, cancelObservers) in [(true, false), (false, false), (true, true), (false, true)] {
            let f = try PersonalRelayFixture()
            _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
            try await f.controller.activateFamily()
            let source = HistoricalPagesFake(fullPages: 12)
            let tasks = HostBackgroundTasks()
            let host = try await backgroundHost(f, source: source, tasks: tasks)
            let entered = expectation(description: "existing background work holds SQLite")
            let gate = RelayReadGate()
            source.beforeQuery = { if source.queries == 1 { entered.fulfill(); await gate.wait() } }
            let work = Task {
                if shortcut { _ = await host.syncFromShortcut() }
                else { _ = await host.model.sync(trigger: .networkRestored) }
            }
            await fulfillment(of: [entered], timeout: 3)
            let closed = XCTestExpectation(description: "idle-close lease ends after foreign network work")
            tasks.onEnd = { closed.fulfill() }
            if !shortcut, !cancelObservers { host.handleScenePhaseChanged(.background) }
            let existingLeaseCount = tasks.names.count
            let started = expectation(description: "both observers enter")
            started.expectedFulfillmentCount = 2
            let premature = XCTestExpectation(description: "observer cannot return while the owner is running")
            premature.isInverted = true
            let released = SyncPauseState()
            let returned = expectation(description: "both observer waiters return")
            returned.expectedFulfillmentCount = 2
            let observers = [BackgroundSyncTrigger.healthKitObserver, .backgroundAppRefresh].map { trigger in
                Task {
                    started.fulfill()
                    let outcome = await host.runBackgroundSync(trigger: trigger)
                    if !released.isPaused() { premature.fulfill() }
                    for store in host.model.protectedStores { let open = await store.isOpen; XCTAssertFalse(open) }
                    returned.fulfill()
                    return outcome
                }
            }
            await fulfillment(of: [started], timeout: 3)
            if cancelObservers {
                for observer in observers { observer.cancel() }
            }
            await fulfillment(of: [premature], timeout: 0.03)
            if !cancelObservers {
                XCTAssertEqual(tasks.names.count, existingLeaseCount, "rejected observers preserve the existing close lease")
            }
            let busyShortcut = await host.syncFromShortcut()
            XCTAssertEqual(busyShortcut, "HealthBridge 正在执行其他操作，请稍后查看同步状态")
            if !shortcut { XCTAssertEqual(tasks.names.count, 1, "foreign busy work has exactly one closing fallback") }
            XCTAssertTrue(host.model.isBusy)
            released.setPaused(true)
            await gate.open()
            await work.value
            await fulfillment(of: [returned], timeout: 6)
            for observer in observers {
                observer.cancel() // Also bounds cleanup if a failed assertion exposed a stuck waiter.
                let outcome = await observer.value
                XCTAssertEqual(outcome.status, cancelObservers ? .interrupted : .skippedBusy)
            }
            if !cancelObservers {
                let log = try XCTUnwrap(host.model.syncJournal).read()
                let observer = try XCTUnwrap(log.first { $0.source == .healthKitObserver })
                XCTAssertEqual(observer.busySource, shortcut ? .shortcut : .networkRestored)
            }
            if !shortcut { await fulfillment(of: [closed], timeout: 3) }
            for store in host.model.protectedStores { let open = await store.isOpen; XCTAssertFalse(open) }
            XCTAssertEqual(source.queries, shortcut || cancelObservers ? 1 : 10)
        }
    }

    func testBackgroundHostCoordinatorDeadlineWaitsForStoresBeforeObserverCompletionAndTaskEnd() async throws {
        for (shortcut, systemExpiration) in [(true, false), (false, false), (true, true), (false, true)] {
            let f = try PersonalRelayFixture()
            _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
            try await f.controller.activateFamily()
            let source = HistoricalPagesFake(fullPages: 12)
            let host = try await backgroundHost(f, source: source)
            let stores = host.model.protectedStores
            let timeline = HostSyncTimeline()
            let entered = expectation(description: "background owner waits in a query")
            let cancelled = expectation(description: "deadline cancellation reaches the real collection task")
            let gate = RelayReadGate()
            source.beforeQuery = {
                if source.queries == 1 {
                    await withTaskCancellationHandler { entered.fulfill(); await gate.wait() }
                    onCancel: { timeline.append("workCancelled"); cancelled.fulfill() }
                }
            }
            let work = Task {
                if shortcut { _ = await host.syncFromShortcut() }
                else { _ = await host.model.sync(trigger: .networkRestored) }
            }
            await fulfillment(of: [entered], timeout: 3)
            let domain = "RelayAppTests.observer.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
            let health = HostObserverHealthStore()
            let tasks = HostBackgroundTasks()
            let runnerEntered = expectation(description: "coordinator runner joins the busy host")
            let completed = expectation(description: "observer completion follows closure")
            let ended = expectation(description: "coordinator task ends after completion")
            let premature = expectation(description: "deadline never releases completion before the query unwinds")
            premature.isInverted = true
            tasks.onEnd = { timeline.append("endBackgroundTaskCalled"); ended.fulfill() }
            let coordinator = BackgroundDeliveryCoordinator(healthStore: health,
                selectionStore: HealthSelectionStore(userDefaults: defaults), backgroundTasks: tasks,
                debounceDuration: .milliseconds(1),
                softDeadlineDuration: systemExpiration ? .seconds(1) : .milliseconds(20), runner: { trigger in
                    runnerEntered.fulfill()
                    let outcome = await host.runBackgroundSync(trigger: trigger)
                    for store in stores { let open = await store.isOpen; XCTAssertFalse(open) }
                    XCTAssertEqual(outcome.status, .interrupted)
                    timeline.append("storesClosed")
                    return outcome
                })
            addTeardownBlock {
                await gate.open()
                await coordinator.disableAll()
                UserDefaults(suiteName: domain)?.removePersistentDomain(forName: domain)
            }
            coordinator.syncRegistrations(for: [.sleep], eligible: true)
            health.send {
                if !timeline.values.contains("storesClosed") { premature.fulfill() }
                timeline.append("observerCompletionCalled")
                completed.fulfill()
            }
            await fulfillment(of: [runnerEntered], timeout: 3)
            if systemExpiration { tasks.expire() }
            await fulfillment(of: [cancelled], timeout: 3)
            await fulfillment(of: [premature], timeout: 0.03)
            XCTAssertFalse(timeline.values.contains("observerCompletionCalled"))
            XCTAssertTrue(tasks.ended.isEmpty)
            await gate.open()
            await work.value
            await fulfillment(of: [completed, ended], timeout: 3)
            let events = timeline.values
            XCTAssertLessThan(try XCTUnwrap(events.firstIndex(of: "storesClosed")),
                              try XCTUnwrap(events.firstIndex(of: "observerCompletionCalled")))
            XCTAssertLessThan(try XCTUnwrap(events.firstIndex(of: "observerCompletionCalled")),
                              try XCTUnwrap(events.firstIndex(of: "endBackgroundTaskCalled")))
            XCTAssertEqual(tasks.ended.count, 1)
        }
    }

    func testDeliveryCloseBarrierDebounceExpirationAndIdleErrorsWaitForBusyHostOrForegroundHandoff() async throws {
        for shortcut in [true, false] {
            for mode in ["debounceSoft", "debounceSystem", "errorNatural", "errorSoft", "errorSystem", "debounceForeground"] {
                let f = try PersonalRelayFixture()
                _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
                try await f.controller.activateFamily()
                let source = PersonalHealthFake()
                let host = try await backgroundHost(f, source: source)
                let stores = host.model.protectedStores
                let timeline = HostSyncTimeline()
                let gate = RelayReadGate()
                let entered = expectation(description: "background query owns SQLite")
                let cancelled = XCTestExpectation(description: "barrier cancellation reaches existing work")
                let cancellation = SyncPauseState()
                source.beforeQuery = {
                    if source.queries == 1 {
                        await withTaskCancellationHandler { entered.fulfill(); await gate.wait() }
                        onCancel: { cancellation.setPaused(true); cancelled.fulfill() }
                    }
                }
                let work = Task {
                    if shortcut { _ = await host.syncFromShortcut() }
                    else { _ = await host.model.sync(trigger: .networkRestored) }
                }
                await fulfillment(of: [entered], timeout: 3)
                let domain = "RelayAppTests.closeBarrier.\(UUID().uuidString)"
                let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
                let health = HostObserverHealthStore()
                let tasks = HostBackgroundTasks()
                let began = expectation(description: "observer lease began")
                let barrierEntered = expectation(description: "observer waits on the real Host barrier")
                let completed = expectation(description: "observer completion follows closure or foreground handoff")
                let ended = expectation(description: "observer lease ends last")
                let premature = expectation(description: "no callback or end while background query still owns stores")
                premature.isInverted = true
                let handoff = mode == "debounceForeground"
                let errorOnly = mode.hasPrefix("error")
                let natural = mode == "errorNatural"
                let system = mode == "debounceSystem" || mode == "errorSystem" || handoff
                tasks.onBegin = { _ in began.fulfill() }
                tasks.onEnd = {
                    if timeline.values.isEmpty { premature.fulfill() }
                    timeline.append("endBackgroundTaskCalled"); ended.fulfill()
                }
                let coordinator = BackgroundDeliveryCoordinator(healthStore: health,
                    selectionStore: HealthSelectionStore(userDefaults: defaults), backgroundTasks: tasks,
                    debounceDuration: .seconds(1), softDeadlineDuration: system || natural ? .seconds(2) : .milliseconds(20),
                    closeBarrier: {
                        barrierEntered.fulfill()
                        await host.waitForBackgroundCloseBarrier()
                        for store in stores {
                            let open = await store.isOpen
                            XCTAssertEqual(open, handoff, mode)
                        }
                        timeline.append(handoff ? "foregroundHandoff" : "storesClosed")
                    }, runner: { _ in
                        XCTFail("debounce cancellation and error-only cycles must never run sync")
                        return .init(status: .failed, hasResidualWork: true)
                    })
                addTeardownBlock {
                    await gate.open()
                    await work.value
                    await coordinator.disableAll()
                    UserDefaults(suiteName: domain)?.removePersistentDomain(forName: domain)
                }
                coordinator.syncRegistrations(for: [.sleep], eligible: true)
                health.send(error: errorOnly ? NSError(domain: "test.observer", code: 1) : nil) {
                    if timeline.values.isEmpty { premature.fulfill() }
                    timeline.append("observerCompletionCalled"); completed.fulfill()
                }
                await fulfillment(of: [began], timeout: 3)
                if system { tasks.expire() }
                await fulfillment(of: [barrierEntered], timeout: 3)
                if !natural { await fulfillment(of: [cancelled], timeout: 3) }
                await fulfillment(of: [premature], timeout: 0.03)
                XCTAssertTrue(tasks.ended.isEmpty)
                XCTAssertEqual(cancellation.isPaused(), !natural, mode)
                if handoff {
                    host.setRelayForegroundActive(true)
                    await fulfillment(of: [completed, ended], timeout: 3)
                    for store in stores { let open = await store.isOpen; XCTAssertTrue(open) }
                    host.setRelayForegroundActive(false)
                }
                await gate.open()
                await work.value
                if !handoff { await fulfillment(of: [completed, ended], timeout: 3) }
                XCTAssertEqual(timeline.values,
                    [handoff ? "foregroundHandoff" : "storesClosed", "observerCompletionCalled", "endBackgroundTaskCalled"], mode)
                XCTAssertEqual(tasks.ended.count, 1)
                XCTAssertEqual(source.queries, 1, "error and expired debounce never start an extra read")
            }
        }
    }

    func testDeliveryIdleErrorWaitsForUnpublishedColdPreparationStoresToCloseIncludingExpiration() async throws {
        for mode in ["normal", "softDeadline", "systemExpiration"] {
            let root = temporaryRoot()
            let probe = UnpublishedHostStoresProbe()
            let gate = RelayReadGate()
            let opened = expectation(description: "cold preparation opened real SQLite before publication")
            let preparationCancelled = expectation(description: "background idle closure cancels unused preparation")
            let closeTasks = HostBackgroundTasks()
            let idleClosed = expectation(description: "idle store closure finished")
            closeTasks.onEnd = { idleClosed.fulfill() }
            let host = ProtectedAppHost(prepare: { signal in
                let prepared = try await Self.prepareTestStores(root: root, stopSignal: signal)
                // Empty stores stay read-only and unopened until their first write.
                // Materialize all three handles before suspending publication.
                for store in [prepared.syntheticState, prepared.personalState, prepared.directState] {
                    try await store.clearAnchors()
                }
                await probe.record(prepared)
                await withTaskCancellationHandler { opened.fulfill(); await gate.wait() }
                onCancel: { preparationCancelled.fulfill() }
                return prepared
            }, assemble: { _ in
                XCTFail("cancelled unpublished preparation must never install a model")
                return .unavailable()
            }, dataAvailable: { true }, backgroundTasks: closeTasks)
            host.setRelayForegroundActive(true)
            let preparing = Task { await host.prepareProtectedStoresIfNeeded() }
            await fulfillment(of: [opened], timeout: 3)
            let captured = await probe.prepared
            let prepared = try XCTUnwrap(captured)
            let stores = [prepared.syntheticState, prepared.personalState, prepared.directState]
            for store in stores { let open = await store.isOpen; XCTAssertTrue(open) }
            XCTAssertTrue(host.model.isPreparingStorage)
            XCTAssertTrue(host.model.protectedStores.isEmpty, "only the unpublished batch owns these handles")
            host.handleScenePhaseChanged(.background)
            await fulfillment(of: [preparationCancelled], timeout: 3)
            XCTAssertTrue(closeTasks.ended.isEmpty, "idle closer is still waiting for prepareTask")

            let timeline = HostSyncTimeline()
            let domain = "RelayAppTests.unpublishedBarrier.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
            let health = HostObserverHealthStore()
            let tasks = HostBackgroundTasks()
            let barrierEntered = expectation(description: "idle observer error entered Host barrier")
            let expired = XCTestExpectation(description: "deadline cancels the waiting observer barrier")
            expired.assertForOverFulfill = true
            let completed = expectation(description: "observer completes after unpublished SQLite closes")
            let ended = expectation(description: "observer lease ends after completion")
            let premature = expectation(description: "no observer completion or lease end before unpublished stores close")
            premature.isInverted = true
            tasks.onEnd = {
                if !timeline.values.contains("unpublishedStoresClosed") { premature.fulfill() }
                timeline.append("endBackgroundTaskCalled"); ended.fulfill()
            }
            let coordinator = BackgroundDeliveryCoordinator(healthStore: health,
                selectionStore: HealthSelectionStore(userDefaults: defaults), backgroundTasks: tasks,
                debounceDuration: .seconds(30),
                softDeadlineDuration: mode == "softDeadline" ? .milliseconds(20) : .seconds(2),
                closeBarrier: {
                    await withTaskCancellationHandler {
                        barrierEntered.fulfill()
                        await host.waitForBackgroundCloseBarrier()
                    } onCancel: { expired.fulfill() }
                    for store in stores { let open = await store.isOpen; XCTAssertFalse(open, mode) }
                    for store in await host.model.protectedStores { let open = await store.isOpen; XCTAssertFalse(open, mode) }
                    timeline.append("unpublishedStoresClosed")
                }, runner: { _ in
                    XCTFail("observer errors only wait for cleanup, never run sync")
                    return .init(status: .failed, hasResidualWork: true)
                })
            addTeardownBlock {
                await gate.open()
                _ = await preparing.value
                await coordinator.disableAll()
                UserDefaults(suiteName: domain)?.removePersistentDomain(forName: domain)
            }
            coordinator.syncRegistrations(for: [.sleep], eligible: true)
            health.send(error: NSError(domain: "test.observer", code: 1)) {
                if !timeline.values.contains("unpublishedStoresClosed") { premature.fulfill() }
                timeline.append("observerCompletionCalled"); completed.fulfill()
            }
            await fulfillment(of: [barrierEntered], timeout: 3)
            if mode == "systemExpiration" { tasks.expire() }
            if mode != "normal" { await fulfillment(of: [expired], timeout: 3) }
            await fulfillment(of: [premature], timeout: 0.03)
            XCTAssertTrue(tasks.ended.isEmpty)
            XCTAssertTrue(host.model.isPreparingStorage)
            for store in stores { let open = await store.isOpen; XCTAssertTrue(open, mode) }
            await gate.open()
            await fulfillment(of: [completed, ended, idleClosed], timeout: 3)
            let installed = await preparing.value
            XCTAssertFalse(installed)
            for store in stores { let open = await store.isOpen; XCTAssertFalse(open, mode) }
            XCTAssertEqual(timeline.values,
                ["unpublishedStoresClosed", "observerCompletionCalled", "endBackgroundTaskCalled"], mode)
            XCTAssertEqual(tasks.ended.count, 1)
        }
    }

    func testDeliveryIdleErrorBarrierReturnsPromptlyForClosedStoresAndPreservesForegroundStores() async throws {
        for foreground in [false, true] {
            let f = try PersonalRelayFixture()
            try await f.activate()
            let source = PersonalHealthFake()
            let host = try await backgroundHost(f, source: source)
            if foreground { host.setRelayForegroundActive(true) }
            else { await host.model.closeProtectedStores() }
            let tasks = HostBackgroundTasks()
            let domain = "RelayAppTests.idleError.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
            let completed = expectation(description: "idle error barrier does not debounce or start sync")
            let ended = expectation(description: "idle error lease ends promptly")
            tasks.onEnd = { ended.fulfill() }
            let coordinator = BackgroundDeliveryCoordinator(healthStore: HostObserverHealthStore(),
                selectionStore: HealthSelectionStore(userDefaults: defaults), backgroundTasks: tasks,
                debounceDuration: .seconds(30), closeBarrier: { await host.waitForBackgroundCloseBarrier() },
                runner: { _ in XCTFail("error never starts runner"); return .init(status: .failed, hasResidualWork: true) })
            coordinator.receiveObserverUpdate(completionHandler: { completed.fulfill() }, error: NSError(domain: "test.observer", code: 1))
            await fulfillment(of: [completed, ended], timeout: 2)
            for store in host.model.protectedStores { let open = await store.isOpen; XCTAssertEqual(open, foreground) }
            XCTAssertEqual(source.queries, 0)
            XCTAssertEqual(tasks.ended.count, 1)
            host.setRelayForegroundActive(false)
            defaults.removePersistentDomain(forName: domain)
        }
    }

    func testBackgroundHostNetworkIdleEdgeClosesOpenStoresAndCoordinatorStillFinalizesInOrder() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        let source = HistoricalPagesFake(fullPages: 12)
        let closeTasks = HostBackgroundTasks()
        let host = try await backgroundHost(f, source: source, tasks: closeTasks)
        let stores = host.model.protectedStores
        let edge = expectation(description: "idle closure begins after isBusy has already become false")
        let closed = expectation(description: "foreign network work gets its missing close")
        closeTasks.onBegin = { _ in XCTAssertFalse(host.model.isBusy); edge.fulfill() }
        closeTasks.onEnd = { closed.fulfill() }
        let timeline = HostSyncTimeline()
        let domain = "RelayAppTests.idleEdge.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        let health = HostObserverHealthStore()
        let tasks = HostBackgroundTasks()
        let completed = expectation(description: "observer completes after the edge cleanup and its own cleanup")
        let ended = expectation(description: "coordinator lease ends last")
        tasks.onEnd = { timeline.append("endBackgroundTaskCalled"); ended.fulfill() }
        let coordinator = BackgroundDeliveryCoordinator(healthStore: health,
            selectionStore: HealthSelectionStore(userDefaults: defaults), backgroundTasks: tasks,
            debounceDuration: .milliseconds(1), runner: { trigger in
                let outcome = await host.runBackgroundSync(trigger: trigger)
                for store in stores { let open = await store.isOpen; XCTAssertFalse(open) }
                timeline.append("storesClosed")
                return outcome
            })
        addTeardownBlock {
            await coordinator.disableAll()
            UserDefaults(suiteName: domain)?.removePersistentDomain(forName: domain)
        }
        coordinator.syncRegistrations(for: [.sleep], eligible: true)
        for store in stores { let open = await store.isOpen; XCTAssertTrue(open) }
        _ = await host.model.sync(trigger: .networkRestored)
        XCTAssertFalse(host.model.isBusy)
        await fulfillment(of: [edge, closed], timeout: 3)
        XCTAssertEqual(closeTasks.names, ["HealthBridge.CloseStores"])
        for store in stores { let open = await store.isOpen; XCTAssertFalse(open) }
        health.send { timeline.append("observerCompletionCalled"); completed.fulfill() }
        await fulfillment(of: [completed, ended], timeout: 3)
        let events = timeline.values
        XCTAssertLessThan(try XCTUnwrap(events.firstIndex(of: "storesClosed")),
                          try XCTUnwrap(events.firstIndex(of: "observerCompletionCalled")))
        XCTAssertLessThan(try XCTUnwrap(events.firstIndex(of: "observerCompletionCalled")),
                          try XCTUnwrap(events.firstIndex(of: "endBackgroundTaskCalled")))
    }

    func testBackgroundHostAuthorizationPromptNeverBlocksCoordinatorStoreClosureOrExpiration() async throws {
        for mode in ["normal", "debounceSoftDeadline", "debounceSystemExpiration", "runningSoftDeadline", "runningSystemExpiration"] {
            let f = try PersonalRelayFixture()
            _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
            try await f.controller.activateFamily()
            let source = PersonalHealthFake()
            let authorization = RelayReadGate()
            let authorizationEntered = expectation(description: "HealthKit authorization prompt remains suspended")
            let authorizationCancelled = SyncPauseState()
            source.beforeAuthorization = {
                await withTaskCancellationHandler {
                    authorizationEntered.fulfill()
                    await authorization.wait()
                } onCancel: { authorizationCancelled.setPaused(true) }
            }
            let closeTasks = HostBackgroundTasks()
            let host = try await backgroundHost(f, source: source, tasks: closeTasks)
            let stores = host.model.protectedStores
            host.setRelayForegroundActive(true)
            let request = Task { await host.model.setOptionalEnhancedEnabled(true) }
            addTeardownBlock { await authorization.open(); _ = await request.value }
            await fulfillment(of: [authorizationEntered], timeout: 3)
            XCTAssertTrue(host.model.authorizationOperationActive)
            XCTAssertTrue(host.model.isBusy)
            XCTAssertFalse(host.model.isProtectedStoreBusy)
            for store in stores { let open = await store.isOpen; XCTAssertTrue(open) }

            let idleClosed = expectation(description: "background scene closes SQLite despite authorization")
            closeTasks.onEnd = { idleClosed.fulfill() }
            host.handleScenePhaseChanged(.background)
            await fulfillment(of: [idleClosed], timeout: 3)
            closeTasks.onEnd = nil
            for store in stores { let open = await store.isOpen; XCTAssertFalse(open) }
            XCTAssertTrue(host.model.authorizationOperationActive)

            let timeline = HostSyncTimeline()
            let domain = "RelayAppTests.authorization.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
            let health = HostObserverHealthStore()
            let tasks = HostBackgroundTasks()
            let began = expectation(description: "coordinator acquires background time")
            let entered = XCTestExpectation(description: "coordinator runner is active")
            let cancelled = XCTestExpectation(description: "soft deadline or expiration cancels the active runner")
            let runnerGate = RelayReadGate()
            let completed = expectation(description: "observer completion cannot wait for authorization")
            let ended = expectation(description: "background time ends while authorization is still pending")
            let debouncing = mode.hasPrefix("debounce")
            let runningCancellation = mode.hasPrefix("running")
            let systemExpiration = mode.hasSuffix("SystemExpiration")
            tasks.onBegin = { _ in began.fulfill() }
            tasks.onEnd = { timeline.append("endBackgroundTaskCalled"); ended.fulfill() }
            if debouncing { timeline.append("storesClosed") }
            let coordinator = BackgroundDeliveryCoordinator(healthStore: health,
                selectionStore: HealthSelectionStore(userDefaults: defaults), backgroundTasks: tasks,
                debounceDuration: debouncing ? .seconds(1) : .milliseconds(1),
                softDeadlineDuration: mode == "normal" || systemExpiration ? .seconds(2) : .milliseconds(20),
                runner: { trigger in
                    timeline.append("runnerEntered")
                    entered.fulfill()
                    if runningCancellation {
                        // Hold the running runner until the actual coordinator cancels it,
                        // then exercise the real Host with its cancelled task context.
                        await withTaskCancellationHandler { await runnerGate.wait() }
                        onCancel: { cancelled.fulfill() }
                    }
                    let outcome = await host.runBackgroundSync(trigger: trigger)
                    XCTAssertEqual(outcome.status, runningCancellation ? .interrupted : .skippedBusy)
                    for store in stores { let open = await store.isOpen; XCTAssertFalse(open) }
                    timeline.append("storesClosed")
                    return outcome
                })
            addTeardownBlock {
                await runnerGate.open()
                await coordinator.disableAll()
                UserDefaults(suiteName: domain)?.removePersistentDomain(forName: domain)
            }
            if !debouncing {
                // Give the running Host real open connections to close independently
                // of the earlier scene cleanup, while the same authorization is suspended.
                for store in stores {
                    try await store.clearAnchors()
                    let open = await store.isOpen
                    XCTAssertTrue(open)
                }
            }
            coordinator.syncRegistrations(for: [.sleep], eligible: true)
            health.send { timeline.append("observerCompletionCalled"); completed.fulfill() }
            await fulfillment(of: [began], timeout: 3)
            if runningCancellation { await fulfillment(of: [entered], timeout: 3) }
            if systemExpiration { tasks.expire() }
            if runningCancellation {
                await fulfillment(of: [cancelled], timeout: 3)
                await runnerGate.open()
            }
            await fulfillment(of: [completed, ended], timeout: 3)
            XCTAssertTrue(host.model.authorizationOperationActive, "authorization was never released: \(mode)")
            XCTAssertFalse(host.model.isProtectedStoreBusy)
            XCTAssertFalse(authorizationCancelled.isPaused())
            XCTAssertEqual(source.queries, 0, "general isBusy still excludes a new synchronization")
            for store in stores { let open = await store.isOpen; XCTAssertFalse(open) }
            let events = timeline.values
            XCTAssertEqual(events.contains("runnerEntered"), !debouncing)
            XCTAssertLessThan(try XCTUnwrap(events.firstIndex(of: "storesClosed")),
                              try XCTUnwrap(events.firstIndex(of: "observerCompletionCalled")))
            XCTAssertLessThan(try XCTUnwrap(events.firstIndex(of: "observerCompletionCalled")),
                              try XCTUnwrap(events.firstIndex(of: "endBackgroundTaskCalled")))
            XCTAssertEqual(tasks.ended.count, 1)
            await authorization.open()
            let enabled = await request.value
            XCTAssertTrue(enabled)
            XCTAssertFalse(host.model.authorizationOperationActive)
        }
    }

    func testSceneBackgroundClosesImmediatelyAfterCancelledResultOperationFinishes() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        try await seedRelayQueue(f, to: 1, now: Date() - 61)
        _ = try await f.controller.outbox.synchronize(now: Date() - 61)
        try await f.relay.commit(pairing: XCTUnwrap(f.controller.draft), receiptKey: f.receipt)
        _ = try await f.controller.outbox.synchronize(now: Date())
        let tasks = HostBackgroundTasks()
        let host = try await backgroundHost(f, source: PayloadHealthStoreFake(records: [:]), tasks: tasks)
        let initialPass = expectation(description: "initial foreground sync has consumed its pending activation")
        let initial = host.model.$syncOperationActive.dropFirst().sink { if !$0 { initialPass.fulfill() } }
        host.handleScenePhaseChanged(.active)
        await fulfillment(of: [initialPass], timeout: 3)
        initial.cancel()
        let gate = RelayReadGate()
        let entered = expectation(description: "result GET ignores cancellation until released")
        await f.relay.observeRequests { entered.fulfill(); await gate.wait() }
        XCTAssertTrue(host.model.canViewResults)
        XCTAssertFalse(host.model.isBusy)
        host.model.refreshProcessingResults()
        XCTAssertTrue(host.model.resultOperationActive)
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertTrue(host.model.resultOperationActive)
        let closed = expectation(description: "result operation's published completion wakes idle close")
        tasks.onEnd = { closed.fulfill() }
        host.handleScenePhaseChanged(.background)
        XCTAssertTrue(host.model.resultOperationActive)
        XCTAssertTrue(host.model.isBusy)
        XCTAssertFalse(host.model.resultRefreshing)
        XCTAssertTrue(tasks.ended.isEmpty)
        await gate.open()
        await fulfillment(of: [closed], timeout: 3)
        XCTAssertFalse(host.model.resultOperationActive)
        XCTAssertEqual(tasks.ended.count, 1)
        for store in host.model.protectedStores { let open = await store.isOpen; XCTAssertFalse(open) }
    }

    func testBackgroundHostCancelledPreparationDetachesForForegroundThenClosesOnBackgroundReturn() async throws {
        for returnToBackground in [true, false] {
            let prepared = try await Self.prepareTestStores(root: temporaryRoot())
            let stores = [prepared.syntheticState, prepared.personalState, prepared.directState]
            for store in stores {
                try await store.clearAnchors()
                let open = await store.isOpen
                XCTAssertTrue(open)
            }
            let entered = expectation(description: "shared preparation has opened stores")
            let cancelled = XCTestExpectation(description: "returning to background cancels unused preparation")
            let cancellation = SyncPauseState()
            let gate = RelayReadGate()
            let tasks = HostBackgroundTasks()
            let foreground = expectation(description: "foreground can continue the shared preparation")
            foreground.isInverted = returnToBackground
            let model = foregroundModel(ForegroundInvocationProbe(foreground))
            let host = ProtectedAppHost(prepare: { _ in
                await withTaskCancellationHandler { entered.fulfill(); await gate.wait() }
                onCancel: { cancellation.setPaused(true); cancelled.fulfill() }
                return prepared
            }, assemble: { _ in model }, dataAvailable: { true }, backgroundTasks: tasks)
            let detached = expectation(description: "expired background caller returns before preparation finishes")
            let background = Task {
                let outcome = await host.runBackgroundSync(trigger: .healthKitObserver)
                detached.fulfill()
                return outcome
            }
            await fulfillment(of: [entered], timeout: 3)
            host.handleScenePhaseChanged(.active)
            background.cancel()
            await fulfillment(of: [detached], timeout: 3)
            XCTAssertFalse(cancellation.isPaused(), "foreground still needs the preparation task")
            if returnToBackground {
                let closed = expectation(description: "unused preparation and stores close under a new lease")
                tasks.onEnd = { closed.fulfill() }
                host.handleScenePhaseChanged(.background)
                XCTAssertEqual(tasks.names, ["HealthBridge.CloseStores"])
                await fulfillment(of: [cancelled], timeout: 3)
                await gate.open()
                await fulfillment(of: [closed], timeout: 3)
                for store in stores { let open = await store.isOpen; XCTAssertFalse(open) }
                await fulfillment(of: [foreground], timeout: 0.03)
            } else {
                await gate.open()
                await fulfillment(of: [foreground], timeout: 3)
                XCTAssertFalse(cancellation.isPaused())
                for store in stores { let open = await store.isOpen; XCTAssertTrue(open) }
                host.setRelayForegroundActive(false)
                await prepared.close()
                host.model.stopNetworkMonitoring()
            }
            let outcome = await background.value
            XCTAssertEqual(outcome, .init(status: .interrupted, hasResidualWork: true))
        }
    }

    func testBackgroundHostStableForegroundObserverDoesNotScheduleAnotherFullForegroundPass() async throws {
        for busy in [false, true] {
            let f = try PersonalRelayFixture()
            try await f.activate()
            let source = HistoricalPagesFake(fullPages: 30)
            let host = try await backgroundHost(f, source: source)
            let first = expectation(description: "initial foreground pass finishes")
            let initial = host.model.$syncOperationActive.dropFirst().sink { if !$0 { first.fulfill() } }
            host.handleScenePhaseChanged(.active)
            await fulfillment(of: [first], timeout: 6)
            initial.cancel()
            XCTAssertEqual(source.queries, 10)
            let extra = expectation(description: "stable foreground observer must not schedule another full sync")
            extra.isInverted = true
            var passes = 0
            let monitor = host.model.$syncOperationActive.dropFirst().sink {
                if $0 { passes += 1; if passes > 1 { extra.fulfill() } }
            }
            if busy {
                let entered = expectation(description: "foreign foreground work is busy")
                let gate = RelayReadGate()
                source.beforeQuery = { if source.queries == 11 { entered.fulfill(); await gate.wait() } }
                let work = Task { await host.model.sync(trigger: .networkRestored) }
                await fulfillment(of: [entered], timeout: 3)
                let outcome = await host.runBackgroundSync(trigger: .healthKitObserver)
                XCTAssertEqual(outcome.status, .skippedBusy)
                await gate.open()
                _ = await work.value
            } else {
                let outcome = await host.runBackgroundSync(trigger: .healthKitObserver)
                XCTAssertEqual(outcome.status, .completed(hasNewData: true))
            }
            await fulfillment(of: [extra], timeout: 0.03)
            XCTAssertEqual(passes, 1)
            XCTAssertEqual(source.queries, busy ? 20 : 11)
            for store in host.model.protectedStores { let open = await store.isOpen; XCTAssertTrue(open) }
            host.setRelayForegroundActive(false)
            withExtendedLifetime(monitor) {}
        }
    }

    private func foregroundModel(_ probe: ForegroundInvocationProbe) -> AppModel {
        let state = SyncViewState(isPaired: true, authorizationStates: [.activity: .requested])
        let configuration = PairingConfiguration(serverURL: URL(string: "http://127.0.0.1:8000")!, deviceID: "synthetic-device")
        let coordinator = SyncCoordinator(initialState: state, loadPairing: { configuration }, loadSecret: { _ in Data([1]) },
            collect: { _, _ in await probe.record() }, synchronizeRemote: { _, _, _ in
                ServerSyncStatus(deviceID: configuration.deviceID, lastBatchAt: nil, lastSuccessAt: nil,
                    serverProcessingBacklogCount: 0, serverStatus: "ready")
            }, localPendingCount: { 0 })
        return trackedModel(AppModel(coordinator: coordinator, initialState: state, selectedGroups: [.activity],
            pairingConfiguration: configuration, authorizationRequest: { _ in [:] }, selectionSave: { _ in },
            pairingValidate: { _, _ in }, pairingCommit: { _, _ in }, retryFailedItems: {}))
    }

    func testForegroundUnlockWithoutAnotherSceneEventPreparesAndSyncsExactlyOnce() async throws {
        let root = temporaryRoot()
        let probe = ForegroundInvocationProbe(expectation(description: "foreground sync after unlock"))
        let model = foregroundModel(probe)
        var available = false
        let host = ProtectedAppHost(prepare: { signal in try await Self.prepareTestStores(root: root, stopSignal: signal) },
            assemble: { _ in model }, dataAvailable: { available })
        host.setRelayForegroundActive(true)
        host.scheduleForegroundSyncIfNeeded()
        available = true
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        await fulfillment(of: [probe.entered], timeout: 3)
        host.scheduleForegroundSyncIfNeeded()
        await Task.yield()
        let count = await probe.count
        XCTAssertEqual(count, 1)
        XCTAssertTrue(host.model.isAvailable)
        host.setRelayForegroundActive(false)
    }

    func testForegroundReactivationWhilePreparingConsumesOnlyNewestActivation() async throws {
        let root = temporaryRoot()
        let gate = RelayReadGate()
        let preparing = expectation(description: "background preparation waits")
        let probe = ForegroundInvocationProbe(expectation(description: "one current foreground sync"))
        let model = foregroundModel(probe)
        let host = ProtectedAppHost(prepare: { signal in
            preparing.fulfill(); await gate.wait()
            return try await Self.prepareTestStores(root: root, stopSignal: signal)
        }, assemble: { _ in model }, dataAvailable: { true })
        host.setRelayForegroundActive(true); host.scheduleForegroundSyncIfNeeded()
        await fulfillment(of: [preparing], timeout: 3)
        host.setRelayForegroundActive(false)
        host.setRelayForegroundActive(true); host.scheduleForegroundSyncIfNeeded()
        await gate.open()
        await fulfillment(of: [probe.entered], timeout: 3)
        let count = await probe.count
        XCTAssertEqual(count, 1)
        host.setRelayForegroundActive(false)
    }

    func testLeavingForegroundWhilePreparingCancelsScheduledSync() async throws {
        let root = temporaryRoot()
        let gate = RelayReadGate()
        let preparing = expectation(description: "background preparation waits")
        let unexpected = expectation(description: "no foreground sync in background")
        unexpected.isInverted = true
        let probe = ForegroundInvocationProbe(unexpected)
        let model = foregroundModel(probe)
        let host = ProtectedAppHost(prepare: { signal in
            preparing.fulfill(); await gate.wait()
            return try await Self.prepareTestStores(root: root, stopSignal: signal)
        }, assemble: { _ in model }, dataAvailable: { true })
        host.setRelayForegroundActive(true); host.scheduleForegroundSyncIfNeeded()
        await fulfillment(of: [preparing], timeout: 3)
        host.setRelayForegroundActive(false)
        await gate.open()
        _ = await host.prepareProtectedStoresIfNeeded()
        await fulfillment(of: [unexpected], timeout: 0.1)
        let count = await probe.count
        XCTAssertEqual(count, 0)
    }

    func testBackToBackLockUnlockClosesAllPublishedConnections() async throws {
        let prepared = try await Self.prepareTestStores(root: temporaryRoot())
        let stores = [prepared.syntheticState, prepared.personalState, prepared.directState]
        for store in stores { try await store.clearAnchors() }
        let host = ProtectedAppHost(prepare: { _ in prepared }, dataAvailable: { true })
        _ = await host.prepareProtectedStoresIfNeeded()
        NotificationCenter.default.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        _ = await host.prepareProtectedStoresIfNeeded() // Drain the ordered event chain first.
        for store in stores {
            let open = await store.isOpen
            XCTAssertFalse(open)
        }
        host.model.stopNetworkMonitoring()
    }

    func testSuspendedUnlockRetryCannotBlockOrCancelProtectionConsumerAndSecondLockClosesAllStores() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        let source = PersonalHealthFake()
        source.queryError = NSError(domain: "synthetic-read-failure", code: 1)
        do { try await f.controller.collect(groups: [.sleep], healthStore: source, now: Date() - 61); XCTFail("seed a persisted collection issue") }
        catch { XCTAssertTrue(error is RelayTypeCollectionFailure) }
        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let selection = HealthSelectionStore(userDefaults: defaults)
        try selection.saveSelectedGroups([.sleep])
        selection.markAuthorizationRequested([.sleep])
        let prepared = try await Self.prepareTestStores(root: f.root, defaults: defaults, keys: f.keys)
        // Production assembly uses PhoneKeychain. Give its synthetic pairing the
        // same test credentials so retry reaches the HealthKit gate, then erase them.
        let pairing = try XCTUnwrap(f.controller.draft)
        let keychain = PhoneKeychain()
        let credentials: [(RelayKeyPurpose, String)] = [(.deviceSignature, pairing.deviceSigningKeyID), (.upload, pairing.uploadKeyID)]
        defer { for (purpose, id) in credentials { try? keychain.delete(warehouseID: pairing.warehouseID, purpose: purpose, keyID: id) } }
        for (purpose, id) in credentials {
            try keychain.saveNew(f.keys.load(warehouseID: pairing.warehouseID, purpose: purpose, keyID: id),
                warehouseID: pairing.warehouseID, purpose: purpose, keyID: id)
        }
        let stores = [prepared.syntheticState, prepared.personalState, prepared.directState]
        for store in stores { try await store.clearAnchors() }
        let model = trackedModel(try AppModel.assembleProduction(prepared: prepared, healthStore: source,
            selectionStore: selection, defaults: defaults))
        XCTAssertNotNil(model.syncState.relayLocalIssue)
        XCTAssertTrue(model.isAvailable)
        XCTAssertTrue(model.isRelayMode)
        XCTAssertTrue(model.syncState.isPaired)
        XCTAssertFalse(model.syncState.isPaused)
        XCTAssertTrue(model.hasRequestedAllSelectedGroups)
        XCTAssertTrue(UIApplication.shared.isProtectedDataAvailable)
        XCTAssertFalse(model.isBusy)
        let host = ProtectedAppHost(stateName: nil, build: { model }, dataAvailable: { true })
        host.setRelayForegroundActive(true)
        source.queryError = nil
        let entered = expectation(description: "unlock retry is suspended in HealthKit")
        let exited = expectation(description: "cancelled HealthKit child finished")
        let gate = RelayReadGate()
        source.beforeQuery = {
            entered.fulfill()
            await gate.wait()
            withUnsafeCurrentTask { $0?.cancel() }
            exited.fulfill()
        }
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        await fulfillment(of: [entered], timeout: 3)
        NotificationCenter.default.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            var open = false
            for store in stores { if await store.isOpen { open = true } }
            if !open { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        for store in stores { let open = await store.isOpen; XCTAssertFalse(open, "lock must close without waiting for business retry") }
        XCTAssertTrue(model.isBusy, "the HealthKit gate is still suspended")
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        host.setRelayForegroundActive(false)
        source.beforeQuery = nil
        await gate.open()
        await fulfillment(of: [exited], timeout: 3)
        let idleDeadline = ContinuousClock.now + .seconds(2)
        while model.isBusy && ContinuousClock.now < idleDeadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(model.isBusy)
        try await prepared.directState.prepare()
        let reopened = await prepared.directState.isOpen
        XCTAssertTrue(reopened)
        NotificationCenter.default.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        let drained = expectation(description: "protection consumer survives cancelled retry and drains the next lock/unlock")
        var ready = false
        let waiter = Task { ready = await host.prepareProtectedStoresIfNeeded(); drained.fulfill() }
        await fulfillment(of: [drained], timeout: 3)
        XCTAssertTrue(ready)
        waiter.cancel()
        for store in stores { let open = await store.isOpen; XCTAssertFalse(open) }
    }

    func testBackToBackLockUnlockDiscardsAndClosesInFlightPreparedBatch() async throws {
        let prepared = try await Self.prepareTestStores(root: temporaryRoot())
        let stores = [prepared.syntheticState, prepared.personalState, prepared.directState]
        for store in stores { try await store.clearAnchors() }
        let gate = RelayReadGate()
        let entered = expectation(description: "old prepared batch is in flight")
        let host = ProtectedAppHost(prepare: { _ in entered.fulfill(); await gate.wait(); return prepared }, dataAvailable: { true })
        let task = Task { await host.prepareProtectedStoresIfNeeded() }
        await fulfillment(of: [entered], timeout: 3)
        NotificationCenter.default.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        await gate.open()
        let installed = await task.value
        XCTAssertFalse(installed)
        XCTAssertTrue(host.model.isPreparingStorage)
        for store in stores {
            let open = await store.isOpen
            XCTAssertFalse(open)
        }
    }

    func testPairedProductionPreparationRestoresFilesAndSecretBeforeMainActorAssembly() async throws {
        let f = try PersonalRelayFixture()
        try await f.activate()
        let cutoff = Date(timeIntervalSince1970: 1_795_000_000)
        let personalRoot = f.root.appendingPathComponent("personal-relay")
        let metadataURL = personalRoot.appendingPathComponent("personal-sync-metadata.json")
        let metadata: [String: Any] = ["initialSyncCutoff": cutoff.timeIntervalSinceReferenceDate,
            "backfillRemaining": true, "explicitBackfillPending": true, "anchorResetPending": false, "queriedGroups": ["sleep"]]
        try JSONSerialization.data(withJSONObject: metadata).write(to: metadataURL)
        let ledger = f.root.appendingPathComponent("relay-mode-warehouses.json")
        try FileManager.default.removeItem(at: ledger) // Exercise the shared legacy ledger bind during preparation.
        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let pairing = PairingConfiguration(serverURL: URL(string: "http://127.0.0.1:8000")!, deviceID: UUID().uuidString)
        try PairingStore(userDefaults: defaults).save(pairing)
        let secrets = BackgroundPairingSecret()
        let prepared = try await Self.prepareTestStores(root: f.root, defaults: defaults, secretStore: secrets, keys: f.keys)
        XCTAssertEqual(secrets.loads, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ledger.path))
        // Remove every startup health file before assembly: a disk fallback would now fail or lose state.
        let startupFiles = [metadataURL, personalRoot.appendingPathComponent("relay-setup.json"), ledger]
        for file in startupFiles { try FileManager.default.moveItem(at: file, to: file.appendingPathExtension("held")) }
        let started = ContinuousClock.now
        let model = trackedModel(try AppModel.assembleProduction(prepared: prepared,
            selectionStore: HealthSelectionStore(userDefaults: defaults), defaults: defaults))
        print("PAIRED_PRODUCTION_ASSEMBLY elapsed=\(started.duration(to: .now))")
        XCTAssertEqual(model.pairingConfiguration, pairing)
        XCTAssertEqual(model.historicalSyncCutoff, cutoff)
        XCTAssertTrue(model.historicalBackfillPending)
        XCTAssertTrue(model.syncState.isPaired)
        XCTAssertEqual(secrets.loads, 1)
        for file in startupFiles { try FileManager.default.moveItem(at: file.appendingPathExtension("held"), to: file) }
    }

    func testLockEpochChangingDuringAssemblyDiscardsBatchBeforePublication() async throws {
        let prepared = try await Self.prepareTestStores(root: temporaryRoot())
        let stores = [prepared.syntheticState, prepared.personalState, prepared.directState]
        for store in stores { try await store.clearAnchors() }
        let readyModel = AppModel.uiTest(stateName: "status")
        let host = ProtectedAppHost(prepare: { _ in prepared }, assemble: { _ in
            NotificationCenter.default.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
            NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
            return readyModel
        }, dataAvailable: { true })
        let installed = await host.prepareProtectedStoresIfNeeded()
        XCTAssertFalse(installed)
        XCTAssertTrue(host.model.isPreparingStorage)
        for store in stores {
            let open = await store.isOpen
            XCTAssertFalse(open)
        }
    }

    override func tearDown() async throws {
        for entry in RelayFixtureLifecycle.models {
            guard let model = entry.value else { continue }
            model.setRelayForegroundActive(false)
            model.useProtectedDataStopSignal(SyncPauseState(paused: true))
            model.stopNetworkMonitoring()
            model.hideProcessingResults()
            model.historicalAccessRefreshTask?.cancel()
            await model.closeProtectedStores()
        }
        for controller in RelayFixtureLifecycle.controllers { await controller.healthState.close() }
        for store in RelayFixtureLifecycle.stores { await store.close() }
        for root in Set(RelayFixtureLifecycle.roots) { try? FileManager.default.removeItem(at: root) }
        RelayFixtureLifecycle.models = []; RelayFixtureLifecycle.controllers = []
        RelayFixtureLifecycle.stores = []; RelayFixtureLifecycle.roots = []
        try await super.tearDown()
    }

    private func trackedController(_ controller: RelayPhoneController) -> RelayPhoneController {
        RelayFixtureLifecycle.controllers.append(controller)
        return controller
    }

    private func trackedModel(_ model: AppModel) -> AppModel {
        RelayFixtureLifecycle.models.append(WeakFixtureModel(model))
        return model
    }

    nonisolated private static func prepareTestStores(root: URL, stopSignal: SyncPauseState = SyncPauseState(),
        defaults: UserDefaults = .standard, secretStore: any SecretStoring = KeychainSecretStore(),
        keys: any PhoneKeyAccess = PhoneKeychain()) async throws -> PreparedProductionStores {
        let prepared = try await AppModel.prepareProductionStores(root: root, stopSignal: stopSignal,
            defaults: defaults, secretStore: secretStore, keys: keys)
        await MainActor.run {
            RelayFixtureLifecycle.roots.append(root)
            RelayFixtureLifecycle.stores += [prepared.syntheticState, prepared.personalState, prepared.directState]
        }
        return prepared
    }
    func testAsyncHostLockedColdShortcutAndBackgroundUnlockNeverPrepareStorage() async throws {
        var available = false
        let host = ProtectedAppHost(prepare: { _ in
            XCTFail("Locked shortcut and background unlock must not prepare storage")
            throw HealthStateStoreError.protectedDataUnavailable
        }, dataAvailable: { available })
        let message = await host.syncFromShortcut()
        XCTAssertEqual(message, ProtectedAppHost.lockedSyncMessage)
        XCTAssertTrue(host.model.isPreparingStorage)
        available = true
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        await Task.yield()
        XCTAssertTrue(host.model.isPreparingStorage)
    }

    func testAsyncHostShowsPreparingImmediatelyAndDeduplicatesBackgroundPreparation() async throws {
        let root = temporaryRoot()

        let gate = RelayReadGate()
        let entered = expectation(description: "background prepare entered")
        let started = ContinuousClock.now
        let host = ProtectedAppHost(prepare: { signal in
            XCTAssertFalse(Thread.isMainThread)
            entered.fulfill()
            await gate.wait()
            return try await Self.prepareTestStores(root: root, stopSignal: signal)
        }, assemble: { prepared in
            let started = ContinuousClock.now
            let model = try AppModel.assembleProduction(prepared: prepared)
            print("PRODUCTION_ASSEMBLY elapsed=\(started.duration(to: .now))")
            return model
        }, dataAvailable: { true })
        let shellElapsed = started.duration(to: .now)
        print("PREPARING_SHELL elapsed=\(shellElapsed)")
        XCTAssertLessThan(shellElapsed, .milliseconds(50))
        XCTAssertTrue(host.model.isPreparingStorage)
        XCTAssertFalse(host.model.isAvailable)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        let first = Task { await host.prepareProtectedStoresIfNeeded() }
        await fulfillment(of: [entered], timeout: 2)
        let second = Task { await host.prepareProtectedStoresIfNeeded() }
        await Task.yield()
        XCTAssertTrue(host.model.isPreparingStorage)
        await gate.open()
        let results = await [first.value, second.value]
        XCTAssertEqual(results, [true, true])
        XCTAssertTrue(host.model.isAvailable)
        XCTAssertFalse(host.model.isPreparingStorage)
        XCTAssertTrue(host.model.isNetworkMonitoring)
        await host.model.closeProtectedStores()
        host.model.stopNetworkMonitoring()
    }

    func testAsyncHostLockDuringPreparationKeepsPreparingAndRetriesAfterUnlock() async throws {
        let root = temporaryRoot()

        let gate = RelayReadGate()
        let entered = expectation(description: "prepared stores await publication")
        let probe = AsyncHostPreparationProbe()
        var available = true
        let host = ProtectedAppHost(prepare: { signal in
            let stores = try await Self.prepareTestStores(root: root, stopSignal: signal)
            if await probe.firstCall() {
                entered.fulfill()
                await gate.wait()
            }
            return stores
        }, dataAvailable: { available })
        let preparing = Task { await host.prepareProtectedStoresIfNeeded() }
        await fulfillment(of: [entered], timeout: 2)
        available = false
        NotificationCenter.default.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        await Task.yield()
        await gate.open()
        let interrupted = await preparing.value
        XCTAssertFalse(interrupted)
        XCTAssertTrue(host.model.isPreparingStorage)
        XCTAssertFalse(host.model.isAvailable)
        available = true
        // Background unlock must not start migration or replay a completed shortcut.
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        await Task.yield()
        XCTAssertTrue(host.model.isPreparingStorage)
        host.setRelayForegroundActive(true)
        let ready = await host.prepareProtectedStoresIfNeeded()
        XCTAssertTrue(ready)
        XCTAssertTrue(host.model.isNetworkMonitoring)
        host.model.stopNetworkMonitoring()
        await host.model.closeProtectedStores()
    }

    func testAsyncHostUnlockedCorruptionBecomesUnavailable() async throws {
        let host = ProtectedAppHost(prepare: { _ in throw HealthStateStoreError.invalidDatabase }, dataAvailable: { true })
        let ready = await host.prepareProtectedStoresIfNeeded()
        XCTAssertFalse(ready)
        XCTAssertFalse(host.model.isPreparingStorage)
        XCTAssertFalse(host.model.isAvailable)
    }

    func testAsyncHostLockNotificationClosesAllThreeStoresAndBlocksReopening() async throws {
        let root = temporaryRoot()

        let prepared = try await Self.prepareTestStores(root: root)
        let all = [prepared.syntheticState, prepared.personalState, prepared.directState]
        for store in all { try await store.commit(typeIdentifier: "test", anchor: HKQueryAnchor(fromValue: 3), snapshots: []) }
        var available = true
        let host = ProtectedAppHost(prepare: { _ in prepared }, dataAvailable: { available })
        let ready = await host.prepareProtectedStoresIfNeeded()
        XCTAssertTrue(ready)
        available = false
        NotificationCenter.default.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        for _ in 0..<100 {
            var anyOpen = false
            for store in all { if await store.isOpen { anyOpen = true } }
            if !anyOpen { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        for store in all {
            let open = await store.isOpen
            XCTAssertFalse(open)
            do { try await store.prepare(); XCTFail("Locked store must not reopen") }
            catch { XCTAssertEqual(error as? HealthStateStoreError, .protectedDataUnavailable) }
        }
        let message = await host.syncFromShortcut()
        XCTAssertEqual(message, ProtectedAppHost.lockedSyncMessage)
        available = true
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        await Task.yield()
        for store in all {
            let anchor = try await store.anchor(for: "test")
            XCTAssertEqual(anchor, HKQueryAnchor(fromValue: 3))
        }
        host.model.stopNetworkMonitoring()
        await prepared.close()
    }

    func testLeavingMountedSettingsDoesNotCancelModelsHistoricalAccessRefresh() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let source = PayloadHealthStoreFake(records: [:])
        let type = HKObjectType.categoryType(forIdentifier: .sleepAnalysis)!
        source.authorizedDates = [type: Date() - 2 * 86_400]
        let query = SuspendedHistoricalAccessQuery(entered: expectation(description: "mounted Settings starts metadata"))
        source.beforeDateQuery = { await query.wait() }
        let model = relayIssueModel(f, source: source)
        let disappeared = expectation(description: "Settings leaves the window")
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let settings = UIHostingController(rootView: SettingsView(model: model).onDisappear { disappeared.fulfill() })
        window.rootViewController = settings
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        await fulfillment(of: [query.entered], timeout: 3)
        let shared = try XCTUnwrap(model.historicalAccessRefreshTask)
        window.rootViewController = UIHostingController(rootView: Color.clear)
        await fulfillment(of: [disappeared], timeout: 3)
        await Task.yield()
        XCTAssertNil(settings.viewIfLoaded?.window)
        await query.open()
        await shared.value
        XCTAssertFalse(shared.isCancelled, "leaving Settings must not cancel a model-owned refresh")
        XCTAssertNotNil(model.limitedHistoricalAccess)
        XCTAssertNotNil(model.historicalAccessRecoveryText)
    }

    func testCancellingHistoricalAccessRefreshCallerDoesNotCancelSharedModelTask() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let source = PayloadHealthStoreFake(records: [:])
        let type = HKObjectType.categoryType(forIdentifier: .sleepAnalysis)!
        source.authorizedDates = [type: Date() - 2 * 86_400]
        let query = SuspendedHistoricalAccessQuery(entered: expectation(description: "caller awaits metadata"))
        source.beforeDateQuery = { await query.wait() }
        let model = relayIssueModel(f, source: source)
        let caller = Task { await model.refreshHistoricalAccessRestriction() }
        await fulfillment(of: [query.entered], timeout: 3)
        let shared = try XCTUnwrap(model.historicalAccessRefreshTask)
        caller.cancel()
        XCTAssertTrue(caller.isCancelled)
        XCTAssertFalse(shared.isCancelled, "a waiter must not cancel the model's shared task")
        await query.open()
        await shared.value
        await caller.value
        XCTAssertFalse(shared.isCancelled)
        XCTAssertNotNil(model.limitedHistoricalAccess)
        XCTAssertNotNil(model.historicalAccessRecoveryText)
    }

    func testHistoricalMetadataSuspensionNeverBlocksSyncReceiptsRescanBackfillShortcutOrRemoval() async throws {
        for action in ["foreground", "receipts", "manual", "rescan", "backfill", "shortcut", "removal"] {
            let f = try PersonalRelayFixture()

            _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
            try await f.controller.activateFamily()
            try await seedRelayQueue(f, to: 1)
            if action == "receipts" {
                _ = try await f.controller.outbox.synchronize()
                try await f.relay.commit(pairing: XCTUnwrap(f.controller.draft), receiptKey: f.receipt)
            }
            let source = PayloadHealthStoreFake(records: [:])
            let query = SuspendedHistoricalAccessQuery(entered: expectation(description: "metadata suspended: \(action)"))
            source.beforeDateQuery = { await query.wait() }
            let model = relayIssueModel(f, source: source)
            model.scheduleHistoricalAccessRestrictionRefresh()
            let oldTask = model.historicalAccessRefreshTask
            await fulfillment(of: [query.entered], timeout: 2)
            XCTAssertFalse(model.isBusy, action)
            let completed = expectation(description: "operation finishes before metadata returns: \(action)")
            var didComplete = false
            let operation = Task {
                switch action {
                case "foreground": await model.syncOnForeground()
                case "receipts": await model.pollRelayReceipts(now: Date() + 61)
                case "manual": await model.syncNow()
                case "rescan": await model.rescanHistoricalWindow()
                case "backfill": await model.startHistoricalBackfill(.days120)
                case "shortcut": _ = await model.syncFromShortcut()
                default: await model.removeLocalData(.deleteLocal)
                }
                didComplete = true
                completed.fulfill()
            }
            await fulfillment(of: [completed], timeout: 3)
            XCTAssertTrue(didComplete, action)
            if didComplete {
                XCTAssertFalse(model.isBusy, action)
                if action == "removal" {
                    XCTAssertFalse(model.isRelayMode)
                    XCTAssertTrue(model.removalMessage?.contains("本机操作已完成") == true)
                } else {
                    let uploaded = await f.relay.uploadedEnvelopes.count
                    XCTAssertEqual(uploaded, 1, action)
                    XCTAssertNil(model.syncState.errorCategory, action)
                    let queued = try await f.controller.outbox.snapshot()
                    if action == "receipts" {
                        XCTAssertEqual(queued.unconfirmedCount, 0)
                        XCTAssertEqual(queued.committedCount, 1)
                        XCTAssertTrue(source.limits.isEmpty, "receipt-only polling must not read samples")
                    }
                }
            }
            if action == "receipts" || action == "manual" || action == "shortcut" {
                let queries = await query.queries
                XCTAssertEqual(queries, 1, "sync and receipt paths must not start permission queries")
            }
            await query.open()
            await oldTask?.value
            await operation.value
            await model.historicalAccessRefreshTask?.value
        }
    }

    func testHistoricalMetadataLockClearsSummaryCancelsTaskAndDiscardsOldReplyAfterUnlock() async throws {
        for useSignal in [false, true] {
            let f = try PersonalRelayFixture()

            try await f.activate()
            try await seedRelayQueue(f, to: 1)
            let source = PayloadHealthStoreFake(records: [:])
            let type = HKObjectType.categoryType(forIdentifier: .sleepAnalysis)!
            let cutoff = try XCTUnwrap(f.controller.initialSyncCutoff)
            source.authorizedDates = [type: cutoff + 86_400]
            let model = relayIssueModel(f, source: source)
            await model.refreshHistoricalAccessRestriction()
            XCTAssertNotNil(model.limitedHistoricalAccess)

            let query = SuspendedHistoricalAccessQuery(entered: expectation(description: "metadata spans lock/unlock"))
            source.beforeDateQuery = { await query.wait() }
            source.authorizedDates = [type: cutoff + 2 * 86_400]
            model.scheduleHistoricalAccessRestrictionRefresh()
            let oldTask = try XCTUnwrap(model.historicalAccessRefreshTask)
            await fulfillment(of: [query.entered], timeout: 2)

            let batchIDs = try await f.controller.outbox.unconfirmedBatchIDs()
            let batchID = try XCTUnwrap(batchIDs.first)
            let file = f.root.appendingPathComponent("personal-relay/relay-outbox/\(batchID).plist")
            let original = try Data(contentsOf: file)
            try Data().write(to: file) // Any unintended protected outbox read would report .unknown.
            let signal = SyncPauseState(paused: true)
            if useSignal { model.useProtectedDataStopSignal(signal) }
            else { model.setRelayProtectedDataAvailable(false) }
            XCTAssertNil(model.limitedHistoricalAccess)
            XCTAssertNil(model.historicalAccessRefreshTask)
            XCTAssertTrue(oldTask.isCancelled)
            let requestsBefore = await f.relay.requestCount
            await model.syncOnForeground()
            await model.pollRelayReceipts()
            await model.syncNow()
            await model.rescanHistoricalWindow()
            XCTAssertNil(model.syncState.errorCategory)
            XCTAssertNil(model.syncState.relayLocalIssue)
            XCTAssertTrue(source.limits.isEmpty)
            let requestsAfter = await f.relay.requestCount
            XCTAssertEqual(requestsAfter, requestsBefore)
            try original.write(to: file)

            if useSignal { signal.setPaused(false) }
            else { model.setRelayProtectedDataAvailable(true) }
            await query.open()
            await oldTask.value
            XCTAssertNil(model.limitedHistoricalAccess, "unlock alone must not validate a pre-lock response")
            XCTAssertEqual(source.dateQueryTypes.count, 2, "unlock must not trigger sample or permission reads on its own")
            await model.refreshHistoricalAccessRestriction()
            XCTAssertEqual(model.limitedHistoricalAccess?.latestDate, cutoff + 2 * 86_400)
        }
    }

    func testHistoricalMetadataTaskIsCancelledOnReplacementAndModelDeinitWithoutRetainingModel() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let source = PayloadHealthStoreFake(records: [:])
        let query = SuspendedHistoricalAccessQuery(entered: expectation(description: "metadata outlives model"))
        source.beforeDateQuery = { await query.wait() }
        var model: AppModel? = relayIssueModel(f, source: source)
        let modelWasReleased = { [weak model] in model == nil }
        model?.scheduleHistoricalAccessRestrictionRefresh()
        let first = try XCTUnwrap(model?.historicalAccessRefreshTask)
        await fulfillment(of: [query.entered], timeout: 2)
        model?.scheduleHistoricalAccessRestrictionRefresh()
        let second = try XCTUnwrap(model?.historicalAccessRefreshTask)
        XCTAssertTrue(first.isCancelled)
        XCTAssertFalse(second.isCancelled)
        model = nil
        XCTAssertTrue(modelWasReleased())
        XCTAssertTrue(second.isCancelled)
        await query.open()
        await first.value
        await second.value
    }

    func testHistoricalAccessAdapterCancellationBeforeAndAfterProviderReturnsIsFailOpen() async throws {
        let type = HKObjectType.quantityType(forIdentifier: .stepCount)!
        let start = RelayReadGate()
        let neverCalled = HealthStoreAdapter(healthDataAvailability: { true },
            earliestAuthorizedSampleDatesProvider: { _ in XCTFail("cancelled query must not start"); return [type: Date()] })
        let cancelledBefore = Task {
            await start.wait()
            return await neverCalled.earliestAuthorizedSampleDates(for: [type])
        }
        cancelledBefore.cancel()
        await start.open()
        let beforeDates = await cancelledBefore.value
        XCTAssertTrue(beforeDates.isEmpty)

        let query = SuspendedHistoricalAccessQuery(entered: expectation(description: "provider ignores cancellation"))
        let adapter = HealthStoreAdapter(healthDataAvailability: { true }, earliestAuthorizedSampleDatesProvider: { _ in
            await query.wait()
            return [type: Date()]
        })
        let cancelledDuring = Task { await adapter.earliestAuthorizedSampleDates(for: [type]) }
        await fulfillment(of: [query.entered], timeout: 2)
        cancelledDuring.cancel()
        await query.open()
        let afterDates = await cancelledDuring.value
        XCTAssertTrue(afterDates.isEmpty)
    }

    func testOlderAuthorizationFollowupCannotReleaseNewAuthorizationLock() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let source = PayloadHealthStoreFake(records: [:])
        let query = SuspendedHistoricalAccessQuery(entered: expectation(description: "old authorization metadata suspended"))
        source.beforeDateQuery = { await query.wait() }
        let authEntered = expectation(description: "second authorization owns lock")
        let authGate = RelayReadGate()
        let sequence = RelayAuthorizationSequence(secondEntered: authEntered, gate: authGate)
        let model = relayIssueModel(f, source: source, authorizationRequest: { await sequence.request($0) })
        let firstReturned = expectation(description: "authorization does not wait for metadata")
        let first = Task { await model.requestAuthorization(); firstReturned.fulfill() }
        await fulfillment(of: [query.entered], timeout: 2)
        let oldMetadata = model.historicalAccessRefreshTask
        await fulfillment(of: [firstReturned], timeout: 3)
        let second = Task { await model.requestAuthorization() }
        await fulfillment(of: [authEntered], timeout: 2)
        XCTAssertTrue(model.authorizationOperationActive)
        await query.open()
        await oldMetadata?.value
        await first.value
        XCTAssertTrue(model.authorizationOperationActive, "older operation/followup must not release a newer owner")
        await model.syncNow()
        await model.removeLocalData(.deleteLocal)
        XCTAssertTrue(model.isRelayMode, "in-flight authorization must retain the busy guard")
        XCTAssertTrue(model.authorizationOperationActive)
        await authGate.open()
        await second.value
        await model.historicalAccessRefreshTask?.value
        XCTAssertFalse(model.authorizationOperationActive)
    }

    func testEnhancedDisableFollowupCannotReleaseConcurrentEnableAuthorizationLock() async throws {
        let f = try PersonalRelayFixture()

        _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
        try await f.controller.activateFamily()
        let source = PayloadHealthStoreFake(records: [:])
        let query = SuspendedHistoricalAccessQuery(entered: expectation(description: "disable metadata suspended"))
        source.beforeDateQuery = { await query.wait() }
        let authEntered = expectation(description: "enable owns authorization lock")
        let authGate = RelayReadGate()
        let model = relayIssueModel(f, source: source, groups: [.sleep, .optionalEnhanced], authorizationRequest: { groups in
            authEntered.fulfill()
            await authGate.wait()
            return Dictionary(uniqueKeysWithValues: groups.map { ($0, .requested) })
        })
        let disabledReturned = expectation(description: "disable does not wait for metadata")
        let disable = Task {
            let result = await model.setOptionalEnhancedEnabled(false)
            XCTAssertTrue(result)
            disabledReturned.fulfill()
        }
        await fulfillment(of: [query.entered, disabledReturned], timeout: 3)
        let oldMetadata = model.historicalAccessRefreshTask
        let enable = Task { await model.setOptionalEnhancedEnabled(true) }
        await fulfillment(of: [authEntered], timeout: 2)
        XCTAssertTrue(model.authorizationOperationActive)
        let rejectedDisable = await model.setOptionalEnhancedEnabled(false)
        XCTAssertFalse(rejectedDisable)
        await query.open()
        await oldMetadata?.value
        await disable.value
        XCTAssertTrue(model.authorizationOperationActive)
        await authGate.open()
        let enabled = await enable.value
        XCTAssertTrue(enabled)
        await model.historicalAccessRefreshTask?.value
        XCTAssertFalse(model.authorizationOperationActive)
    }

    func testCoveredHistoricalMessageClearsInBothPermissionDirectionsButUnchangedAndErrorMessagesStay() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let cutoff = try await f.controller.startHistoricalBackfill(days: 120).cutoff
        let source = PayloadHealthStoreFake(records: [:])
        _ = try await f.controller.collect(groups: [.sleep], healthStore: source, now: Date())
        let model = relayIssueModel(f, source: source)
        let type = HKObjectType.categoryType(forIdentifier: .sleepAnalysis)!
        await model.refreshHistoricalAccessRestriction()
        await model.startHistoricalBackfill(.days120)
        await model.historicalAccessRefreshTask?.value
        let covered = try XCTUnwrap(model.historicalBackfillMessage)
        XCTAssertTrue(covered.contains("已覆盖"))
        await model.refreshHistoricalAccessRestriction()
        XCTAssertEqual(model.historicalBackfillMessage, covered)

        source.authorizedDates = [type: cutoff + 90 * 86_400]
        await model.refreshHistoricalAccessRestriction()
        XCTAssertNil(model.historicalBackfillMessage)
        await model.startHistoricalBackfill(.days120)
        await model.historicalAccessRefreshTask?.value
        let restricted = try XCTUnwrap(model.historicalBackfillMessage)
        XCTAssertTrue(restricted.contains("所有已记录的数据"))
        await model.refreshHistoricalAccessRestriction()
        XCTAssertEqual(model.historicalBackfillMessage, restricted)
        source.authorizedDates = [type: cutoff + 91 * 86_400]
        await model.refreshHistoricalAccessRestriction()
        XCTAssertNil(model.historicalBackfillMessage)
        await model.startHistoricalBackfill(.days120)
        await model.historicalAccessRefreshTask?.value
        XCTAssertNotNil(model.historicalBackfillMessage)
        source.authorizedDates = [:]
        await model.refreshHistoricalAccessRestriction()
        XCTAssertNil(model.historicalBackfillMessage)

        f.keys.refuseSignatureLoad = true
        await model.startHistoricalBackfill(.days120)
        let failure = try XCTUnwrap(model.historicalBackfillMessage)
        XCTAssertTrue(failure.contains("解锁手机后重试"))
        source.authorizedDates = [type: cutoff + 90 * 86_400]
        await model.refreshHistoricalAccessRestriction()
        XCTAssertEqual(model.historicalBackfillMessage, failure)
        source.authorizedDates = [:]
        await model.refreshHistoricalAccessRestriction()
        XCTAssertEqual(model.historicalBackfillMessage, failure)
    }

    func testSavedHistoricalMessageSurvivesPermissionChangesWhileCoverageMessageClearsOnLock() async throws {
        let security = HistoricalStateSecurityFailure()
        let f = try PersonalRelayFixture(healthStateSecurity: security)

        try await f.activate()
        let source = PayloadHealthStoreFake(records: [:])
        let type = HKObjectType.categoryType(forIdentifier: .sleepAnalysis)!
        let model = relayIssueModel(f, source: source)
        source.authorizedDates = [type: Date() - 2 * 86_400]
        await model.refreshHistoricalAccessRestriction()
        await model.startHistoricalBackfill(.days30)
        await model.historicalAccessRefreshTask?.value
        // Finish the explicit window, then produce a coverage message that lock must revoke.
        await model.startHistoricalBackfill(.days30)
        await model.historicalAccessRefreshTask?.value
        XCTAssertNotNil(model.historicalBackfillMessage)
        model.setRelayProtectedDataAvailable(false)
        XCTAssertNil(model.historicalBackfillMessage)
        model.setRelayProtectedDataAvailable(true)
        security.shouldFail = true
        await model.rescanHistoricalWindow()
        let saved = try XCTUnwrap(model.historicalBackfillMessage)
        XCTAssertTrue(saved.contains("请求已保存"))
        source.authorizedDates = [:]
        await model.refreshHistoricalAccessRestriction()
        XCTAssertEqual(model.historicalBackfillMessage, saved)
        source.authorizedDates = [type: Date() - 86_400]
        await model.refreshHistoricalAccessRestriction()
        XCTAssertEqual(model.historicalBackfillMessage, saved)
        model.setRelayProtectedDataAvailable(false)
        XCTAssertEqual(model.historicalBackfillMessage, saved)
    }

    func testHistoricalAccessAdapterProviderAndFailOpenPathsDoNotAffectSync() async throws {
        let type = try XCTUnwrap(HKObjectType.quantityType(forIdentifier: .stepCount))
        let date = Date()
        let adapter = HealthStoreAdapter(healthDataAvailability: { true },
            earliestAuthorizedSampleDatesProvider: { types in
                XCTAssertEqual(types, [type])
                return [type: date]
            })
        let dates = await adapter.earliestAuthorizedSampleDates(for: [type])
        XCTAssertEqual(dates, [type: date])
        let unavailable = HealthStoreAdapter(healthDataAvailability: { false },
            earliestAuthorizedSampleDatesProvider: { _ in XCTFail("unavailable must not query"); return [:] })
        let unavailableDates = await unavailable.earliestAuthorizedSampleDates(for: [type])
        XCTAssertTrue(unavailableDates.isEmpty)
        let empty = HealthStoreAdapter(healthDataAvailability: { true },
            earliestAuthorizedSampleDatesProvider: { _ in XCTFail("empty types must not query"); return [:] })
        let emptyDates = await empty.earliestAuthorizedSampleDates(for: [])
        XCTAssertTrue(emptyDates.isEmpty)

        let failing = HealthStoreAdapter(anchoredQueryExecutor: PersonalCutoffExecutor(), healthDataAvailability: { true },
            earliestAuthorizedSampleDatesProvider: { _ in throw PhoneOutboxError.storageUnavailable })
        let failedDates = await failing.earliestAuthorizedSampleDates(for: [type])
        XCTAssertTrue(failedDates.isEmpty)
        let f = try PersonalRelayFixture()

        try await f.activate()
        let model = relayIssueModel(f, source: failing)
        await model.syncNow()
        XCTAssertNil(model.limitedHistoricalAccess)
        XCTAssertNil(model.syncState.relayLocalIssue)
        XCTAssertNil(model.syncState.errorCategory)
        XCTAssertEqual(model.familyCollectionResult, .queriedSelectedTypes(hasNewData: false))
    }

    func testHistoricalAccessAggregatesOnlySelectedCoreAndEnhancedTypesAndCoveredMessage() async throws {
        let now = Date()
        let f = try PersonalRelayFixture(now: now)

        _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: now + 600))
        try await f.controller.activateFamily()
        _ = try await f.controller.startHistoricalBackfill(days: 120)
        let source = PayloadHealthStoreFake(records: [:])
        let steps = try XCTUnwrap(HKObjectType.quantityType(forIdentifier: .stepCount))
        let oxygen = try XCTUnwrap(HKObjectType.quantityType(forIdentifier: .oxygenSaturation))
        let unrelated = HKObjectType.categoryType(forIdentifier: .sleepAnalysis)!
        let earliest = now - 37 * 86_400
        let latest = now - 31 * 86_400
        source.authorizedDates = [steps: earliest, oxygen: latest, unrelated: now]
        try await f.controller.collect(groups: [.activity, .optionalEnhanced], healthStore: source, now: now)
        let model = relayIssueModel(f, source: source, groups: [.activity, .optionalEnhanced])
        await model.refreshHistoricalAccessRestriction()
        let restriction = try XCTUnwrap(model.limitedHistoricalAccess)
        XCTAssertEqual(restriction.earliestDate, earliest)
        XCTAssertEqual(restriction.latestDate, latest)
        XCTAssertEqual(restriction.restrictedTypeCount, 2)
        XCTAssertEqual(restriction.totalSelectedTypeCount, source.dateQueryTypes.last?.count)
        XCTAssertEqual(restriction.formattedDates, "\(RelaySyncDateFormat.cutoff(earliest)) 至 \(RelaySyncDateFormat.cutoff(latest))")
        XCTAssertTrue(model.isCurrentHistoricalWindowRestricted)
        XCTAssertTrue(model.isWindowRestrictedBySystem(.days90, now: now))
        XCTAssertTrue(model.isWindowRestrictedBySystem(.days120, now: now))
        XCTAssertFalse(model.isWindowRestrictedBySystem(.days30, now: now))
        await model.startHistoricalBackfill(.days120)
        XCTAssertTrue(model.historicalBackfillMessage?.contains("所有已记录的数据") == true)
        XCTAssertTrue(model.historicalBackfillMessage?.contains("重新扫描当前窗口") == true)
        XCTAssertFalse(model.historicalBackfillMessage?.contains("无需重新读取") == true)
    }

    func testHistoricalAccessToleranceAndForegroundClearsRestrictionEvenWhilePaused() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let cutoff = try XCTUnwrap(f.controller.initialSyncCutoff)
        let type = HKObjectType.categoryType(forIdentifier: .sleepAnalysis)!
        let source = PayloadHealthStoreFake(records: [:])
        let model = relayIssueModel(f, source: source)
        for seconds in [60.0, 3600.0, 3601.0] {
            source.authorizedDates = [type: cutoff + seconds]
            await model.refreshHistoricalAccessRestriction()
            XCTAssertNotNil(model.limitedHistoricalAccess)
            XCTAssertEqual(model.isCurrentHistoricalWindowRestricted, seconds > 3600)
            XCTAssertEqual(model.isWindowRestrictedBySystem(.days30, now: cutoff + 30 * 86_400), seconds > 3600)
        }
        source.authorizedDates = [type: cutoff + 60]
        await model.refreshHistoricalAccessRestriction()
        XCTAssertEqual(model.limitedHistoricalAccess?.formattedDates, RelaySyncDateFormat.cutoff(cutoff + 60))
        model.setPaused(true)
        source.authorizedDates = [:]
        await model.syncOnForeground()
        await model.historicalAccessRefreshTask?.value
        XCTAssertNil(model.limitedHistoricalAccess)
        XCTAssertFalse(model.isCurrentHistoricalWindowRestricted)
        XCTAssertTrue(source.limits.isEmpty, "paused permission refresh reads no samples")
        XCTAssertNil(model.syncState.errorCategory)
        XCTAssertNil(model.syncState.relayLocalIssue)
    }

    func testHistoricalAccessRefreshGuardsAndNonfamilyScopeExcludeEnhanced() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        for restriction in ["unpaired", "authorization", "removal", "protected", "unavailable", "direct", "synthetic"] {
            let source = PayloadHealthStoreFake(records: [:])
            let model = relayIssueModel(f, source: source, paired: restriction != "unpaired",
                authorizationStates: restriction == "authorization" ? [:] : [.sleep: .requested],
                pendingRemoval: { restriction == "removal" }, protectedDataAvailable: { restriction != "protected" },
                isAvailable: restriction != "unavailable", isRelay: restriction != "direct",
                dataMode: restriction == "synthetic" ? .synthetic : .personal)
            await model.refreshHistoricalAccessRestriction()
            XCTAssertTrue(source.dateQueryTypes.isEmpty, restriction)
            XCTAssertNil(model.limitedHistoricalAccess, restriction)
        }
        let source = PayloadHealthStoreFake(records: [:])
        let model = relayIssueModel(f, source: source, groups: [.activity, .optionalEnhanced], paused: true)
        await model.refreshHistoricalAccessRestriction()
        XCTAssertEqual(model.effectivePersonalReadGroups, [.activity])
        XCTAssertEqual(source.dateQueryTypes, [Set<HKObjectType>(HealthDataCatalog.readTypes(for: .activity))])
        XCTAssertTrue(source.limits.isEmpty)
    }

    func testHistoricalAccessGenerationDiscardsOutOfOrderAndSelectionOrDeletionResponses() async throws {
        for change in ["newer-query", "selection", "delete", "direct", "synthetic"] {
            let source = PayloadHealthStoreFake(records: [:])
            let f = try PersonalRelayFixture()

            // Mode changes need no retained owner; metadata refresh itself only requires paired UI state.
            if change != "direct" && change != "synthetic" { try await f.activate() }
            let type = HKObjectType.quantityType(forIdentifier: .stepCount)!
            let oldDate = Date() - 30 * 86_400
            let newDate = oldDate + 86_400
            source.authorizedDates = [type: oldDate]
            let model = relayIssueModel(f, source: source, groups: [.activity])
            let entered = expectation(description: "permission metadata suspended")
            let gate = RelayReadGate()
            source.beforeDateQuery = {
                if source.dateQueryTypes.count == 1 { entered.fulfill(); await gate.wait() }
            }
            let oldRequest = Task { await model.refreshHistoricalAccessRestriction() }
            await fulfillment(of: [entered], timeout: 3)
            switch change {
            case "newer-query":
                source.authorizedDates = [type: newDate]
                await model.refreshHistoricalAccessRestriction()
            case "selection":
                XCTAssertTrue(model.updateSelection([.heart]))
                await model.refreshHistoricalAccessRestriction()
            case "delete": await model.removeLocalData(.deleteLocal)
            case "direct": XCTAssertTrue(model.startDirectSetup())
            default:
                let switched = await model.startRelaySetup(mode: .synthetic)
                XCTAssertTrue(switched)
            }
            await gate.open()
            await oldRequest.value
            if change == "newer-query" { XCTAssertEqual(model.limitedHistoricalAccess?.earliestDate, newDate) }
            else { XCTAssertNil(model.limitedHistoricalAccess, change) }
        }
    }

    func testRescanCommitsOldCheckpointsPreservesCutoffSnapshotsQueueAndPairing() async throws {
        let now = Date()
        let writes = RelayBatchWriteFailure()
        let f = try PersonalRelayFixture(now: now, writeFailure: writes)

        try await f.activate()
        let cutoff = try await f.controller.startHistoricalBackfill(days: 120, now: now).cutoff
        writes.fail(afterSuccessfulPublishes: 1)
        do { _ = try await f.controller.collect(groups: [.sleep], healthStore: PersonalHealthFake(), now: now); XCTFail("must retain checkpoint") }
        catch {}
        let ids = try await f.controller.outbox.checkpointedIDs()
        let id = try XCTUnwrap(ids.first)
        let bytes = try await f.controller.outbox.checkpoint(for: id)
        let checkpoint = try JSONDecoder().decode(HealthStateCheckpoint.self, from: XCTUnwrap(bytes))
        let snapshot = try XCTUnwrap(checkpoint.changes.first?.snapshots.first)
        try await f.controller.healthState.removeAll()
        let owner = f.controller.draft
        let queuedBefore = try await f.controller.outbox.snapshot()
        let batchIDsBefore = try await f.controller.outbox.unconfirmedBatchIDs()
        let result = try await f.controller.rescanCurrentHistoricalWindow(now: now + 10 * 86_400)
        let checkpointsAfter = try await f.controller.outbox.checkpointedIDs()
        let saved = try await f.controller.healthState.snapshot(for: snapshot.uuid)
        let anchor = try await f.controller.healthState.anchor(for: snapshot.typeIdentifier)
        let queuedAfter = try await f.controller.outbox.snapshot()
        XCTAssertEqual(result, .started(cutoff: cutoff))
        XCTAssertTrue(checkpointsAfter.isEmpty)
        XCTAssertEqual(saved, snapshot)
        XCTAssertNil(anchor)
        XCTAssertEqual(queuedBefore.unconfirmedCount, queuedAfter.unconfirmedCount)
        let batchIDsAfter = try await f.controller.outbox.unconfirmedBatchIDs()
        XCTAssertEqual(batchIDsAfter, batchIDsBefore)
        XCTAssertEqual(f.controller.draft, owner)
        XCTAssertTrue(f.controller.explicitBackfillPending)
        XCTAssertTrue(f.controller.backfillRemaining)
        XCTAssertFalse(f.controller.hasPendingHistoricalAnchorReset)
        let reopened = try f.reopen(now: now)
        XCTAssertEqual(reopened.initialSyncCutoff, cutoff)
        XCTAssertTrue(reopened.explicitBackfillPending)
    }

    func testRescanWithoutCutoffUsesPersonalLookbackAndRejectsUnavailableIdentity() async throws {
        for failure in ["none", "synthetic", "unpaired", "signature", "upload"] {
            let f = try PersonalRelayFixture(mode: failure == "synthetic" ? .synthetic : .personal)

            if failure != "unpaired" { try await f.activate() }
            let now = Date()
            if failure == "none" {
                try FileManager.default.removeItem(at: f.root.appendingPathComponent("personal-relay/personal-sync-metadata.json"))
                let reopened = try f.reopen(now: now)
                XCTAssertNil(reopened.initialSyncCutoff)
                let result = try await reopened.rescanCurrentHistoricalWindow(now: now)
                XCTAssertEqual(result, .started(cutoff: now - Double(RelayPhoneController.defaultPersonalLookbackDays) * 86_400))
            } else {
                let oldCutoff = f.controller.initialSyncCutoff
                if failure == "signature" { f.keys.refuseSignatureLoad = true }
                if failure == "upload", let pairing = f.controller.draft {
                    try f.keys.delete(warehouseID: pairing.warehouseID, purpose: .upload, keyID: pairing.uploadKeyID)
                }
                do { _ = try await f.controller.rescanCurrentHistoricalWindow(); XCTFail("identity must be available") }
                catch {}
                XCTAssertEqual(f.controller.initialSyncCutoff, oldCutoff)
                XCTAssertFalse(f.controller.explicitBackfillPending)
                XCTAssertFalse(f.controller.hasPendingHistoricalAnchorReset)
            }
        }
    }

    func testRescanSavedResetRecoversAfterRestartAndModelPreservesFailureMessage() async throws {
        let security = HistoricalStateSecurityFailure()
        let f = try PersonalRelayFixture(healthStateSecurity: security)

        try await f.activate()
        try await f.controller.collect(groups: [.sleep], healthStore: PersonalHealthFake(), now: Date())
        let model = relayIssueModel(f, source: PayloadHealthStoreFake(records: [:]))
        let cutoff = model.historicalSyncCutoff
        security.shouldFail = true
        await model.rescanHistoricalWindow()
        XCTAssertTrue(f.controller.hasPendingHistoricalAnchorReset)
        XCTAssertTrue(model.historicalBackfillMessage?.contains("请求已保存") == true)
        XCTAssertFalse(model.isBusy)
        security.shouldFail = false
        let reopened = try f.reopen(now: Date())
        XCTAssertTrue(reopened.hasPendingHistoricalAnchorReset)
        XCTAssertTrue(reopened.explicitBackfillPending)
        let source = HistoricalPagesFake(fullPages: 0)
        _ = try await reopened.collect(groups: [.sleep], healthStore: source, now: Date())
        XCTAssertNil(try XCTUnwrap(source.anchors.first))
        XCTAssertFalse(reopened.hasPendingHistoricalAnchorReset)
        XCTAssertFalse(reopened.explicitBackfillPending)
        XCTAssertEqual(reopened.initialSyncCutoff, cutoff)
        f.keys.refuseSignatureLoad = true
        let recoveredModel = relayIssueModel(f, source: source, controller: reopened)
        await recoveredModel.rescanHistoricalWindow()
        XCTAssertTrue(recoveredModel.historicalBackfillMessage?.contains("解锁手机后重试") == true)
    }

    func testRescanModelUsesEightRoundsAndWatermarkWhileShortcutKeepsOneRoundAndBusyGuard() async throws {
        for watermark in [false, true] {
            let f = try PersonalRelayFixture()

            _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
            try await f.controller.activateFamily()
            if watermark { try await seedRelayQueue(f, to: 400) }
            let source = HistoricalPagesFake(fullPages: 105)
            let model = relayIssueModel(f, source: source)
            let cutoff = model.historicalSyncCutoff
            var checkedBusy = false
            source.beforeQuery = {
                if !checkedBusy {
                    checkedBusy = true
                    await model.syncNow()
                    await model.rescanHistoricalWindow()
                    await model.startHistoricalBackfill(.days120)
                }
            }
            await model.rescanHistoricalWindow()
            XCTAssertEqual(source.queries, watermark ? 0 : 80)
            XCTAssertEqual(model.historicalSyncCutoff, cutoff)
            XCTAssertTrue(model.historicalBackfillPending)
            XCTAssertFalse(model.isBusy)
            if !watermark {
                _ = await model.syncFromShortcut()
                XCTAssertEqual(source.queries, 81)
                XCTAssertTrue(model.historicalBackfillPending)
                await model.syncNow()
                XCTAssertEqual(source.queries, 106)
                XCTAssertFalse(model.historicalBackfillPending)
            }
        }
    }

    func testRescanModelGuardsDoNotResetAnchors() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let cutoff = f.controller.initialSyncCutoff
        for restriction in ["unpaired", "authorization", "paused", "removal", "protected", "unavailable", "direct", "synthetic"] {
            let source = PayloadHealthStoreFake(records: [:])
            let model = relayIssueModel(f, source: source, paired: restriction != "unpaired", paused: restriction == "paused",
                authorizationStates: restriction == "authorization" ? [:] : [.sleep: .requested],
                pendingRemoval: { restriction == "removal" }, protectedDataAvailable: { restriction != "protected" },
                isAvailable: restriction != "unavailable", isRelay: restriction != "direct",
                dataMode: restriction == "synthetic" ? .synthetic : .personal)
            await model.rescanHistoricalWindow()
            XCTAssertTrue(source.limits.isEmpty, restriction)
            XCTAssertFalse(f.controller.explicitBackfillPending, restriction)
            XCTAssertEqual(f.controller.initialSyncCutoff, cutoff, restriction)
        }
    }

    func testRescanAfterLimitedReadUnlocksOldWorkoutAndSampleWithoutReuploadOrTimeZoneRewrite() async throws {
        let now = ISO8601DateFormatter().date(from: "2026-12-06T00:00:00Z")!
        let f = try PersonalRelayFixture(now: now)

        try await f.activate()
        _ = try await f.controller.startHistoricalBackfill(days: 120, now: now)
        let source = UnlockedHistoricalHealthStoreFake()
        let model = relayIssueModel(f, source: source, groups: [.activity])
        await model.syncNow()
        await model.refreshHistoricalAccessRestriction()
        XCTAssertTrue(model.isCurrentHistoricalWindowRestricted)
        let recentUUIDs = source.recentUUIDs
        var originalSnapshots: [HealthObjectSnapshot] = []
        for uuid in recentUUIDs {
            let snapshot = try await f.controller.healthState.snapshot(for: uuid)
            originalSnapshots.append(try XCTUnwrap(snapshot))
        }
        let firstEnvelopes = await f.relay.uploadedEnvelopes
        XCTAssertEqual(firstEnvelopes.count, 2)
        let cutoff = model.historicalSyncCutoff

        source.unlocked = true
        await model.syncOnForeground()
        await model.historicalAccessRefreshTask?.value
        XCTAssertNil(model.limitedHistoricalAccess)
        let beforeRescan = await f.relay.uploadedEnvelopes.count
        XCTAssertEqual(beforeRescan, firstEnvelopes.count, "advanced anchors hide the newly unlocked old data")
        await model.rescanHistoricalWindow()
        XCTAssertEqual(model.historicalSyncCutoff, cutoff)
        XCTAssertFalse(model.historicalBackfillPending)
        let pairing = try XCTUnwrap(f.controller.draft)
        let envelopes = await f.relay.uploadedEnvelopes
        let batches = try envelopes.map { envelope in
            let opened = try RelayEnvelope.open(envelope, pairing: pairing.cryptoPairing(), key: f.recipient)
            return try JSONDecoder().decode(IngestBatch.self, from: CanonicalJSON.encode(XCTUnwrap(opened["batch"])))
        }
        let samples = batches.flatMap(\.samples)
        let workouts = batches.flatMap(\.workouts)
        XCTAssertEqual(samples.count, 3)
        XCTAssertEqual(workouts.count, 3)
        XCTAssertEqual(Set(samples.map(\.externalUUID)).count, samples.count)
        XCTAssertEqual(Set(workouts.map(\.externalUUID)).count, workouts.count)
        let oldWorkout = try XCTUnwrap(workouts.first { UUID(uuidString: $0.externalUUID) == source.oldWorkoutUUID })
        XCTAssertEqual(oldWorkout.sourceName, "UNLOCKED_SYNTHETIC_SOURCE")
        XCTAssertTrue(oldWorkout.startTime.rawValue.hasPrefix("2026-10-29"))
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(oldWorkout)) as? [String: Any])
        XCTAssertEqual(wire["source_name"] as? String, "UNLOCKED_SYNTHETIC_SOURCE")
        XCTAssertTrue(samples.contains { UUID(uuidString: $0.externalUUID) == source.oldSampleUUID })
        for original in originalSnapshots {
            let saved = try await f.controller.healthState.snapshot(for: original.uuid)
            XCTAssertEqual(saved, original, "rescan must preserve first payload's timezone and date semantics")
        }
        let unconfirmed = try await f.controller.outbox.snapshot()
        XCTAssertEqual(unconfirmed.unconfirmedCount, envelopes.count)
        try await f.relay.commit(pairing: pairing, receiptKey: f.receipt)
        let committed = try await f.controller.outbox.synchronize(now: Date() + 61)
        XCTAssertEqual(committed.unconfirmedCount, 0, "only verified A2 releases the original and rescanned batches")
    }

    func testExpiredDrainDeadlineIsConsumedOnceAndNewDeadlineWakesAgain() async throws {
        let clock = RelayUploadTestClock()
        let f = try PersonalRelayFixture(monotonicNow: { clock.now })

        _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
        try await f.controller.activateFamily()
        let now = Date() - 120
        try await seedRelayQueue(f, to: 61, now: now)
        let model = relayIssueModel(f, source: PersonalHealthFake())
        await model.pollRelayReceipts(now: now)
        let first = try XCTUnwrap(model.sessionProgress.pacedUploadUntil)
        XCTAssertEqual(model.nextForegroundPollInterval(), 0)
        XCTAssertEqual(model.nextForegroundPollInterval(), 60)
        // A later wall-date projection publishes a different, still expired deadline.
        await model.pollRelayReceipts(now: now + 1)
        XCTAssertNotEqual(model.sessionProgress.pacedUploadUntil, first)
        XCTAssertEqual(model.nextForegroundPollInterval(), 0)
        XCTAssertEqual(model.nextForegroundPollInterval(), 60)
    }

    func testExpiredDrainWakeWithUnreadableQueueDoesNotRetryWithoutDefaultWait() async throws {
        let clock = RelayUploadTestClock()
        let f = try PersonalRelayFixture(monotonicNow: { clock.now })

        _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
        try await f.controller.activateFamily()
        let now = Date() - 120
        try await seedRelayQueue(f, to: 61, now: now)
        let model = relayIssueModel(f, source: PersonalHealthFake())
        await model.pollRelayReceipts(now: now)
        let directory = f.root.appendingPathComponent("personal-relay/relay-outbox")
        let entry = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .first { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil })
        try Data().write(to: entry) // Protected queue read fails before any HTTP.
        do {
            _ = try await f.controller.outbox.snapshot()
            XCTFail("the queue must be unreadable")
        } catch { XCTAssertEqual(error as? PhoneOutboxError, .storageUnavailable) }
        let before = await f.relay.requestCount
        var attempts = 0
        var intervals: [TimeInterval] = []
        let observer = model.$syncOperationActive.sink { if $0 { attempts += 1 } }
        // Mirror the modifier's two iterations without waiting the default minute.
        for _ in 0..<2 {
            let interval = model.nextForegroundPollInterval()
            intervals.append(interval)
            if interval == 0 { await model.foregroundPollWake() }
        }
        XCTAssertEqual(intervals, [0, 60])
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(model.syncState.errorCategory, .unknown)
        let after = await f.relay.requestCount
        XCTAssertEqual(after, before)
        withExtendedLifetime(observer) {}
    }

    func testNetworkRestorationReturnsWhileResultGETIsInFlight() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let now = Date()
        try await seedRelayQueue(f, to: 1, now: now - 61)
        let source = PersonalHealthFake()
        let model = relayIssueModel(f, source: source)
        await model.pollRelayReceipts(now: now - 61)
        try await f.relay.commit(pairing: XCTUnwrap(f.controller.draft), receiptKey: f.receipt)
        await model.pollRelayReceipts(now: now)
        let gate = RelayReadGate()
        let entered = expectation(description: "result GET is in flight")
        await f.relay.observeRequests {
            entered.fulfill()
            await gate.wait()
        }
        model.refreshProcessingResults()
        await fulfillment(of: [entered], timeout: 2)
        XCTAssertTrue(model.isBusy)
        let before = await f.relay.requestCount
        let result = await model.sync(trigger: .networkRestored)
        XCTAssertNil(result)
        XCTAssertNotEqual(model.syncState.errorCategory, .network)
        let during = await f.relay.requestCount
        XCTAssertEqual(during, before)
        XCTAssertEqual(source.queries, 0)
        await gate.open()
        await waitForResultRefresh(model)
        XCTAssertFalse(model.isBusy)
        XCTAssertFalse(model.resultLoadFailed)
        XCTAssertNotEqual(model.syncState.errorCategory, .network)
        let after = await f.relay.requestCount
        XCTAssertEqual(after, before + 1)
    }

    func testColdSessionIncludesCheckpointedBatchUntilItsA2Confirmation() async throws {
        let f = try PersonalRelayFixture()

        _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
        try await f.controller.activateFamily()
        let pairing = try XCTUnwrap(f.controller.draft)
        let now = Date()
        _ = try await f.controller.collectWithProgress(groups: [.sleep],
            healthStore: PayloadHealthStoreFake(records: [:]), now: now)
        let x = UUID().uuidString.lowercased()
        let batch = IngestBatch(deviceID: pairing.deviceID, batchID: x,
            sentAt: try RFC3339Timestamp("2026-11-24T09:00:00Z"), source: .healthkit,
            samples: [], workouts: [], sleepSegments: [])
        _ = try await f.controller.outbox.enqueue(batch: JSONEncoder().encode(batch),
            checkpoint: Data("pending-reader-checkpoint".utf8), now: now)
        try await seedRelayQueue(f, to: 2, now: now)
        let reopened = try f.reopen(now: now)
        let model = relayIssueModel(f, source: PersonalHealthFake(), controller: reopened)
        await model.pollRelayReceipts(now: now)
        XCTAssertEqual(model.sessionProgress.sessionInitialUnconfirmed, 2)
        XCTAssertTrue(model.sessionTrackedBatchIDs.contains(x))
        try await f.relay.commit(pairing: pairing, receiptKey: f.receipt)
        await model.pollRelayReceipts(now: now + 61)
        XCTAssertEqual(model.syncState.relayPendingUpload, 1)
        XCTAssertEqual(model.sessionProgress.sessionA2Confirmed, 1)
        XCTAssertEqual(model.relayBatchProgress, .init(total: 2, reachedA1: 1, confirmedA2: 1))
        XCTAssertEqual(model.relayBatchProgress?.a2Percent, 50)
        try await reopened.outbox.markCheckpointCommitted(x)
        await model.pollRelayReceipts(now: now + 62)
        try await f.relay.commit(pairing: pairing, receiptKey: f.receipt)
        await model.pollRelayReceipts(now: now + 123)
        XCTAssertEqual(model.sessionProgress.sessionA2Confirmed, 2)
        XCTAssertEqual(model.relayBatchProgress, .init(total: 2, reachedA1: 2, confirmedA2: 2))
    }

    func testFailedA2CleanupStillSettlesSessionOnceAndRetryOnlyDeletesFile() async throws {
        let failOnce = SyncPauseState(paused: true)
        let f = try PersonalRelayFixture(beforeRemoving: { url in
            if UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil, failOnce.isPaused() {
                failOnce.setPaused(false)
                throw PhoneOutboxError.storageUnavailable
            }
        })

        _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
        try await f.controller.activateFamily()
        let now = Date()
        try await seedRelayQueue(f, to: 1, now: now)
        let model = relayIssueModel(f, source: PersonalHealthFake())
        await model.pollRelayReceipts(now: now)
        let id = try XCTUnwrap(model.sessionTrackedBatchIDs.first)
        let file = f.root.appendingPathComponent("personal-relay/relay-outbox/\(id).plist")
        try await f.relay.commit(pairing: XCTUnwrap(f.controller.draft), receiptKey: f.receipt)
        await model.pollRelayReceipts(now: now + 61)
        let failedCleanup = try await f.controller.outbox.snapshot()
        XCTAssertEqual(failedCleanup.settledBatchIDs, [id])
        XCTAssertEqual(failedCleanup.unconfirmedCount, 0)
        XCTAssertEqual(model.sessionProgress.sessionA2Confirmed, 1)
        XCTAssertEqual(model.syncState.relayCommittedCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let before = await f.relay.requestCount
        await model.pollRelayReceipts(now: now + 62)
        let after = await f.relay.requestCount
        XCTAssertEqual(after, before, "retry settles the local receipt without HTTP")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(model.sessionProgress.sessionA2Confirmed, 1)
        XCTAssertEqual(model.syncState.relayCommittedCount, 1)
        XCTAssertEqual(model.sessionConfirmedBatchIDs, [id])
    }

    func testNetworkRestorationSharesOneEightRequestBudgetWithAndWithoutLocalIssueInBackground() async throws {
        for foreground in [true, false] {
            for issue in [nil, "原读取失败"] as [String?] {
                let f = try PersonalRelayFixture()

                try await f.activate()
                try await seedRelayQueue(f, to: 25)
                let source = PersonalHealthFake()
                let model = relayIssueModel(f, source: source, issue: issue)
                model.setRelayForegroundActive(foreground)
                let before = await f.relay.requestCount
                await model.sync(trigger: .networkRestored)
                let after = await f.relay.requestCount
                XCTAssertEqual(after - before, 8, "foreground=\(foreground), issue=\(issue != nil)")
                XCTAssertEqual(source.queries, 1)
                XCTAssertEqual(model.syncState.relayAwaitingMac, 8)
            }
        }
    }

    func testMixedUploadsAndDueA2RequestsShareWindowAndA2OnlyPacingSchedulesWake() async throws {
        let clock = RelayUploadTestClock()
        let f = try PersonalRelayFixture(monotonicNow: { clock.now })

        _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
        try await f.controller.activateFamily()
        let now = Date()
        try await seedRelayQueue(f, to: 70, now: now)
        let model = relayIssueModel(f, source: PersonalHealthFake())
        await model.pollRelayReceipts(now: now)
        XCTAssertEqual(model.syncState.relayPendingUpload, 10)
        clock.advance(by: 61)
        let before = await f.relay.requestCount
        await model.pollRelayReceipts(now: now + 61)
        let after = await f.relay.requestCount
        XCTAssertEqual(after - before, 60, "10 POST plus 50 due A2 GET use one shared window")
        XCTAssertEqual(model.syncState.relayPendingUpload, 0)
        XCTAssertEqual(model.syncState.relayAwaitingMac, 70)
        let deadline = try XCTUnwrap(model.sessionProgress.pacedUploadUntil)
        XCTAssertEqual(model.nextForegroundPollInterval(now: deadline - 12), 12)
        await model.pollRelayReceipts(now: now + 62)
        let still = await f.relay.requestCount
        XCTAssertEqual(still, after)
        clock.advance(by: 61)
        await model.pollRelayReceipts(now: now + 122)
        let polls = await f.relay.requestCount
        XCTAssertEqual(polls - still, 60, "A2-only polling also stops at sixty")
        XCTAssertNotNil(model.sessionProgress.pacedUploadUntil)
    }

    func testPersonalResultRefreshSharesQuotaAnd429WithQueueDrain() async throws {
        let clock = RelayUploadTestClock()
        let f = try PersonalRelayFixture(monotonicNow: { clock.now })

        try await f.activate() // Authentication GET consumes the first slot.
        let now = Date()
        try await seedRelayQueue(f, to: 1, now: now - 61)
        let model = relayIssueModel(f, source: PersonalHealthFake())
        await model.pollRelayReceipts(now: now - 61)
        try await f.relay.commit(pairing: XCTUnwrap(f.controller.draft), receiptKey: f.receipt)
        await model.pollRelayReceipts(now: now)
        await f.relay.observeRequests { clock.advance(by: 0.2) }
        for _ in 0..<57 {
            model.refreshProcessingResults()
            await waitForResultRefresh(model)
        }
        let exhausted = await f.relay.requestCount
        XCTAssertEqual(exhausted, 60)
        await model.syncNow()
        let after = await f.relay.requestCount
        XCTAssertEqual(after, exhausted)
        XCTAssertEqual(model.syncState.relayPendingUpload, 1)
        XCTAssertNotNil(model.sessionProgress.pacedUploadUntil)
        XCTAssertLessThan(model.nextForegroundPollInterval(), 60)
        clock.advance(by: 61)
        await f.relay.limitNextRequest(retryAfter: 12)
        model.refreshProcessingResults()
        await waitForResultRefresh(model)
        XCTAssertNotNil(model.sessionProgress.rateLimitedUntil)
        let limited = await f.relay.requestCount
        XCTAssertEqual(limited, after + 1)
        await model.syncNow()
        let blocked = await f.relay.requestCount
        XCTAssertEqual(blocked, limited)
    }

    func testBusyShortWakeIsRetriedWhenAuthorizationReleasesAndExpiredWakeIsImmediate() async throws {
        let clock = RelayUploadTestClock()
        let f = try PersonalRelayFixture(monotonicNow: { clock.now })

        _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
        try await f.controller.activateFamily()
        let now = Date()
        try await seedRelayQueue(f, to: 61, now: now - 61)
        let entered = expectation(description: "authorization holds operation lock")
        let gate = RelayReadGate()
        let model = relayIssueModel(f, source: PersonalHealthFake(), authorizationRequest: { _ in
            entered.fulfill()
            await gate.wait()
            return [:] // No follow-on collection; the deferred wake owns the resumed transport.
        })
        await model.pollRelayReceipts(now: now - 61)
        XCTAssertEqual(model.nextForegroundPollInterval(), 0)
        let authorization = Task { await model.requestAuthorization() }
        await fulfillment(of: [entered], timeout: 2)
        clock.advance(by: 61)
        await model.foregroundPollWake()
        XCTAssertTrue(model.pendingPacedWake)
        await gate.open()
        await authorization.value
        await waitForPendingUploadDrain(model)
        XCTAssertFalse(model.pendingPacedWake)
        XCTAssertEqual(model.syncState.relayPendingUpload, 0)
    }

    func testMountedForegroundSleeperSwitchesToReopenedModelAndDrainsExpiredWork() async throws {
        let clock = RelayUploadTestClock()
        let f = try PersonalRelayFixture(monotonicNow: { clock.now })

        _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
        try await f.controller.activateFamily()
        let now = Date() - 120
        try await seedRelayQueue(f, to: 61, now: now)
        // Reopening also schedules a foreground read. Keep it from adding a 62nd batch
        // after the sleeper has drained the last upload and exhausted the request quota.
        let replacement = relayIssueModel(f, source: PayloadHealthStoreFake(records: [:]))
        await replacement.pollRelayReceipts(now: now)
        let consumed = try XCTUnwrap(replacement.sessionProgress.pacedUploadUntil)
        XCTAssertEqual(replacement.nextForegroundPollInterval(), 0)
        // Publish a distinct expired deadline without depending on the time spent seeding the queue.
        await replacement.pollRelayReceipts(now: now + 1)
        let due = try XCTUnwrap(replacement.sessionProgress.pacedUploadUntil)
        XCTAssertNotEqual(due, consumed)
        XCTAssertLessThan(due, Date())
        XCTAssertEqual(replacement.syncState.relayPendingUpload, 1)
        var available = false
        var builds = 0
        let host = ProtectedAppHost(stateName: nil, build: {
            builds += 1
            return builds == 1 ? .uiTest(stateName: "unavailable") : replacement
        }, dataAvailable: { available })
        host.setRelayForegroundActive(true)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let mounted = expectation(description: "polling view mounted before reopening storage")
        let probe = RelayWakeHostProbe(host: host).onAppear { mounted.fulfill() }
        window.rootViewController = UIHostingController(rootView: probe)
        window.makeKeyAndVisible()
        defer {
            host.setRelayForegroundActive(false)
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        await fulfillment(of: [mounted], timeout: 2)
        XCTAssertFalse(host.model.isAvailable)
        clock.advance(by: 61)
        available = true
        host.reopenProtectedStores()
        await waitForPendingUploadDrain(replacement)
        XCTAssertTrue(host.model === replacement)
        XCTAssertEqual(replacement.syncState.relayPendingUpload, 0)
        XCTAssertEqual(replacement.syncState.relayAwaitingMac, 61)
    }

    func testWindowlessShortcutReceivesNotificationStopEvenBeforeSystemBooleanChanges() async throws {
        let f = try PersonalRelayFixture()

        _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
        try await f.controller.activateFamily()
        let source = HistoricalPagesFake(fullPages: 20)
        let model = relayIssueModel(f, source: source, protectedDataAvailable: { true })
        let host = ProtectedAppHost(stateName: nil, build: { model }, dataAvailable: { true })
        defer { NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil) }
        source.beforeQuery = {
            if source.queries == 2 {
                NotificationCenter.default.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
            }
        }
        // Each shortcut now commits only one page. Preserve a committed first page from
        // the previous envelope, then lock during the next envelope's single query.
        _ = await host.syncFromShortcut()
        XCTAssertEqual(source.queries, 1)
        let committedAnchor = try await f.controller.healthState.anchor(for: HKCategoryTypeIdentifier.sleepAnalysis.rawValue)
        XCTAssertNotNil(committedAnchor)
        let before = await f.relay.requestCount
        let shortcut = Task { await host.syncFromShortcut() }
        let message = await shortcut.value
        XCTAssertEqual(message, ProtectedAppHost.lockedSyncMessage)
        XCTAssertEqual(source.queries, 2)
        XCTAssertEqual(model.sessionProgress.sessionEnqueuedBatches, 1)
        XCTAssertTrue(model.collectionInterrupted)
        let after = await f.relay.requestCount
        XCTAssertEqual(after, before)
        let blocked = await host.syncFromShortcut()
        XCTAssertEqual(blocked, ProtectedAppHost.lockedSyncMessage)
        XCTAssertEqual(source.queries, 2)
        source.beforeQuery = nil
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        _ = await host.prepareProtectedStoresIfNeeded()
        let lockedAnchor = try await f.controller.healthState.anchor(for: HKCategoryTypeIdentifier.sleepAnalysis.rawValue)
        XCTAssertEqual(lockedAnchor, committedAnchor)
        let resumed = Task { await host.syncFromShortcut() }
        _ = await resumed.value
        XCTAssertGreaterThan(source.queries, 2)
    }

    func testA2DeletionPauseAndPostCommitMetadataFailureCannotLoseOrDoubleCountSessionFact() async throws {
        for pauseAfterRemoval in [true, false] {
            let paused = SyncPauseState()
            let armed = SyncPauseState()
            let failOwner = SyncPauseState()
            let f = try PersonalRelayFixture(beforeRemoving: { file in
                if armed.isPaused(), UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil {
                    if pauseAfterRemoval { paused.setPaused(true) }
                    else { failOwner.setPaused(true) }
                }
            }, beforePublishing: { file in
                if file.lastPathComponent == "owner.plist", failOwner.isPaused() {
                    failOwner.setPaused(false)
                    throw PhoneOutboxError.storageUnavailable
                }
            })

            _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
            try await f.controller.activateFamily()
            let now = Date()
            try await seedRelayQueue(f, to: 1, now: now)
            let model = relayIssueModel(f, source: PersonalHealthFake(), pauseState: paused)
            await model.pollRelayReceipts(now: now)
            let ids = model.sessionTrackedBatchIDs
            XCTAssertEqual(ids.count, 1)
            try await f.relay.commit(pairing: XCTUnwrap(f.controller.draft), receiptKey: f.receipt)
            armed.setPaused(true)
            await model.pollRelayReceipts(now: now + 61)
            XCTAssertEqual(model.sessionConfirmedBatchIDs, ids)
            XCTAssertEqual(model.sessionProgress.sessionA2Confirmed, 1)
            XCTAssertEqual(model.syncState.localPendingCount, 0)
            paused.setPaused(false)
            armed.setPaused(false)
            await model.pollRelayReceipts(now: now + 122)
            XCTAssertEqual(model.sessionProgress.sessionA2Confirmed, 1)
        }
    }

    func testColdCommittedResidueNeverEntersNewSessionNumerator() async throws {
        for addPending in [false, true] {
            let fail = SyncPauseState(paused: true)
            let f = try PersonalRelayFixture(beforeRemoving: { file in
                if UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil, fail.isPaused() {
                    fail.setPaused(false)
                    throw PhoneOutboxError.storageUnavailable
                }
            })

            try await f.activate()
            let now = Date()
            _ = try await f.controller.collect(groups: [.sleep], healthStore: PersonalHealthFake(), now: now)
            let warm = relayIssueModel(f, source: PersonalHealthFake())
            await warm.pollRelayReceipts(now: now)
            try await f.relay.commit(pairing: XCTUnwrap(f.controller.draft), receiptKey: f.receipt)
            await warm.pollRelayReceipts(now: now + 61)
            if addPending { try await seedRelayQueue(f, to: 1, now: now + 62) }
            let paused = SyncPauseState()
            let reopened = try f.reopen(now: now + 62, beforeRemoving: { file in
                if UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil { paused.setPaused(true) }
            })
            let cold = relayIssueModel(f, source: PersonalHealthFake(), controller: reopened, pauseState: paused)
            await cold.pollRelayReceipts(now: now + 62)
            XCTAssertEqual(cold.sessionProgress.sessionA2Confirmed, 0)
            XCTAssertTrue(cold.sessionConfirmedBatchIDs.isEmpty)
            XCTAssertEqual(cold.sessionProgress.sessionDenominator, addPending ? 1 : 0)
            XCTAssertEqual(cold.sessionTrackedBatchIDs.count, addPending ? 1 : 0)
            XCTAssertEqual(cold.syncState.relayPendingUpload, addPending ? 1 : 0)
            XCTAssertNotEqual(cold.relayBatchProgress?.a2Percent, 100)
            if addPending {
                XCTAssertEqual(cold.relayBatchProgress, .init(total: 1, reachedA1: 0, confirmedA2: 0))
            } else { XCTAssertFalse(cold.hasRelaySyncSession) }
        }
    }

    func testInterruptedIncrementalReadStaysIncompleteAfterQueuedPagesReachA2UntilAFullScanReturns() async throws {
        let writes = RelayBatchWriteFailure()
        let f = try PersonalRelayFixture(writeFailure: writes)

        try await f.activate()
        let source = HistoricalPagesFake(fullPages: 0)
        let model = relayIssueModel(f, source: source)
        await model.syncNow()
        XCTAssertTrue(model.familyReadComplete)
        source.fullPages = 3
        writes.cancelTask(afterSuccessfulPublishes: 1)
        let canceled = Task { await model.syncNow() }
        await canceled.value
        XCTAssertTrue(canceled.isCancelled)
        XCTAssertTrue(model.collectionInterrupted)
        XCTAssertFalse(model.familyReadComplete)
        XCTAssertNil(model.relayBatchProgress)
        await model.pollRelayReceipts(now: Date() + 61)
        try await f.relay.commit(pairing: XCTUnwrap(f.controller.draft), receiptKey: f.receipt)
        await model.pollRelayReceipts(now: Date() + 122)
        XCTAssertEqual(model.syncState.localPendingCount, 0)
        XCTAssertFalse(model.familyReadComplete)
        XCTAssertNil(model.relayBatchProgress)
        XCTAssertNil(model.relayReadCompletionText)
        await model.syncNow()
        XCTAssertFalse(model.collectionInterrupted)
        XCTAssertTrue(model.familyReadComplete)
        XCTAssertNotNil(model.relayBatchProgress)
    }

    func testCutoffDateUsesLocalDayAcrossTheUTCDateBoundary() throws {
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-04T16:30:00Z"))
        XCTAssertEqual(RelaySyncDateFormat.cutoff(date, timeZone: try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))), "2026-12-05")
        XCTAssertEqual(RelaySyncDateFormat.cutoff(date, timeZone: try XCTUnwrap(TimeZone(secondsFromGMT: 0))), "2026-12-04")
        let settings = DateFormatter()
        settings.locale = Locale(identifier: "en_US_POSIX")
        settings.dateFormat = "yyyy-MM-dd"
        XCTAssertEqual(RelaySyncDateFormat.cutoff(date), settings.string(from: date))
    }

    private func waitForResultRefresh(_ model: AppModel) async {
        let limit = ContinuousClock.now + .seconds(3)
        while model.resultRefreshing && ContinuousClock.now < limit { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(model.resultRefreshing)
    }

    private func waitForPendingUploadDrain(_ model: AppModel) async {
        // The last upload can precede reconciliation of the rest of a 61-batch pass.
        // Allow the simulator to finish that cryptographic/file work; keep both state assertions.
        let limit = ContinuousClock.now + .seconds(30)
        while (model.syncState.relayPendingUpload > 0 || model.isBusy) && ContinuousClock.now < limit {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(model.syncState.relayPendingUpload, 0)
        XCTAssertFalse(model.isBusy)
    }

    func testProtectedStoreReopenPreservesBackgroundStopSignalUntilForeground() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let source = PersonalHealthFake()
        var available = false
        var builds = 0
        let host = ProtectedAppHost(stateName: nil, build: {
            builds += 1
            return builds == 1 ? .uiTest(stateName: "unavailable") : self.relayIssueModel(f, source: source)
        }, dataAvailable: { available })
        host.setRelayForegroundActive(false)
        available = true
        host.reopenProtectedStores()
        XCTAssertEqual(builds, 2)
        let before = await f.relay.requestCount
        await host.model.syncNow()
        let after = await f.relay.requestCount
        XCTAssertEqual(after, before)
        XCTAssertEqual(source.queries, 0)
        host.setRelayForegroundActive(true)
        await host.model.syncNow()
        XCTAssertEqual(source.queries, 1)
        XCTAssertEqual(host.model.syncState.relayAwaitingMac, 1)
    }

    func testForegroundDrainsTwentyFiveBatchesWithLiveSnapshotsAndKeepsA2SingleCounted() async throws {
        let exactPercent = RelaySyncBatchProgress(total: 100, reachedA1: 29, confirmedA2: 29)
        XCTAssertEqual(exactPercent.a1Percent, 29)
        XCTAssertEqual(exactPercent.a2Percent, 29)
        let f = try PersonalRelayFixture()

        _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
        try await f.controller.activateFamily()
        try await seedRelayQueue(f, to: 25)
        let model = relayIssueModel(f, source: PersonalHealthFake())
        var pendingValues: [Int] = []
        var a2Values: [Int] = []
        var fractions: [(Double, Double)] = []
        let stateObserver = model.$syncState.sink { state in
            pendingValues.append(state.relayPendingUpload)
            let progress = model.sessionProgress
            if !progress.isReading, !model.collectionPending, !model.historicalBackfillPending,
               state.relayLocalIssue == nil, progress.sessionDenominator > 0 {
                let total = progress.sessionDenominator
                let a2 = min(total, progress.sessionA2Confirmed)
                let a1 = min(total, max(a2, total - state.relayPendingUpload - state.relayNeedsAttention))
                fractions.append((Double(a1) / Double(total), Double(a2) / Double(total)))
            }
        }
        let progressObserver = model.$sessionProgress.sink { a2Values.append($0.sessionA2Confirmed) }
        let before = await f.relay.requestCount
        await model.syncNow()
        let after = await f.relay.requestCount
        XCTAssertEqual(after - before, 26, "25 initial batches plus the new sleep page must drain across 15-request slices")
        XCTAssertEqual(model.syncState.relayPendingUpload, 0)
        XCTAssertEqual(model.syncState.relayAwaitingMac, 26)
        XCTAssertEqual(model.sessionProgress.sessionInitialUnconfirmed, 25)
        XCTAssertEqual(model.sessionProgress.sessionEnqueuedBatches, 1)
        XCTAssertEqual(model.sessionProgress.lastQueriedTypeCount, 1)
        XCTAssertEqual(model.relayBatchProgress, .init(total: 26, reachedA1: 26, confirmedA2: 0))
        for count in 0...25 { XCTAssertTrue(pendingValues.contains(count), "missing real-time pending count \(count)") }
        let pairing = try XCTUnwrap(f.controller.draft)
        try await f.relay.commit(pairing: pairing, receiptKey: f.receipt)
        await model.pollRelayReceipts(now: Date() + 61)
        XCTAssertEqual(model.sessionProgress.sessionA2Confirmed, 26, "onStep and passResult must not double count")
        XCTAssertEqual(model.relayBatchProgress, .init(total: 26, reachedA1: 26, confirmedA2: 26))
        for count in 0...26 { XCTAssertTrue(a2Values.contains(count), "missing live A2 count \(count)") }
        XCTAssertEqual(a2Values, a2Values.sorted())
        XCTAssertTrue(fractions.allSatisfy { 0 <= $0.1 && $0.1 <= $0.0 && $0.0 <= 1 })
        XCTAssertEqual(fractions.map { $0.0 }, fractions.map { $0.0 }.sorted())
        XCTAssertEqual(fractions.map { $0.1 }, fractions.map { $0.1 }.sorted())
        XCTAssertNotNil(model.relayReadCompletionText)
        await model.pollRelayReceipts(now: Date() + 122)
        XCTAssertEqual(model.sessionProgress.sessionA2Confirmed, 26)
        XCTAssertEqual(model.nextForegroundPollInterval(), 60, "A2-only and idle polling stays at 60 seconds")
        let restarted = relayIssueModel(f, source: PersonalHealthFake(), controller: try f.reopen(now: Date()))
        restarted.setPaused(true)
        await restarted.syncOnForeground()
        XCTAssertEqual(restarted.sessionProgress, RelaySyncSessionProgress())
        XCTAssertFalse(restarted.hasRelaySyncSession)
        XCTAssertNil(restarted.relayBatchProgress)
        XCTAssertEqual(restarted.syncState.relayCommittedCount, 26)
        await model.syncNow()
        XCTAssertEqual(model.sessionProgress.sessionInitialUnconfirmed, 0)
        XCTAssertEqual(model.sessionProgress.sessionEnqueuedBatches, 0)
        XCTAssertEqual(model.sessionProgress.sessionA2Confirmed, 0, "a new complete sync starts after the previous queue reached zero")
        XCTAssertNil(model.relayBatchProgress)
        withExtendedLifetime([stateObserver, progressObserver]) {}
    }

    func testReadingReportsSanitizedTypesAndIncreasingBatchesWithoutPercentages() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let source = HistoricalPagesFake(fullPages: 15)
        let model = relayIssueModel(f, source: source)
        var reading: [RelaySyncSessionProgress] = []
        let observer = model.$sessionProgress.sink { progress in
            if progress.isReading { reading.append(progress) }
        }
        source.beforeQuery = {
            XCTAssertTrue(model.sessionProgress.isReading)
            XCTAssertNil(model.relayBatchProgress)
        }
        await model.syncNow()
        XCTAssertTrue(model.collectionPending)
        XCTAssertNil(model.relayBatchProgress)
        XCTAssertEqual(model.sessionProgress.sessionEnqueuedBatches, 10)
        XCTAssertTrue(reading.contains { $0.currentTypeLabel == "睡眠" && $0.totalTypes == 1 })
        XCTAssertEqual(reading.map(\.sessionEnqueuedBatches), reading.map(\.sessionEnqueuedBatches).sorted())
        await model.syncNow()
        XCTAssertFalse(model.collectionPending)
        XCTAssertEqual(model.sessionProgress.sessionEnqueuedBatches, 16)
        XCTAssertEqual(model.sessionProgress.sessionInitialUnconfirmed, 0)
        XCTAssertEqual(model.relayBatchProgress?.total, 16)
        XCTAssertEqual(model.relayBatchProgress?.a1Fraction, 1)
        XCTAssertEqual(model.relayBatchProgress?.a2Fraction, 0)
        withExtendedLifetime(observer) {}
    }

    func testRecoveredLocalReceiptCountsOneSessionA2WithoutUsingHistoricalTotal() async throws {
        let removalFailure = SyncPauseState(paused: true)
        let f = try PersonalRelayFixture(beforeRemoving: { url in
            if UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil,
               removalFailure.isPaused() {
                removalFailure.setPaused(false)
                throw PhoneOutboxError.storageUnavailable
            }
        })

        _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
        try await f.controller.activateFamily()
        try await seedRelayQueue(f, to: 1)
        let model = relayIssueModel(f, source: PersonalHealthFake())
        await model.syncNow()
        try await f.relay.commit(pairing: XCTUnwrap(f.controller.draft), receiptKey: f.receipt)
        await model.pollRelayReceipts(now: Date() + 61)
        XCTAssertEqual(model.sessionProgress.sessionA2Confirmed, 1)
        XCTAssertEqual(model.syncState.relayCommittedCount, 1, "the exact settled batch is observed despite cleanup failure")
        let before = await f.relay.requestCount
        await model.pollRelayReceipts(now: Date() + 62)
        let after = await f.relay.requestCount
        XCTAssertEqual(after - before, 1, "recovered local receipt settles without another HTTP request")
        XCTAssertEqual(model.sessionProgress.sessionA2Confirmed, 2)
        XCTAssertEqual(model.relayBatchProgress, .init(total: 2, reachedA1: 2, confirmedA2: 2))
    }

    func testExpiredA1EnvelopeTemporarilyShowsCountsInsteadOfRegressingPercentages() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        try await seedRelayQueue(f, to: 1)
        let model = relayIssueModel(f, source: PersonalHealthFake())
        await model.syncNow()
        XCTAssertEqual(model.relayBatchProgress?.a1Fraction, 1)
        var fractions: [Double?] = []
        let observer = model.$syncState.sink { _ in fractions.append(model.relayBatchProgress?.a1Fraction) }
        await f.relay.expireNextPoll()
        await model.pollRelayReceipts(now: Date() + 61)
        XCTAssertTrue(fractions.contains(nil), "renewal exposes counts while the exact denominator formula would regress")
        XCTAssertTrue(fractions.compactMap { $0 }.allSatisfy { $0 == 1 })
        XCTAssertEqual(model.relayBatchProgress?.a1Fraction, 1)
        XCTAssertEqual(model.sessionProgress.sessionDenominator, 2)
        try await f.relay.commit(pairing: XCTUnwrap(f.controller.draft), receiptKey: f.receipt)
        await model.pollRelayReceipts(now: Date() + 122)
        XCTAssertEqual(model.sessionProgress.sessionA2Confirmed, 2)
        XCTAssertTrue(model.familyReadComplete, "the shared steps also reflect a personal relay's completed read")
        XCTAssertTrue(model.familySentComplete)
        XCTAssertTrue(model.familyReceivedComplete)
        withExtendedLifetime(observer) {}
    }

    func testShortcutKeepsSingleEightRequestPassWithLargeQueue() async throws {
        let f = try PersonalRelayFixture()

        _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
        try await f.controller.activateFamily()
        try await seedRelayQueue(f, to: 25)
        let model = relayIssueModel(f, source: PersonalHealthFake())
        let before = await f.relay.requestCount
        _ = await model.syncFromShortcut()
        let after = await f.relay.requestCount
        XCTAssertEqual(after - before, 8)
        XCTAssertEqual(model.syncState.relayPendingUpload, 18)
        XCTAssertEqual(model.syncState.relayAwaitingMac, 8)
    }

    func testForegroundUploadWindowStopsAtSixtyAndSchedulesEarlierWakeup() async throws {
        let clock = RelayUploadTestClock()
        let f = try PersonalRelayFixture(monotonicNow: { clock.now })

        try await f.activate()
        try await seedRelayQueue(f, to: 70)
        let model = relayIssueModel(f, source: PersonalHealthFake())
        await f.relay.observeRequests { clock.advance(by: 0.2) }
        await model.syncNow()
        let uploaded = await f.relay.uploadedEnvelopes.count
        XCTAssertEqual(uploaded, 59, "activation's upload-role status GET shares this first window")
        XCTAssertEqual(model.syncState.relayPendingUpload, 12)
        XCTAssertNotNil(model.sessionProgress.pacedUploadUntil)
        XCTAssertNil(model.sessionProgress.rateLimitedUntil)
        let interval = model.nextForegroundPollInterval()
        XCTAssertGreaterThan(interval, 45)
        XCTAssertLessThan(interval, 60)
        let before = await f.relay.requestCount
        await model.pollRelayReceipts()
        let after = await f.relay.requestCount
        XCTAssertEqual(after, before, "no requests may bypass the active window")
        clock.advance(by: 61)
        await model.pollRelayReceipts(now: Date() + 61)
        XCTAssertEqual(model.syncState.relayPendingUpload, 0)
        XCTAssertNotNil(model.sessionProgress.pacedUploadUntil, "remaining due A2 GETs share the next window")
        XCTAssertEqual(model.nextForegroundPollInterval(), 60)
    }

    func testGlobal429StopsImmediatelyAndRetainsRetryAfterAcrossForegroundAttempts() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        try await seedRelayQueue(f, to: 25)
        let model = relayIssueModel(f, source: PersonalHealthFake())
        await f.relay.limitNextRequest(retryAfter: 12)
        let before = await f.relay.requestCount
        await model.syncNow()
        let after = await f.relay.requestCount
        XCTAssertEqual(after - before, 1)
        let until = try XCTUnwrap(model.sessionProgress.rateLimitedUntil)
        XCTAssertNil(model.syncState.errorCategory)
        XCTAssertEqual(model.syncState.relayPendingUpload, 26)
        XCTAssertEqual(model.nextForegroundPollInterval(now: until - 12), 12)
        XCTAssertEqual(model.nextForegroundPollInterval(now: until - 0.2), 1)
        XCTAssertEqual(model.nextForegroundPollInterval(defaultInterval: 5, now: until - 12), 5)
        await model.pollRelayReceipts()
        let afterRetry = await f.relay.requestCount
        XCTAssertEqual(afterRetry, after, "global cooldown must block every other queued entry")
        model.setPaused(true)
        XCTAssertEqual(model.nextForegroundPollInterval(), 60)
    }

    func testForegroundDrainStopsImmediatelyForPauseCancellationLockAndBackground() async throws {
        for stop in ["pause", "cancel", "lock", "background"] {
            let f = try PersonalRelayFixture()

            try await f.activate()
            try await seedRelayQueue(f, to: 25)
            let model = relayIssueModel(f, source: PersonalHealthFake())
            await f.relay.observeRequests {
                if stop == "cancel" { withUnsafeCurrentTask { $0?.cancel() } }
                else {
                    await MainActor.run {
                        if stop == "pause" { model.setPaused(true) }
                        if stop == "lock" { model.setRelayProtectedDataAvailable(false) }
                        if stop == "background" { model.setRelayForegroundActive(false) }
                    }
                }
            }
            let before = await f.relay.requestCount
            let work = Task { await model.syncNow() }
            await work.value
            let after = await f.relay.requestCount
            XCTAssertEqual(after - before, 1, stop)
            XCTAssertEqual(model.syncState.relayAwaitingMac, 0, stop)
            XCTAssertFalse(model.isBusy, stop)
            if stop == "cancel" { XCTAssertTrue(work.isCancelled) }
        }
    }

    func testQueueWatermarkOnlyBlocksExplicitBackfillForManualAndShortcut() async throws {
        let clock = RelayUploadTestClock()
        let f = try PersonalRelayFixture(monotonicNow: { clock.now })

        _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
        try await f.controller.activateFamily()
        _ = try await f.controller.collect(groups: [.sleep], healthStore: PersonalHealthFake(), now: Date())
        let anchor = try await f.controller.healthState.anchor(for: HKCategoryTypeIdentifier.sleepAnalysis.rawValue)
        XCTAssertNotNil(anchor)
        let source = HistoricalPagesFake(fullPages: 500)
        _ = try await f.controller.collectWithProgress(groups: [.sleep], healthStore: source, now: Date())
        try await seedRelayQueue(f, to: 400)
        let model = relayIssueModel(f, source: source)
        XCTAssertTrue(model.collectionPending)
        XCTAssertFalse(model.historicalBackfillPending)
        var queries = source.queries
        await model.syncNow()
        XCTAssertEqual(source.queries, queries + 10)
        XCTAssertGreaterThanOrEqual(model.syncState.localPendingCount, 400)
        queries = source.queries
        let ordinaryMessage = await model.syncFromShortcut()
        XCTAssertEqual(source.queries, queries + 1)
        XCTAssertTrue(ordinaryMessage.contains("还有数据待读取"), ordinaryMessage)
        XCTAssertFalse(model.historicalBackfillPending)
        _ = try await f.controller.startHistoricalBackfill(days: 120)
        clock.advance(by: 61)
        queries = source.queries
        let beforeManualHTTP = await f.relay.requestCount
        await model.syncNow()
        let afterManualHTTP = await f.relay.requestCount
        XCTAssertEqual(source.queries, queries)
        XCTAssertGreaterThan(afterManualHTTP, beforeManualHTTP)
        XCTAssertTrue(model.historicalBackfillPending)
        XCTAssertGreaterThanOrEqual(model.syncState.localPendingCount, 400)
        clock.advance(by: 61)
        let historicalMessage = await model.syncFromShortcut()
        let afterShortcutHTTP = await f.relay.requestCount
        XCTAssertEqual(source.queries, queries)
        XCTAssertGreaterThan(afterShortcutHTTP, afterManualHTTP)
        XCTAssertTrue(historicalMessage.contains("等待 Mac"), historicalMessage)
    }

    func testFamilySelectionBeforeActivationDoesNotCreateOrFreezeCutoff() async throws {
        let t0 = Date(timeIntervalSince1970: 1_795_478_400)
        var clock = t0
        let f = try PersonalRelayFixture(now: t0, currentTime: { clock })

        _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: t0 + 600))
        let executor = PersonalCutoffExecutor()
        let adapter = HealthStoreAdapter(anchoredQueryExecutor: executor)
        let model = relayIssueModel(f, source: adapter, groups: HealthDataGroup.coreGroups, paired: false)
        XCTAssertTrue(model.updateSelection(HealthDataGroup.coreGroups.subtracting([.body])))
        XCTAssertNil(f.controller.initialSyncCutoff)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("personal-relay/personal-sync-metadata.json").path))
        clock += 7 * 86_400
        try await f.controller.activateFamily()
        let cutoff = t0 + 7 * 86_400 - 14 * 86_400
        XCTAssertEqual(f.controller.initialSyncCutoff, cutoff)
        _ = try await f.controller.collect(groups: model.selectedGroups, healthStore: adapter, now: clock)
        XCTAssertFalse(executor.dates.isEmpty)
        XCTAssertTrue(executor.dates.allSatisfy { $0 == cutoff })
    }

    func testOrdinaryAnchoredContinuationKeepsOneRoundAcrossTwoManualSyncsAndRestart() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        _ = try await f.controller.collect(groups: [.sleep], healthStore: PersonalHealthFake(), now: Date())
        let source = HistoricalPagesFake(fullPages: 30)
        let model = relayIssueModel(f, source: source)
        await model.syncNow()
        XCTAssertEqual(source.queries, 10)
        XCTAssertTrue(model.collectionPending)
        XCTAssertFalse(model.historicalBackfillPending)
        XCTAssertNil(model.historicalBackfillStatusText)
        let reopened = try f.reopen(now: Date())
        XCTAssertFalse(reopened.explicitBackfillPending)
        let second = relayIssueModel(f, source: source, controller: reopened)
        await second.syncNow()
        XCTAssertEqual(source.queries, 20)
        XCTAssertTrue(second.collectionPending)
        XCTAssertFalse(second.historicalBackfillPending)
    }

    func testUnreadPagesWithAllQueuedBatchesAtA1ShowSentBatchesWaitingForMac() async throws {
        let f = try PersonalRelayFixture()

        _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
        try await f.controller.activateFamily()
        let now = Date()
        let source = HistoricalPagesFake(fullPages: 30)
        _ = try await f.controller.collectWithProgress(groups: [.sleep], healthStore: source, now: now)
        _ = try await f.controller.outbox.synchronize(now: now)
        _ = try await f.controller.outbox.synchronize(now: now + 1)
        let model = relayIssueModel(f, source: source)
        await model.pollRelayReceipts(now: now + 2)
        XCTAssertTrue(model.collectionPending)
        XCTAssertEqual(model.syncState.relayPendingUpload, 0)
        XCTAssertGreaterThan(model.syncState.relayAwaitingMac, 0)
        XCTAssertEqual(model.familySendStatusText, "已发批次等待 Mac")
        XCTAssertEqual(model.familyReceiveStatusText, "等待 Mac 收取")
        XCTAssertFalse(model.familySentComplete)
        XCTAssertFalse(model.familyReceivedComplete)
        XCTAssertEqual(source.queries, 10)
    }

    func testChangedSelectionInvalidatesOldA2UntilSelectedRangeIsQueriedAcrossRestart() async throws {
        let f = try PersonalRelayFixture()

        _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
        try await f.controller.activateFamily()
        let source = PersonalHealthFake()
        let model = relayIssueModel(f, source: source, groups: [.activity])
        await model.syncNow()
        try await f.relay.commit(pairing: XCTUnwrap(f.controller.draft), receiptKey: f.receipt)
        await model.pollRelayReceipts(now: Date() + 61)
        XCTAssertTrue(model.familyReceivedComplete)
        let enabled = await model.setOptionalEnhancedEnabled(true)
        XCTAssertTrue(enabled)
        XCTAssertNil(model.familyCollectionResult)
        XCTAssertTrue(model.collectionPending)
        XCTAssertFalse(model.familyReadComplete)
        XCTAssertFalse(model.familySentComplete)
        XCTAssertFalse(model.familyReceivedComplete)
        XCTAssertNotEqual(model.familySyncStatusTitle, "家人 Mac 已收妥")
        let queried = source.queries
        let reopened = try f.reopen(now: Date())
        XCTAssertTrue(reopened.hasUnreadSelectedRange([.activity, .optionalEnhanced]))
        let resumed = relayIssueModel(f, source: source, groups: [.activity, .optionalEnhanced], paused: true, controller: reopened)
        await resumed.syncOnForeground()
        XCTAssertEqual(source.queries, queried)
        XCTAssertGreaterThan(resumed.syncState.relayCommittedCount, 0)
        XCTAssertFalse(resumed.familyReceivedComplete)
        XCTAssertNotEqual(resumed.familySyncStatusTitle, "家人 Mac 已收妥")
        resumed.setPaused(false)
        await resumed.syncNow()
        XCTAssertFalse(resumed.collectionPending)
        XCTAssertFalse(reopened.hasUnreadSelectedRange([.activity, .optionalEnhanced]))
        XCTAssertTrue(resumed.familyReadComplete)
        // A core-group change invalidates the same persistent completion evidence.
        XCTAssertTrue(resumed.updateSelection([.heart]))
        XCTAssertTrue(reopened.hasUnreadSelectedRange(resumed.selectedGroups))
        XCTAssertTrue(resumed.collectionPending)
        XCTAssertFalse(resumed.familyReceivedComplete)
    }

    func testTypeFailureSummarySurvivesPausedRestartAndClearsOnlyAfterValidQuery() async throws {
        let f = try PersonalRelayFixture()

        _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
        try await f.controller.activateFamily()
        let identifier = HKQuantityTypeIdentifier.activeEnergyBurned.rawValue
        let stamp = try RFC3339Timestamp("2026-11-24T08:00:00Z")
        let sampleID = UUID()
        let record = HealthStoreRecord.quantity(.init(uuid: sampleID, originalType: identifier,
            value: 1, unit: "kcal", start: stamp, end: stamp, sourceName: "PRIVATE_SOURCE", sourceDevice: nil))
        let source = PayloadHealthStoreFake(records: [identifier: [record]])
        let model = relayIssueModel(f, source: source, groups: [.activity])
        await model.syncNow()
        try await f.relay.commit(pairing: XCTUnwrap(f.controller.draft), receiptKey: f.receipt)
        await model.pollRelayReceipts(now: Date() + 61)
        XCTAssertTrue(model.familyReceivedComplete)
        source.failedIdentifier = identifier
        source.failure = NSError(domain: "PRIVATE_ERROR_PAYLOAD", code: 99)
        await model.syncNow()
        XCTAssertNotNil(f.controller.collectionFailure)
        model.setPaused(true)
        let metadataURL = f.root.appendingPathComponent("personal-relay/personal-sync-metadata.json")
        let raw = try Data(contentsOf: metadataURL)
        let metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        let summary = try XCTUnwrap(metadata["collectionFailure"] as? [String: String])
        XCTAssertEqual(Set(summary.keys), ["typeIdentifier", "category"])
        let text = String(decoding: raw, as: UTF8.self)
        for secret in [sampleID.uuidString, "PRIVATE_SOURCE", "PRIVATE_ERROR_PAYLOAD"] { XCTAssertFalse(text.contains(secret)) }
        let queries = source.limits[identifier]?.count
        let reopened = try f.reopen(now: Date())
        let resumed = relayIssueModel(f, source: source, groups: [.activity], paused: true, controller: reopened)
        await resumed.syncOnForeground()
        await resumed.pollRelayReceipts(now: Date() + 61)
        XCTAssertEqual(source.limits[identifier]?.count, queries)
        XCTAssertGreaterThan(resumed.syncState.relayCommittedCount, 0)
        XCTAssertTrue(resumed.syncState.relayLocalIssue?.contains("活动能量（读取或受保护存储不可用）") == true)
        XCTAssertFalse(resumed.familyReadComplete)
        XCTAssertFalse(resumed.familySentComplete)
        XCTAssertFalse(resumed.familyReceivedComplete)
        XCTAssertNotEqual(resumed.familySyncStatusTitle, "家人 Mac 已收妥")
        // A no-query pass and receipt-only pass retain the persisted summary.
        _ = try await reopened.collect(groups: [], healthStore: source, now: Date())
        XCTAssertNotNil(reopened.collectionFailure)
        source.failedIdentifier = nil
        resumed.setPaused(false)
        await resumed.syncNow()
        XCTAssertNil(resumed.syncState.relayLocalIssue)
        XCTAssertNil(reopened.collectionFailure)
        XCTAssertNil(try f.reopen(now: Date()).collectionFailure)
        XCTAssertTrue(resumed.familyCheckedWithoutData)
        XCTAssertEqual(resumed.familySendStatusText, "暂无新数据")
        XCTAssertEqual(resumed.familyReceiveStatusText, "暂无新数据")
        XCTAssertFalse(resumed.familySentComplete)
        XCTAssertFalse(resumed.familyReceivedComplete)
    }

    func testMetadataWriteFailureKeepsOriginalTypeFailureAndRetriesPendingFacts() async throws {
        let security = HistoricalStateSecurityFailure()
        let f = try PersonalRelayFixture(metadataSecurity: security)

        _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
        try await f.controller.activateFamily()
        let source = PayloadHealthStoreFake(records: [:])
        let continuingType = HKQuantityTypeIdentifier.heartRate.rawValue
        source.fullPageIdentifier = continuingType
        source.failedIdentifier = HKQuantityTypeIdentifier.activeEnergyBurned.rawValue
        source.beforeQuery = { security.shouldFail = true }
        let model = relayIssueModel(f, source: source, groups: [.activity, .heart, .body, .optionalEnhanced])
        await model.syncNow()
        XCTAssertTrue(model.syncState.relayLocalIssue?.contains("活动能量（数据编码校验失败）") == true)
        XCTAssertTrue(model.collectionPending)
        XCTAssertTrue(f.controller.backfillRemaining)
        XCTAssertTrue(f.controller.collectionMetadataNeedsPersistence)
        XCTAssertEqual(f.controller.collectionFailure?.category, .encoding)
        let firstAnchor = try await f.controller.healthState.anchor(for: continuingType)
        XCTAssertEqual(firstAnchor, HKQueryAnchor(fromValue: 10))
        await model.syncNow()
        let secondAnchor = try await f.controller.healthState.anchor(for: continuingType)
        XCTAssertEqual(source.limits[continuingType]?.count, 20)
        XCTAssertEqual(secondAnchor, HKQueryAnchor(fromValue: 20))
        XCTAssertTrue(model.syncState.relayLocalIssue?.contains("活动能量（数据编码校验失败）") == true)
        XCTAssertTrue(f.controller.collectionMetadataNeedsPersistence)
        let disabled = await model.setOptionalEnhancedEnabled(false)
        XCTAssertTrue(disabled)
        XCTAssertTrue(model.updateSelection([.activity, .heart]))
        XCTAssertTrue(security.shouldFail)
        source.beforeQuery = nil
        security.shouldFail = false
        await model.syncNow()
        XCTAssertFalse(f.controller.collectionMetadataNeedsPersistence)
        let reopened = try f.reopen(now: Date())
        XCTAssertTrue(reopened.backfillRemaining)
        XCTAssertEqual(reopened.collectionFailure?.typeIdentifier, source.failedIdentifier)
        XCTAssertEqual(reopened.collectionFailure?.category, .encoding)
        // A direct caller still receives the original typed failure, including other types' more-pages fact.
        security.shouldFail = true
        do {
            _ = try await f.controller.collectWithProgress(groups: [.activity, .heart], healthStore: source, now: Date())
            XCTFail("must retain original failure")
        } catch let failure as RelayTypeCollectionFailure {
            XCTAssertEqual(failure.typeIdentifier, source.failedIdentifier)
            XCTAssertEqual(failure.underlying as? PhoneOutboxError, .invalidBatch)
            XCTAssertTrue(failure.hasMorePages)
        }
    }

    func testRealControllerShrinksOnlyWrapperOversizePageFromSameAnchorAndQueuesAllRecords() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let pairing = try XCTUnwrap(f.controller.draft)
        let now = Date()
        let stamp = try RFC3339TimestampFormatter(timeZone: .current).timestamp(for: now)
        let identifier = HKQuantityTypeIdentifier.activeEnergyBurned.rawValue
        let ids = (0..<100).map { _ in UUID() }
        func records(padding: Int) -> [HealthStoreRecord] {
            ids.enumerated().map { index, id in
                .quantity(.init(uuid: id, originalType: identifier, value: 1e-7, unit: "kcal", start: stamp, end: stamp,
                    sourceName: index == 0 ? String(repeating: "x", count: padding) : "SYNTHETIC", sourceDevice: nil))
            }
        }
        func batchData(_ records: [HealthStoreRecord]) throws -> Data {
            let samples = try records.compactMap { record -> HealthSamplePayload? in
                guard case .quantity(let quantity) = record else { return nil }
                return try HealthPayloadMapper().mapQuantity(quantity)
            }
            return try JSONEncoder().encode(IngestBatch(deviceID: pairing.deviceID, batchID: UUID().uuidString.lowercased(),
                sentAt: stamp, source: .healthkit, samples: samples, workouts: [], sleepSegments: []))
        }
        func wrappedSize(_ data: Data) throws -> Int {
            let body = try CanonicalJSON.object(CanonicalJSON.normalize(data))
            return try CanonicalJSON.encode(["warehouse_id": pairing.warehouseID, "device_id": pairing.deviceID,
                "pairing_epoch": pairing.epoch, "batch_id": try XCTUnwrap(body["batch_id"]), "batch": body]).count
        }
        let padding = try 512 * 1024 + 1 - wrappedSize(batchData(records(padding: 0)))
        let page = records(padding: padding)
        let data = try batchData(page)
        XCTAssertLessThanOrEqual(try CanonicalJSON.normalize(data).count, 512 * 1024)
        XCTAssertEqual(try wrappedSize(data), 512 * 1024 + 1)
        XCTAssertThrowsError(try PhoneOutbox.validateBatchPayload(data, pairing: pairing)) {
            XCTAssertEqual($0 as? PhoneOutboxError, .batchTooLarge)
        }
        let source = WrappedLimitPagesFake(identifier: identifier, records: page)
        let outcome = try await f.controller.collectWithProgress(groups: [.activity], healthStore: source, now: now)
        XCTAssertEqual(outcome, RelayCollectionOutcome(result: .queriedSelectedTypes(hasNewData: true), hasMorePages: false))
        XCTAssertEqual(source.limits, [100, 50, 100])
        XCTAssertNil(source.anchors[0])
        XCTAssertNil(source.anchors[1])
        XCTAssertEqual(source.anchors[2], HKQueryAnchor(fromValue: 50))
        _ = try await f.controller.outbox.synchronize(now: now)
        let envelopes = await f.relay.uploadedEnvelopes
        let samples = try envelopes.flatMap { raw -> [HealthSamplePayload] in
            let plaintext = try RelayEnvelope.open(raw, pairing: pairing.cryptoPairing(), key: f.recipient)
            let batch = try JSONDecoder().decode(IngestBatch.self, from: CanonicalJSON.encode(XCTUnwrap(plaintext["batch"])))
            return batch.samples
        }
        XCTAssertEqual(samples.count, 100)
        XCTAssertEqual(Set(samples.map(\.externalUUID)), Set(ids.map(\.uuidString)))
    }

    func testDecimalEnergyAndWorkoutFieldsPassControllerPreflightAndEncryptedEnqueueUnchanged() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let value = 0.056116920884138145
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let adapter = HealthStoreAdapter(timeZone: TimeZone(secondsFromGMT: 0)!)
        let energyType = try XCTUnwrap(HKObjectType.quantityType(forIdentifier: .activeEnergyBurned))
        let energy = HKQuantitySample(type: energyType, quantity: HKQuantity(unit: .kilocalorie(), doubleValue: value),
            start: start, end: start + 60)
        let workout = HKWorkout(activityType: .running, start: start, end: start + 60, duration: 60,
            totalEnergyBurned: HKQuantity(unit: .kilocalorie(), doubleValue: value),
            totalDistance: HKQuantity(unit: .meter(), doubleValue: value), metadata: nil)
        let energyRecord = try adapter.record(for: energy)
        let workoutRecord = try adapter.record(for: workout)
        guard case .workout(let mapped) = workoutRecord else { return XCTFail("expected workout") }
        // HKWorkout's synthetic initializer has no statistics; supply a synthetic heart-rate record too.
        let heartRateWorkoutID = UUID()
        let heartRateWorkout = HealthStoreRecord.workout(WorkoutRecord(uuid: heartRateWorkoutID, workoutType: mapped.workoutType,
            start: mapped.start, end: mapped.end, durationSec: mapped.durationSec, totalEnergyKcal: value,
            distanceM: value, averageHeartRate: value, maxHeartRate: 1e-7))
        let source = PayloadHealthStoreFake(records: [energyType.identifier: [energyRecord],
            HKObjectType.workoutType().identifier: [workoutRecord, heartRateWorkout]])
        let result = try await f.controller.collectWithProgress(groups: [.activity], healthStore: source, now: start)
        XCTAssertEqual(result.result, .queriedSelectedTypes(hasNewData: true))
        XCTAssertFalse(result.hasMorePages)
        _ = try await f.controller.outbox.synchronize(now: start)
        let pairing = try XCTUnwrap(f.controller.draft)
        let uploaded = await f.relay.uploadedEnvelopes
        let batches = try uploaded.map { raw in
            let plaintext = try RelayEnvelope.open(raw, pairing: pairing.cryptoPairing(), key: f.recipient)
            return try JSONDecoder().decode(IngestBatch.self, from: CanonicalJSON.encode(XCTUnwrap(plaintext["batch"])))
        }
        let energies = batches.flatMap(\.samples).filter { $0.metricType == "active_energy_kcal" }
        XCTAssertEqual(energies.count, 1)
        XCTAssertEqual(energies.first?.value?.bitPattern, value.bitPattern)
        let workouts = batches.flatMap(\.workouts)
        XCTAssertEqual(workouts.count, 2)
        XCTAssertTrue(workouts.allSatisfy { $0.totalEnergyKcal?.bitPattern == value.bitPattern && $0.distanceM?.bitPattern == value.bitPattern })
        XCTAssertEqual(workouts.first { $0.externalUUID == heartRateWorkoutID.uuidString }?.averageHeartRate?.bitPattern, value.bitPattern)
    }

    func testNewEnhancedTypePageCapAndPartialFailurePersistRemainingPages() async throws {
        for failOtherType in [false, true] {
            let now = Date()
            let f = try PersonalRelayFixture(now: now)

            _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: now + 600))
            try await f.controller.activateFamily()
            // First finish the core types, then enable a type with no prior anchor.
            _ = try await f.controller.collectWithProgress(groups: [.sleep], healthStore: PersonalHealthFake(), now: now)
            XCTAssertFalse(f.controller.backfillRemaining)
            let identifier = HKQuantityTypeIdentifier.respiratoryRate.rawValue
            let source = PayloadHealthStoreFake(records: [:])
            source.fullPageIdentifier = identifier
            source.failedIdentifier = failOtherType ? HKQuantityTypeIdentifier.activeEnergyBurned.rawValue : nil
            do {
                let outcome = try await f.controller.collectWithProgress(groups: [.activity, .optionalEnhanced], healthStore: source, now: now)
                XCTAssertFalse(failOtherType)
                XCTAssertTrue(outcome.hasMorePages)
            } catch {
                XCTAssertTrue(failOtherType)
                let failure = try XCTUnwrap(error as? RelayTypeCollectionFailure)
                XCTAssertEqual(failure.typeIdentifier, source.failedIdentifier)
                XCTAssertTrue(failure.hasMorePages)
            }
            XCTAssertEqual(source.limits[identifier], Array(repeating: 100, count: 10))
            XCTAssertTrue(f.controller.backfillRemaining)
            XCTAssertTrue(try f.reopen(now: now).backfillRemaining)
            // A subsequent failed pass with no full pages cannot erase the durable pending flag.
            source.fullPageIdentifier = nil
            source.failedIdentifier = HKQuantityTypeIdentifier.activeEnergyBurned.rawValue
            do { _ = try await f.controller.collectWithProgress(groups: [.activity], healthStore: source, now: now); XCTFail("must fail") }
            catch { XCTAssertTrue(error is RelayTypeCollectionFailure) }
            XCTAssertTrue(f.controller.backfillRemaining)
        }
    }

    func testEmptyUploadQueueWithOldA2DoesNotCompleteStepsOrShortcutWhenHistoryOrTypeFailed() async throws {
        for pendingHistory in [false, true] {
            let now = Date()
            let f = try PersonalRelayFixture(now: now)

            _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: now + 600))
            try await f.controller.activateFamily()
            let identifier = HKQuantityTypeIdentifier.activeEnergyBurned.rawValue
            let stamp = try RFC3339Timestamp("2026-11-24T08:00:00Z")
            let record = HealthStoreRecord.quantity(.init(uuid: UUID(), originalType: identifier,
                value: 1, unit: "kcal", start: stamp, end: stamp, sourceName: "SYNTHETIC", sourceDevice: nil))
            let source = PayloadHealthStoreFake(records: [identifier: [record]])
            let model = relayIssueModel(f, source: source, groups: [.activity])
            await model.syncNow()
            try await f.relay.commit(pairing: XCTUnwrap(f.controller.draft), receiptKey: f.receipt)
            await model.pollRelayReceipts(now: now + 61)
            XCTAssertGreaterThan(model.syncState.relayCommittedCount, 0)
            XCTAssertTrue(model.familyReadComplete)
            XCTAssertTrue(model.familySentComplete)
            XCTAssertTrue(model.familyReceivedComplete)
            source.records = [:]
            if pendingHistory {
                source.fullPageIdentifier = identifier
                source.deletionOnly = true
            } else {
                source.failedIdentifier = identifier
            }
            let message = await model.syncFromShortcut()
            XCTAssertEqual(model.syncState.relayPendingUpload, 0)
            XCTAssertEqual(model.syncState.localPendingCount, 0)
            XCTAssertFalse(model.familyReadComplete)
            XCTAssertFalse(model.familySentComplete)
            XCTAssertFalse(model.familyReceivedComplete)
            XCTAssertFalse(message.contains("已完成"), message)
            if pendingHistory {
                XCTAssertFalse(model.historicalBackfillPending)
                XCTAssertTrue(model.collectionPending)
                XCTAssertTrue(message.contains("还有数据待读取"), message)
            } else {
                let issue = try XCTUnwrap(model.syncState.relayLocalIssue)
                XCTAssertTrue(issue.contains("活动能量（数据编码校验失败）"), issue)
                XCTAssertFalse(issue.contains("invalidBatch"))
                XCTAssertFalse(issue.contains("SYNTHETIC"))
            }
        }
    }

    func testTypeFailureMessagesUseChineseNamesAndSanitizedErrorCategories() async throws {
        let cases: [(String, Error, String)] = [
            (HKQuantityTypeIdentifier.activeEnergyBurned.rawValue, PhoneOutboxError.invalidBatch, "活动能量（数据编码校验失败）"),
            (HKObjectType.workoutType().identifier, PhoneOutboxError.batchTooLarge, "体能训练（批次体积超限）"),
            (HKObjectType.workoutType().identifier, NSError(domain: "PRIVATE_PAYLOAD_SENTINEL", code: 1), "体能训练（读取或受保护存储不可用）")
        ]
        for (identifier, cause, expected) in cases {
            let f = try PersonalRelayFixture()

            try await f.activate()
            let source = PayloadHealthStoreFake(records: [:])
            source.failedIdentifier = identifier
            source.failure = cause
            let model = relayIssueModel(f, source: source, groups: [.activity])
            await model.syncNow()
            let issue = try XCTUnwrap(model.syncState.relayLocalIssue)
            XCTAssertTrue(issue.contains(expected), issue)
            XCTAssertFalse(issue.contains("PRIVATE_PAYLOAD_SENTINEL"))
            XCTAssertFalse(issue.contains(identifier))
            XCTAssertEqual(source.limits[identifier], [100])
        }
    }

    func testCoveredHistoricalWindowDoesNotResetOldPairingOrCollectAgain() async throws {
        let now = Date()
        let f = try PersonalRelayFixture(now: now - 200 * 86_400)

        try await f.activate()
        let type = HKCategoryTypeIdentifier.sleepAnalysis.rawValue
        try await f.controller.healthState.commit(typeIdentifier: type, anchor: HKQueryAnchor(fromValue: 42), snapshots: [])
        let source = HistoricalPagesFake(fullPages: 20)
        let reopened = try f.reopen(now: now)
        let cutoff = try XCTUnwrap(reopened.initialSyncCutoff)
        let result = try await reopened.startHistoricalBackfill(days: 30, now: now)
        XCTAssertEqual(result, .alreadyCovered(cutoff: cutoff))
        let model = relayIssueModel(f, source: source, controller: reopened)
        await model.startHistoricalBackfill(.days30)
        let anchor = try await reopened.healthState.anchor(for: type)
        XCTAssertEqual(anchor, HKQueryAnchor(fromValue: 42))
        XCTAssertEqual(source.queries, 0)
        XCTAssertFalse(reopened.backfillRemaining)
        XCTAssertTrue(model.historicalBackfillMessage?.contains("已覆盖") == true)
    }

    func testShorterWindowResumesExistingBackfillWithoutResettingProgress() async throws {
        let now = Date()
        let f = try PersonalRelayFixture(now: now)

        try await f.activate()
        let started = try await f.controller.startHistoricalBackfill(days: 120, now: now)
        XCTAssertEqual(started, .started(cutoff: now - 120 * 86_400))
        let source = HistoricalPagesFake(fullPages: 15)
        _ = try await f.controller.collectWithProgress(groups: [.sleep], healthStore: source, now: now)
        let resumed = try await f.controller.startHistoricalBackfill(days: 30, now: now)
        XCTAssertEqual(resumed, .resumedExisting(cutoff: started.cutoff))
        let anchor = try await f.controller.healthState.anchor(for: HKCategoryTypeIdentifier.sleepAnalysis.rawValue)
        XCTAssertEqual(anchor, HKQueryAnchor(fromValue: 10))
        let model = relayIssueModel(f, source: source)
        await model.startHistoricalBackfill(.days30)
        XCTAssertEqual(source.queries, 16)
        XCTAssertEqual(source.anchors[10], HKQueryAnchor(fromValue: 10))
        XCTAssertFalse(model.historicalBackfillPending)
    }

    func testFirstSyncPageCapPersistsRemainingPagesAcrossRestartAndClearsOnExhaustion() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let source = HistoricalPagesFake(fullPages: 11)
        let outcome = try await f.controller.collectWithProgress(groups: [.sleep], healthStore: source, now: Date())
        XCTAssertTrue(outcome.hasMorePages)
        XCTAssertTrue(f.controller.backfillRemaining)
        let reopened = try f.reopen(now: Date())
        XCTAssertTrue(reopened.backfillRemaining)
        let model = relayIssueModel(f, source: source, controller: reopened)
        XCTAssertFalse(model.historicalBackfillPending)
        XCTAssertTrue(model.collectionPending)
        XCTAssertNil(model.historicalBackfillStatusText)
        await model.syncNow()
        XCTAssertEqual(source.queries, 12)
        XCTAssertFalse(model.historicalBackfillPending)
    }

    func testFamilyShortcutKeepsSinglePassAndReportsRemainingHistoryIncludingDeletionOnlyPages() async throws {
        for (explicitBackfill, deletionOnly) in [(false, false), (false, true), (true, false), (true, true)] {
            let now = Date()
            let f = try PersonalRelayFixture(now: now)

            _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: now + 600))
            try await f.controller.activateFamily()
            if explicitBackfill { _ = try await f.controller.startHistoricalBackfill(days: 120, now: now) }
            let source = HistoricalPagesFake(fullPages: 100)
            source.deletionOnly = deletionOnly
            let model = relayIssueModel(f, source: source)
            XCTAssertTrue(model.isFamilyRelay)
            let message = await model.syncFromShortcut()
            XCTAssertEqual(source.queries, 1)
            XCTAssertEqual(model.historicalBackfillPending, explicitBackfill)
            XCTAssertTrue(model.collectionPending)
            XCTAssertTrue(message.contains(explicitBackfill ? "历史回补还有剩余分页" : "还有数据待读取"), message)
            XCTAssertFalse(message.contains("已完成"), message)
            let uploaded = await f.relay.uploadedEnvelopes
            XCTAssertEqual(uploaded.isEmpty, deletionOnly)
        }
    }

    func testSavedBackfillRequestRecoversFailedAnchorWriteAndClearsMessageInSameProcess() async throws {
        let security = HistoricalStateSecurityFailure()
        let f = try PersonalRelayFixture(healthStateSecurity: security)

        try await f.activate()
        let type = HKCategoryTypeIdentifier.sleepAnalysis.rawValue
        try await f.controller.healthState.commit(typeIdentifier: type, anchor: HKQueryAnchor(fromValue: 42), snapshots: [])
        let source = HistoricalPagesFake(fullPages: 0)
        let model = relayIssueModel(f, source: source)
        security.shouldFail = true
        await model.startHistoricalBackfill(.days120)
        XCTAssertTrue(f.controller.backfillRemaining)
        XCTAssertTrue(model.historicalBackfillPending)
        XCTAssertTrue(model.historicalBackfillMessage?.contains("请求已保存") == true)
        XCTAssertEqual(source.queries, 0)
        security.shouldFail = false
        await model.syncNow()
        XCTAssertNil(try XCTUnwrap(source.anchors.first))
        XCTAssertNil(model.historicalBackfillMessage)
        XCTAssertFalse(model.historicalBackfillPending)
    }

    func testReceiptOnlyPollingDoesNotPublishBackfillCollectionPhase() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        _ = try await f.controller.collect(groups: [.sleep], healthStore: PersonalHealthFake(), now: Date())
        _ = try await f.controller.startHistoricalBackfill(days: 120)
        let model = relayIssueModel(f, source: HistoricalPagesFake(fullPages: 100))
        await f.relay.observeRequests {
            await MainActor.run {
                XCTAssertTrue(model.syncOperationActive)
                XCTAssertFalse(model.isCollectingBackfill)
                XCTAssertFalse(model.historicalBackfillStatusText?.contains("正在分批") == true)
            }
        }
        await model.pollRelayReceipts()
        XCTAssertTrue(model.historicalBackfillPending)
        XCTAssertFalse(model.isCollectingBackfill)
        let requests = await f.relay.requestCount
        XCTAssertGreaterThan(requests, 0)
    }

    func testHistoricalBackfillReadsLegacyMetadataWithoutPendingFlag() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let f = try PersonalRelayFixture(now: now)

        struct LegacyMetadata: Encodable { let initialSyncCutoff: Date }
        let cutoff = now - 14 * 86_400
        try JSONEncoder().encode(LegacyMetadata(initialSyncCutoff: cutoff))
            .write(to: f.root.appendingPathComponent("personal-relay/personal-sync-metadata.json"))
        let reopened = try f.reopen(now: now)
        XCTAssertEqual(reopened.initialSyncCutoff, cutoff)
        XCTAssertFalse(reopened.backfillRemaining)
    }

    func testHistoricalBackfillRecoversCheckpointBeforeClearingAnchorsAndNeverNarrowsCutoff() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let writes = RelayBatchWriteFailure()
        let f = try PersonalRelayFixture(now: now, writeFailure: writes)

        try await f.activate()
        writes.fail(afterSuccessfulPublishes: 1)
        do { _ = try await f.controller.collect(groups: [.sleep], healthStore: PersonalHealthFake(), now: now); XCTFail("checkpoint publication must fail") }
        catch {}
        let pending = try await f.controller.outbox.checkpointedIDs()
        XCTAssertEqual(pending.count, 1)
        let checkpointBytes = try await f.controller.outbox.checkpoint(for: XCTUnwrap(pending.first))
        let checkpoint = try JSONDecoder().decode(HealthStateCheckpoint.self, from: XCTUnwrap(checkpointBytes))
        let snapshot = try XCTUnwrap(checkpoint.changes.first?.snapshots.first)
        // Simulate the crash boundary where only the outbox checkpoint is durable.
        try await f.controller.healthState.removeAll()

        let cutoff = try await f.controller.startHistoricalBackfill(days: 120, now: now).cutoff
        XCTAssertEqual(cutoff, now - 120 * 86_400)
        let remaining = try await f.controller.outbox.checkpointedIDs()
        let anchor = try await f.controller.healthState.anchor(for: snapshot.typeIdentifier)
        let saved = try await f.controller.healthState.snapshot(for: snapshot.uuid)
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertNil(anchor)
        XCTAssertEqual(saved, snapshot)
        let reopened = try f.reopen(now: now)
        XCTAssertEqual(reopened.initialSyncCutoff, cutoff)
        XCTAssertTrue(reopened.backfillRemaining)
        let shorter = try await reopened.startHistoricalBackfill(days: 30, now: now + 86_400)
        XCTAssertEqual(shorter, .resumedExisting(cutoff: cutoff))
        await f.controller.healthState.close() // The simulated pre-restart owner must release its connection.
        try await reopened.clear()
        XCTAssertFalse(reopened.backfillRemaining)
        XCTAssertFalse(try f.reopen(now: now).backfillRemaining)
    }

    func testHistoricalBackfillProgressPersistsUntilEveryPageHasBeenRead() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        _ = try await f.controller.startHistoricalBackfill(days: 120)
        let source = HistoricalPagesFake(fullPages: 11)
        let first = try await f.controller.collectWithProgress(groups: [.sleep], healthStore: source, now: Date())
        XCTAssertTrue(first.hasMorePages)
        XCTAssertTrue(try f.reopen(now: Date()).backfillRemaining)
        let second = try await f.controller.collectWithProgress(groups: [.sleep], healthStore: source, now: Date())
        XCTAssertEqual(second.result, .queriedSelectedTypes(hasNewData: true))
        XCTAssertFalse(second.hasMorePages)
        XCTAssertFalse(f.controller.backfillRemaining)
        XCTAssertFalse(try f.reopen(now: Date()).backfillRemaining)
    }

    func testHistoricalBackfillFinishesInterruptedAnchorResetBeforeReadingAfterRestart() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let f = try PersonalRelayFixture(now: now)

        try await f.activate()
        try await f.controller.collect(groups: [.sleep], healthStore: PersonalHealthFake(), now: now)
        struct InterruptedMetadata: Encodable {
            let initialSyncCutoff: Date
            let backfillRemaining = true
            let anchorResetPending = true
        }
        try JSONEncoder().encode(InterruptedMetadata(initialSyncCutoff: now - 120 * 86_400))
            .write(to: f.root.appendingPathComponent("personal-relay/personal-sync-metadata.json"))
        let reopened = try f.reopen(now: now)
        let source = HistoricalPagesFake(fullPages: 0)
        let outcome = try await reopened.collectWithProgress(groups: [.sleep], healthStore: source, now: now)
        XCTAssertNil(try XCTUnwrap(source.anchors.first))
        XCTAssertFalse(outcome.hasMorePages)
        XCTAssertFalse(try f.reopen(now: now).backfillRemaining)
        let metadata = try XCTUnwrap(JSONSerialization.jsonObject(with:
            Data(contentsOf: f.root.appendingPathComponent("personal-relay/personal-sync-metadata.json"))) as? [String: Any])
        XCTAssertEqual(metadata["anchorResetPending"] as? Bool, false)
    }

    func testHistoricalBackfillRejectsSyntheticAndUnavailableCredentialsBeforeResettingState() async throws {
        let synthetic = try PersonalRelayFixture(mode: .synthetic)
        try await synthetic.activate()
        do { _ = try await synthetic.controller.startHistoricalBackfill(days: 120); XCTFail("synthetic must be rejected") }
        catch { XCTAssertEqual(error as? PhoneOutboxError, .invalidPairing) }
        XCTAssertFalse(synthetic.controller.backfillRemaining)
        let f = try PersonalRelayFixture()

        try await f.activate()
        let oldCutoff = f.controller.initialSyncCutoff
        f.keys.refuseSignatureLoad = true
        do { _ = try await f.controller.startHistoricalBackfill(days: 120); XCTFail("locked credentials must be rejected") }
        catch {}
        XCTAssertEqual(f.controller.initialSyncCutoff, oldCutoff)
        XCTAssertFalse(f.controller.backfillRemaining)
    }

    func testHistoricalBackfillModelDrainsMultipleRoundsAndReturnsToIncremental() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let source = HistoricalPagesFake(fullPages: 11)
        let model = relayIssueModel(f, source: source)
        await model.startHistoricalBackfill(.days120)
        XCTAssertEqual(source.queries, 12)
        let uploaded = await f.relay.uploadedEnvelopes
        XCTAssertEqual(uploaded.count, 12)
        XCTAssertFalse(model.historicalBackfillPending)
        XCTAssertFalse(f.controller.backfillRemaining)
        XCTAssertEqual(model.historicalSyncCutoff, f.controller.initialSyncCutoff)
        XCTAssertNil(model.historicalBackfillMessage)
        XCTAssertFalse(model.isBusy)
        await model.syncNow()
        XCTAssertEqual(source.queries, 13)
    }

    func testHistoricalBackfillModelBoundsRoundsAndManualSyncResumesAfterRestart() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let source = HistoricalPagesFake(fullPages: 105)
        let model = relayIssueModel(f, source: source)
        await model.startHistoricalBackfill(.days90)
        XCTAssertEqual(source.queries, 80)
        XCTAssertTrue(model.historicalBackfillPending)
        let resumed = relayIssueModel(f, source: source)
        XCTAssertTrue(resumed.historicalBackfillPending)
        await resumed.syncOnForeground() // Automatic collection stays bounded to one pass.
        XCTAssertEqual(source.queries, 90)
        XCTAssertTrue(resumed.historicalBackfillPending)
        await resumed.syncNow()
        XCTAssertEqual(source.queries, 106)
        XCTAssertFalse(resumed.historicalBackfillPending)
    }

    func testHistoricalBackfillModelStopsAtQueueWatermarkAndShortcutReportsUploadFailure() async throws {
        let f = try PersonalRelayFixture()

        _ = try await f.controller.prepareFamily(invitation: f.familyInvitation(expiresAt: Date() + 600))
        try await f.controller.activateFamily()
        let source = HistoricalPagesFake(fullPages: 500)
        // Seed the durable queue just below the safe collection watermark.
        try await seedRelayQueue(f, to: 395)
        let model = relayIssueModel(f, source: source)
        await model.startHistoricalBackfill(.days120)
        XCTAssertEqual(source.queries, 10)
        XCTAssertEqual(model.syncState.localPendingCount, 405)
        XCTAssertTrue(model.historicalBackfillPending)
        let resumed = relayIssueModel(f, source: source, controller: try f.reopen(now: Date()))
        XCTAssertNil(resumed.familyCollectionResult)
        await f.relay.observeRequests {
            await MainActor.run {
                XCTAssertFalse(resumed.isCollectingBackfill)
                XCTAssertFalse(resumed.isCollectingRelay)
                XCTAssertEqual(resumed.familyReadStatusText, "历史待继续")
                XCTAssertFalse(resumed.historicalBackfillStatusText?.contains("正在分批") == true)
            }
        }
        await f.relay.failNextUpload()
        let message = await resumed.syncFromShortcut()
        XCTAssertTrue(message.contains("重试失败项"), message)
        XCTAssertTrue(message.contains("等待 Mac"), message)
        XCTAssertEqual(source.queries, 10)
        XCTAssertTrue(resumed.historicalBackfillPending)
    }

    func testHistoricalBackfillModelPauseAndBusyGuardsStopFurtherRounds() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let source = HistoricalPagesFake(fullPages: 100)
        let model = relayIssueModel(f, source: source)
        var checkedBusy = false
        source.beforeQuery = {
            if !checkedBusy {
                checkedBusy = true
                XCTAssertTrue(model.syncOperationActive)
                XCTAssertTrue(model.isCollectingBackfill)
                XCTAssertTrue(model.isCollectingRelay)
                XCTAssertEqual(model.familyReadStatusText, "正在读取")
                await model.syncNow()
                await model.startHistoricalBackfill(.days30)
                model.setPaused(true)
            }
        }
        await model.startHistoricalBackfill(.days120)
        XCTAssertEqual(source.queries, 1, "pausing during a query stops before the next page")
        XCTAssertTrue(model.syncState.isPaused)
        XCTAssertTrue(model.historicalBackfillPending)
        let uploaded = await f.relay.uploadedEnvelopes
        XCTAssertTrue(uploaded.isEmpty)
        XCTAssertFalse(model.isBusy)
    }

    func testHistoricalBackfillModelStopsOnUploadFailureAndResumesOnManualSync() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let source = HistoricalPagesFake(fullPages: 11)
        let model = relayIssueModel(f, source: source)
        await f.relay.failNextUpload()
        await model.startHistoricalBackfill(.days120)
        XCTAssertEqual(source.queries, 10)
        XCTAssertTrue(model.historicalBackfillPending)
        XCTAssertEqual(model.syncState.errorCategory, .network)
        await model.syncNow()
        XCTAssertEqual(source.queries, 12)
        XCTAssertFalse(model.historicalBackfillPending)
        XCTAssertNil(model.syncState.errorCategory)
    }

    func testHistoricalBackfillModelManualRetryRecoversLocalReadFailure() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let source = HistoricalPagesFake(fullPages: 11)
        source.queryError = PhoneOutboxError.storageUnavailable
        let model = relayIssueModel(f, source: source)
        await model.startHistoricalBackfill(.days120)
        XCTAssertNotNil(model.syncState.relayLocalIssue)
        XCTAssertTrue(model.historicalBackfillPending)
        source.queryError = nil
        await model.syncNow()
        XCTAssertGreaterThan(source.queries, 1)
        XCTAssertNil(model.syncState.relayLocalIssue)
        await model.syncNow()
        XCTAssertFalse(model.historicalBackfillPending)
    }

    func testHistoricalBackfillModelRequiresActiveAuthorizedUnpausedProtectedPersonalRelay() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let cutoff = f.controller.initialSyncCutoff
        for restriction in ["unpaired", "authorization", "paused", "removal", "protected", "unavailable"] {
            let source = HistoricalPagesFake(fullPages: 1)
            let model = relayIssueModel(f, source: source, paired: restriction != "unpaired",
                authorizationStates: restriction == "authorization" ? [:] : [.sleep: .requested],
                pendingRemoval: { restriction == "removal" },
                protectedDataAvailable: { restriction != "protected" }, isAvailable: restriction != "unavailable")
            if restriction == "paused" { model.setPaused(true) }
            await model.startHistoricalBackfill(.days120)
            XCTAssertEqual(source.queries, 0, restriction)
            XCTAssertEqual(f.controller.initialSyncCutoff, cutoff, restriction)
            XCTAssertFalse(f.controller.backfillRemaining, restriction)
        }
        for scenario in ["status", "relay-queued"] {
            let model = AppModel.uiTest(stateName: scenario)
            await model.startHistoricalBackfill(.days120)
            XCTAssertNil(model.historicalSyncCutoff)
            XCTAssertFalse(model.historicalBackfillPending)
        }
    }

    func testHistoricalBackfillModelRestoresPendingStateAndClearsItWithLocalDeletion() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let cutoff = try await f.controller.startHistoricalBackfill(days: 120).cutoff
        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let model = try self.trackedModel(AppModel.buildProduction(root: f.root, personalRelay: f.controller,
            healthStore: PersonalHealthFake(), selectionStore: HealthSelectionStore(userDefaults: defaults), defaults: defaults))
        XCTAssertEqual(model.historicalSyncCutoff, cutoff)
        XCTAssertTrue(model.historicalBackfillPending)
        await model.removeLocalData(.deleteLocal)
        XCTAssertNil(model.historicalSyncCutoff)
        XCTAssertFalse(model.historicalBackfillPending)
        XCTAssertNil(model.historicalBackfillMessage)
        XCTAssertFalse(f.controller.backfillRemaining)
    }

    func testOneScanFamilyDraftPersistsAnalysisKeyAndFullResponseAcrossRestart() async throws {
        let now = Date()
        let f = try PersonalRelayFixture(now: now)
        let invite = try f.combinedInvitation(expiresAt: now + 600)
        let scope = DailyScope(groups: ["sleep", "heart"], days: 14, briefs: false, hideScores: true)
        XCTAssertEqual(try PhoneMacInvitationKind.identify(invite), .family)
        let response = try await f.controller.prepareFamily(invitation: invite, dailyScope: scope)
        XCTAssertEqual(f.keys.count, 3)
        XCTAssertFalse(f.controller.isActive)
        let reopened = try f.reopen(now: now + 10)
        XCTAssertEqual(try reopened.pendingFamilyResponse(), response)
        let repeated = try await reopened.prepareFamily(invitation: invite, dailyScope: scope)
        XCTAssertEqual(repeated, response)
        try await reopened.activateFamily()
        let enrollment = try await reopened.outbox.dailyEnrollment()
        XCTAssertEqual(enrollment, .pendingFamily(scope))
        XCTAssertEqual(f.keys.count, 3)
        try await reopened.outbox.removeDailyAccess()
        XCTAssertEqual(f.keys.count, 2)
        let active = try await reopened.outbox.activePairing()
        XCTAssertNotNil(active)
    }

    func testOneScanAnalysisTransferFailureDoesNotBlockActivationAndRetriesAfterRestart() async throws {
        let f = try PersonalRelayFixture(beforePublishing: { path in
            if path.deletingLastPathComponent().lastPathComponent == "relay-outbox.daily" {
                throw PhoneOutboxError.storageUnavailable
            }
        })
        let invite = try f.combinedInvitation(expiresAt: Date() + 600)
        let scope = try XCTUnwrap(PhoneFamilyInvite(text: invite).dailyScope)
        _ = try await f.controller.prepareFamily(invitation: invite, dailyScope: scope)
        try await f.controller.activateFamily()
        XCTAssertTrue(f.controller.isActive)
        XCTAssertNotNil(f.controller.dailySetupIssue)
        let active = try await f.controller.outbox.activePairing()
        XCTAssertEqual(active, f.controller.draft)
        XCTAssertEqual(f.keys.count, 3)
        let reopened = try f.reopen(now: Date() + 10)
        try await reopened.resumeFamilyDailyAccess()
        XCTAssertNil(reopened.dailySetupIssue)
        let enrollment = try await reopened.outbox.dailyEnrollment()
        XCTAssertEqual(enrollment, .pendingFamily(scope))
        try await reopened.removeDailyAccess()
        XCTAssertEqual(f.keys.count, 2)
    }

    func testOneScanInterruptedDisconnectCanReopenRebindAndDiscardCandidate() async throws {
        let f = try PersonalRelayFixture(beforePublishing: { path in
            if path.deletingLastPathComponent().lastPathComponent == "relay-outbox.daily" {
                throw PhoneOutboxError.storageUnavailable
            }
        })
        let firstInvite = try f.combinedInvitation(expiresAt: Date() + 600)
        let scope = try XCTUnwrap(PhoneFamilyInvite(text: firstInvite).dailyScope)
        _ = try await f.controller.prepareFamily(invitation: firstInvite, dailyScope: scope)
        try await f.controller.activateFamily()
        let owner = try XCTUnwrap(f.controller.draft)
        // Terminate between durable disconnect and controller-side candidate cleanup.
        try await f.controller.outbox.disconnect()
        let reopened = try f.reopen(now: Date() + 10)
        XCTAssertFalse(reopened.isActive)
        var next = try CanonicalJSON.object(Data(f.combinedInvitation(expiresAt: Date() + 600).utf8))
        next["member_id"] = owner.family!.memberID
        next["device_id"] = owner.deviceID
        let text = String(decoding: try CanonicalJSON.encode(next), as: UTF8.self)
        let response = try await reopened.prepareFamily(invitation: text, dailyScope: scope)
        XCTAssertEqual(try reopened.pendingFamilyResponse(), response)
        XCTAssertEqual(f.keys.count, 4)
        try await reopened.discardFamilyDraft()
        XCTAssertEqual(f.keys.count, 1, "only the retained inactive owner's signing key remains")
        XCTAssertEqual(reopened.draft, owner)
    }

    func testOneScanDailyReadDuringUploadKeepsLocalStateInsteadOfOffline() async throws {
        for combined in [false, true] {
            let f = try PersonalRelayFixture()
            let text = try combined ? f.combinedInvitation(expiresAt: Date() + 600) : f.familyInvitation(expiresAt: Date() + 600)
            let scope = try PhoneFamilyInvite(text: text).dailyScope
            _ = try await f.controller.prepareFamily(invitation: text, dailyScope: scope)
            try await f.controller.activateFamily()
            let source = PersonalHealthFake()
            try await f.controller.collect(groups: [.sleep], healthStore: source, now: Date())
            let model = relayIssueModel(f, source: source)
            let entered = expectation(description: "upload is awaiting Relay")
            let gate = RelayReadGate()
            await f.relay.observeRequests { entered.fulfill(); await gate.wait() }
            let upload = Task { try await f.controller.outbox.synchronize() }
            await fulfillment(of: [entered], timeout: 3)
            let view = await model.readDailyRemote(date: "2026-12-15", hideScores: false, refresh: false)
            await gate.open()
            _ = try await upload.value
            XCTAssertEqual(view.state, combined ? "waiting" : "unavailable")
            XCTAssertNil(f.controller.dailySetupIssue)
        }
    }

    func testOneScanCancelAndActiveScanPreserveEstablishedPairing() async throws {
        let f = try PersonalRelayFixture()
        let invite = try f.combinedInvitation(expiresAt: Date() + 600)
        let scope = try XCTUnwrap(PhoneFamilyInvite(text: invite).dailyScope)
        _ = try await f.controller.prepareFamily(invitation: invite, dailyScope: scope)
        try await f.controller.discardFamilyDraft()
        XCTAssertEqual(f.keys.count, 0)
        _ = try await f.controller.prepareFamily(invitation: invite, dailyScope: scope)
        try await f.controller.activateFamily()
        let owner = try await f.controller.outbox.activePairing()
        let keyCount = f.keys.count
        do {
            _ = try await f.controller.prepareFamily(invitation: f.combinedInvitation(expiresAt: Date() + 600), dailyScope: scope)
            XCTFail("active pairing was replaced")
        } catch PhoneOutboxError.familyRebindRequiresDisconnect {}
        let retained = try await f.controller.outbox.activePairing()
        XCTAssertEqual(retained, owner)
        XCTAssertEqual(f.keys.count, keyCount)
        let stillEnrolled = try await f.controller.outbox.dailyEnrollment()
        XCTAssertEqual(stillEnrolled, .pendingFamily(scope))
    }

    func testFamilyMailboxResumesWithSameEncryptedResponseAndAutoUploadsAfterSignedConfirmation() async throws {
        let now = Date()
        let mailbox = FamilyMailboxTestRelay()
        let f = try PersonalRelayFixture(now: now, mailbox: mailbox)

        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let selection = HealthSelectionStore(userDefaults: defaults)
        let source = PersonalHealthFake()
        let initial = try self.trackedModel(AppModel.buildProduction(root: f.root, personalRelay: f.controller, healthStore: source,
                                                  selectionStore: selection, defaults: defaults))
        let started = await initial.startRelaySetup(mode: .personal, familyOnboarding: true)
        XCTAssertTrue(started)
        XCTAssertEqual(initial.selectedGroups, HealthDataGroup.coreGroups)
        XCTAssertTrue(initial.updateSelection([.sleep]))
        await initial.requestAuthorization()

        await initial.prepareFamilyPairing(invitation: try mailbox.invitation(f.familyInvitation(expiresAt: now + 600)))
        let id = try XCTUnwrap(initial.familyMailboxID)
        let response = try XCTUnwrap(initial.familyResponse)
        let pairing = try XCTUnwrap(f.controller.draft)
        let firstMonitor = Task { await initial.monitorFamilyMailbox(id: id, pollInterval: .milliseconds(15)) }
        defer { firstMonitor.cancel() }
        await waitForMailboxState(.waiting, in: initial)
        let submissions = mailbox.submissions
        let submission = try XCTUnwrap(submissions.first)
        let binding = try XCTUnwrap(pairing.family?.mailbox)
        let sealed = try ChaChaPoly.SealedBox(combined: RelayEnvelope.unbase64(submission.sealedResponse))
        let plaintext = try ChaChaPoly.open(sealed, using: SymmetricKey(data: binding.deriveKeys().aeadKey),
                                            authenticating: binding.authenticatedData(pairing: pairing))
        XCTAssertEqual(plaintext, Data(response.json.utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.mailboxSubmissionURL.path))
        XCTAssertFalse(initial.syncState.isPaired)
        XCTAssertEqual(source.queries, 0)
        firstMonitor.cancel()
        let stopped = await firstMonitor.value
        XCTAssertFalse(stopped)

        let reopened = try f.reopen(now: now, mailbox: mailbox)
        let resumed = try self.trackedModel(AppModel.buildProduction(root: f.root, personalRelay: reopened, healthStore: source,
                                                  selectionStore: selection, defaults: defaults))
        XCTAssertTrue(resumed.isFamilyOnboarding)
        XCTAssertEqual(resumed.familyResponse, response)
        XCTAssertEqual(resumed.familyMailboxID, id)
        mailbox.completion = .invalidSignature
        let monitorFinished = expectation(description: "signed confirmation activates the phone and completes its first sync")
        let resumedMonitor = Task {
            let paired = await resumed.monitorFamilyMailbox(id: id, pollInterval: .milliseconds(15))
            monitorFinished.fulfill()
            return paired
        }
        defer { resumedMonitor.cancel() }
        await waitForMailboxState(.unavailable, in: resumed)
        XCTAssertFalse(resumed.syncState.isPaired)
        XCTAssertEqual(source.queries, 0)
        XCTAssertEqual(mailbox.submissions, [submission, submission])

        mailbox.completion = .verified
        await fulfillment(of: [monitorFinished], timeout: 3)
        resumedMonitor.cancel()
        let automaticallyPaired = await resumedMonitor.value
        XCTAssertTrue(automaticallyPaired)
        XCTAssertTrue(resumed.isOnboardingComplete)
        XCTAssertNil(resumed.familyResponse)
        XCTAssertNil(resumed.familyMailboxState)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.mailboxSubmissionURL.path))
        XCTAssertGreaterThan(source.queries, 0)
        let uploaded = await f.relay.uploadedEnvelopes
        XCTAssertFalse(uploaded.isEmpty)
        XCTAssertGreaterThan(resumed.syncState.relayAwaitingMac, 0)
        XCTAssertEqual(resumed.syncState.relayCommittedCount, 0)
    }

    func testFamilyMailboxOfflineFallbackManualActivationAndDraftCleanup() async throws {
        let now = Date()
        let mailbox = FamilyMailboxTestRelay()
        mailbox.isOffline = true
        let f = try PersonalRelayFixture(now: now, mailbox: mailbox)

        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let model = try self.trackedModel(AppModel.buildProduction(root: f.root, personalRelay: f.controller, healthStore: PersonalHealthFake(),
                                                  selectionStore: HealthSelectionStore(userDefaults: defaults), defaults: defaults))

        func prepareDraft() async throws -> Task<Bool, Never> {
            if !model.isRelayMode {
                let started = await model.startRelaySetup(mode: .personal, familyOnboarding: true)
                XCTAssertTrue(started)
                XCTAssertTrue(model.updateSelection([.sleep]))
                await model.requestAuthorization()
            }
            await model.prepareFamilyPairing(invitation: try mailbox.invitation(f.familyInvitation(expiresAt: now + 600)))
            let id = try XCTUnwrap(model.familyMailboxID)
            let task = Task { await model.monitorFamilyMailbox(id: id, pollInterval: .milliseconds(15)) }
            await waitForMailboxState(.unavailable, in: model)
            let response = try XCTUnwrap(model.familyResponse)
            XCTAssertEqual(response.confirmationCode.count, 6)
            XCTAssertFalse(response.json.isEmpty)
            XCTAssertTrue(FileManager.default.fileExists(atPath: f.mailboxSubmissionURL.path))
            return task
        }

        let discardedMonitor = try await prepareDraft()
        let discarded = await model.discardFamilyDraft()
        XCTAssertTrue(discarded)
        let pairedAfterDiscard = await discardedMonitor.value
        XCTAssertFalse(pairedAfterDiscard)
        XCTAssertFalse(model.hasPendingFamilyDraft)
        XCTAssertNil(model.familyResponse)
        XCTAssertNil(model.familyMailboxState)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.mailboxSubmissionURL.path))

        let resetMonitor = try await prepareDraft()
        let staged = f.mailboxSubmissionURL.deletingLastPathComponent().appendingPathComponent(".relay-stage-\(UUID())")
        try Data("interrupted ciphertext fixture".utf8).write(to: staged)
        await model.removeLocalData(.deleteLocal)
        let pairedAfterReset = await resetMonitor.value
        XCTAssertFalse(pairedAfterReset)
        XCTAssertFalse(model.isFamilyOnboarding)
        XCTAssertNil(model.familyMailboxID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.mailboxSubmissionURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))

        let manualMonitor = try await prepareDraft()
        let manuallyPaired = await model.activateFamilyPairing()
        XCTAssertTrue(manuallyPaired)
        let pairedByMailbox = await manualMonitor.value
        XCTAssertFalse(pairedByMailbox)
        XCTAssertTrue(model.isOnboardingComplete)
        XCTAssertGreaterThan(model.syncState.relayAwaitingMac, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.mailboxSubmissionURL.path))
    }

    private func waitForMailboxState(_ state: FamilyMailboxState, in model: AppModel) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while model.familyMailboxState != state && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.familyMailboxState, state)
    }

    func testLegacyPersonalResultsPairingKeepsAuthorizationAndUploadsCoreOnly() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-25T00:00:00Z"))
        let f = try PersonalRelayFixture(now: now, withResults: true)

        try await f.activate()
        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let selection = HealthSelectionStore(userDefaults: defaults)
        try selection.saveSelectedGroups([.activity, .optionalEnhanced])
        let source = PersonalHealthFake()
        let model = try self.trackedModel(AppModel.buildProduction(root: f.root, personalRelay: f.controller,
            healthStore: source, selectionStore: selection, defaults: defaults))

        XCTAssertTrue(model.syncState.isPaired)
        XCTAssertTrue(model.canViewResults)
        XCTAssertFalse(model.supportsOptionalEnhancedRead)
        let enabled = await model.setOptionalEnhancedEnabled(true)
        XCTAssertFalse(enabled)
        XCTAssertEqual(source.authorizationCalls, 0)
        await model.requestAuthorization()
        XCTAssertEqual(source.requestedReadTypes, Set<HKObjectType>(HealthDataCatalog.readTypes(for: .activity)))
        let wristAnchor = try await f.controller.healthState.anchor(for: HKQuantityTypeIdentifier.appleSleepingWristTemperature.rawValue)
        XCTAssertNil(wristAnchor)
        let pairing = try XCTUnwrap(f.controller.draft)
        let envelopes = await f.relay.uploadedEnvelopes
        let samples = try envelopes.flatMap { envelope in
            let opened = try RelayEnvelope.open(envelope, pairing: pairing.cryptoPairing(), key: f.recipient)
            return try JSONDecoder().decode(IngestBatch.self, from: CanonicalJSON.encode(XCTUnwrap(opened["batch"]))).samples
        }
        XCTAssertEqual(samples.map(\.metricType), ["steps"])
    }

    func testOnlyActiveFamilyPairingCanAuthorizeAndUploadEnhancedSamples() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-25T00:00:00Z"))
        let f = try PersonalRelayFixture(now: now)

        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let selection = HealthSelectionStore(userDefaults: defaults)
        let source = PersonalHealthFake()
        source.wristTemperatures = [0.2, 36.25, -1.5, 50.0]
        let model = try self.trackedModel(AppModel.buildProduction(root: f.root, personalRelay: f.controller,
            healthStore: source, selectionStore: selection, defaults: defaults))
        let started = await model.startRelaySetup(mode: .personal, familyOnboarding: true)
        XCTAssertTrue(started)
        XCTAssertTrue(model.updateSelection([.sleep]))
        await model.requestAuthorization()
        await model.prepareFamilyPairing(invitation: try f.familyInvitation(expiresAt: now + 600))
        XCTAssertTrue(model.isFamilyRelay)
        XCTAssertFalse(model.supportsOptionalEnhancedRead)
        let enabledWhilePending = await model.setOptionalEnhancedEnabled(true)
        XCTAssertFalse(enabledWhilePending)
        XCTAssertEqual(source.authorizationCalls, 1)

        let paired = await model.activateFamilyPairing()
        XCTAssertTrue(paired)
        XCTAssertTrue(model.supportsOptionalEnhancedRead)
        let coreUploads = await f.relay.uploadedEnvelopes.count
        XCTAssertGreaterThan(coreUploads, 0)
        source.denyAuthorization = true
        let failed = await model.setOptionalEnhancedEnabled(true)
        XCTAssertFalse(failed)
        XCTAssertTrue(model.hasRequestedAllSelectedGroups)
        XCTAssertEqual(model.selectedGroups, [.sleep])

        source.denyAuthorization = false
        let enabled = await model.setOptionalEnhancedEnabled(true)
        XCTAssertTrue(enabled)
        XCTAssertEqual(source.requestedReadTypes, Set<HKObjectType>(HealthDataCatalog.optionalEnhancedReadTypes))
        XCTAssertEqual(selection.selectedGroups(), [.sleep, .optionalEnhanced])
        XCTAssertEqual(model.syncState.authorizationStates[.sleep], .requested)
        XCTAssertEqual(model.syncState.authorizationStates[.optionalEnhanced], .requested)
        await model.syncNow()

        let pairing = try XCTUnwrap(f.controller.draft)
        let envelopes = await f.relay.uploadedEnvelopes.dropFirst(coreUploads)
        let opened = try RelayEnvelope.open(XCTUnwrap(envelopes.first), pairing: pairing.cryptoPairing(), key: f.recipient)
        let batch = try JSONDecoder().decode(IngestBatch.self, from: CanonicalJSON.encode(XCTUnwrap(opened["batch"])))
        XCTAssertEqual(batch.samples.count, 1)
        let wrist = try XCTUnwrap(batch.samples.first)
        XCTAssertEqual(wrist.metricType, "wrist_temperature_delta_c")
        XCTAssertEqual(wrist.unit, "degC")
        XCTAssertEqual(wrist.value, 36.25)

        let disabled = await model.setOptionalEnhancedEnabled(false)
        XCTAssertTrue(disabled)
        XCTAssertEqual(selection.selectedGroups(), [.sleep])
        XCTAssertEqual(source.authorizationCalls, 3)
    }

    func testFamilyPendingPairingResumesAndShortcutUsesTheSameSyncGate() async throws {
        let now = ISO8601DateFormatter().date(from: "2026-11-25T00:00:00Z")!
        let f = try PersonalRelayFixture(now: now)

        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let selection = HealthSelectionStore(userDefaults: defaults)
        let source = PersonalHealthFake()
        let model = try self.trackedModel(AppModel.buildProduction(root: f.root, personalRelay: f.controller,
            healthStore: source, selectionStore: selection, defaults: defaults))
        let started = await model.startRelaySetup(mode: .personal)
        XCTAssertTrue(started)
        XCTAssertTrue(model.updateSelection([.sleep]))
        await model.requestAuthorization()

        let secret = Data(repeating: 0x61, count: 32)
        let text = try f.familyInvitation(expiresAt: now + 600, secret: secret)
        await model.prepareFamilyPairing(invitation: text)
        let response = try XCTUnwrap(model.familyResponse)
        XCTAssertTrue(model.isFamilyRelay)
        XCTAssertFalse(model.syncState.isPaired)
        XCTAssertEqual(f.keys.saveCount, 2)
        XCTAssertNil(response.json.range(of: RelayEnvelope.base64(secret)))
        let draftURL = f.root.appendingPathComponent("personal-relay/relay-setup.json")
        XCTAssertNil(try Data(contentsOf: draftURL).range(of: Data(RelayEnvelope.base64(secret).utf8)))
        let reopened = try self.trackedController(RelayPhoneController(root: f.root, mode: .personal, keys: f.keys, now: { now }))
        XCTAssertEqual(try reopened.pendingFamilyResponse(), response)
        let beforeConfirmation = await f.relay.requestCount
        XCTAssertEqual(beforeConfirmation, 0)

        let paired = await model.activateFamilyPairing()
        XCTAssertTrue(paired)
        XCTAssertFalse(model.canViewResults)
        XCTAssertGreaterThan(model.syncState.relayAwaitingMac, 0)
        XCTAssertEqual(model.syncState.relayCommittedCount, 0)
        let pairing = try XCTUnwrap(f.controller.draft)
        try await f.relay.commit(pairing: pairing, receiptKey: f.receipt)
        await model.pollRelayReceipts(now: Date() + 61)
        XCTAssertGreaterThan(model.syncState.relayCommittedCount, 0)
        XCTAssertEqual(model.syncState.localPendingCount, 0)

        var protectedDataAvailable = false
        let lockedHost = ProtectedAppHost(stateName: nil, build: { model }, dataAvailable: { protectedDataAvailable })
        let locked = await lockedHost.syncFromShortcut()
        XCTAssertEqual(locked, "受保护数据暂不可用，请解锁手机后重试同步。")
        let unexpectedResume = expectation(description: "unlock must not replay the shortcut")
        unexpectedResume.isInverted = true
        source.beforeQuery = { unexpectedResume.fulfill() }
        protectedDataAvailable = true
        NotificationCenter.default.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        await fulfillment(of: [unexpectedResume], timeout: 0.2)
        lockedHost.setRelayForegroundActive(true)
        let beganReading = expectation(description: "manual synchronizer reached HealthKit")
        let gate = RelayReadGate()
        source.beforeQuery = { beganReading.fulfill(); await gate.wait() }
        let manual = Task { await model.syncNow() }
        await fulfillment(of: [beganReading], timeout: 2)
        let queries = source.queries
        let busy = await model.syncFromShortcut()
        XCTAssertTrue(busy.contains("正在执行其他操作"))
        XCTAssertEqual(source.queries, queries)
        source.beforeQuery = nil
        await gate.open()
        await manual.value
        let completed = await model.syncFromShortcut()
        XCTAssertEqual(completed, "已完成同步检查，暂无可见新数据（若首次使用请确认已在系统设置开启健康读取权限）。")
    }

    func testDisconnectedFamilyModelReopensSameDeviceDraftAndResumesA1Batch() async throws {
        let now = Date() - 10
        let f = try PersonalRelayFixture(now: now)

        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let selection = HealthSelectionStore(userDefaults: defaults)
        let source = PersonalHealthFake()
        func model(_ controller: RelayPhoneController) throws -> AppModel {
            try self.trackedModel(AppModel.buildProduction(root: f.root, personalRelay: controller, healthStore: source,
                                         selectionStore: selection, defaults: defaults))
        }
        let initial = try model(f.controller)
        let started = await initial.startRelaySetup(mode: .personal)
        XCTAssertTrue(started)
        XCTAssertTrue(initial.updateSelection([.sleep]))
        await initial.requestAuthorization()
        await initial.prepareFamilyPairing(invitation: try f.familyInvitation(expiresAt: now + 600))
        let paired = await initial.activateFamilyPairing()
        XCTAssertTrue(paired)
        XCTAssertEqual(initial.syncState.relayAwaitingMac, 1)
        let original = try XCTUnwrap(f.controller.draft)
        let family = try XCTUnwrap(original.family)
        let cutoff = f.controller.initialSyncCutoff
        let sleep = HKCategoryTypeIdentifier.sleepAnalysis.rawValue
        let before = try await f.controller.healthState.anchor(for: sleep)
        XCTAssertNotNil(before)
        await initial.removeLocalData(.disconnect)
        XCTAssertFalse(initial.syncState.isPaired)
        XCTAssertTrue(initial.hasRetainedPersonalOwner)
        XCTAssertEqual(initial.syncState.localPendingCount, 1)
        XCTAssertThrowsError(try f.keys.load(warehouseID: original.warehouseID, purpose: .upload, keyID: original.uploadKeyID))

        let reopened = try f.reopen(now: now + 1)
        let disconnected = try model(reopened)
        await disconnected.prepareFamilyPairing(invitation: try f.familyInvitation(expiresAt: now + 601, memberID: family.memberID))
        XCTAssertTrue(disconnected.pairingValidationMessage?.contains("仓库、设备") == true)
        XCTAssertNil(disconnected.familyResponse)
        let retained = try await reopened.outbox.snapshot()
        XCTAssertEqual(retained.awaitingMac, 1)
        let replacement = try f.familyInvitation(expiresAt: now + 601, memberID: family.memberID, deviceID: original.deviceID)
        await disconnected.prepareFamilyPairing(invitation: replacement)
        let response = try XCTUnwrap(disconnected.familyResponse)
        let prepared = try XCTUnwrap(reopened.draft)
        XCTAssertEqual(prepared.deviceID, original.deviceID)
        XCTAssertNotEqual(prepared.epoch, original.epoch)
        XCTAssertNotEqual(prepared.deviceSigningKeyID, original.deviceSigningKeyID)
        XCTAssertNotEqual(prepared.uploadKeyID, original.uploadKeyID)

        let restarted = try f.reopen(now: now + 2)
        let resumed = try model(restarted)
        XCTAssertEqual(resumed.familyResponse, response)
        let reactivated = await resumed.activateFamilyPairing()
        XCTAssertTrue(reactivated)
        XCTAssertEqual(resumed.syncState.relayAwaitingMac, 1)
        XCTAssertEqual(restarted.initialSyncCutoff, cutoff)
        let after = try await restarted.healthState.anchor(for: sleep)
        XCTAssertEqual(after, before)
        let uploads = await f.relay.uploadedEnvelopes
        XCTAssertEqual(uploads.count, 2)
        let first = try RelayEnvelope.open(XCTUnwrap(uploads.first), pairing: original.cryptoPairing(), key: f.recipient)
        let second = try RelayEnvelope.open(XCTUnwrap(uploads.last), pairing: prepared.cryptoPairing(), key: f.recipient)
        XCTAssertEqual(first["batch_id"] as? String, second["batch_id"] as? String)
        XCTAssertEqual(try CanonicalJSON.encode(XCTUnwrap(first["batch"])), try CanonicalJSON.encode(XCTUnwrap(second["batch"])))
        try await f.relay.commit(pairing: prepared, receiptKey: f.receipt)
        await resumed.pollRelayReceipts(now: Date() + 63)
        XCTAssertEqual(resumed.syncState.relayCommittedCount, 1)
        XCTAssertEqual(resumed.syncState.localPendingCount, 0)
    }

    func testLegacyPersonalPhoneDrainsA2AndActivatesFamilyWithPersistentHealthCheckpoint() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-25T00:00:00Z"))
        let f = try PersonalRelayFixture(now: now, withResults: true)

        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let selection = HealthSelectionStore(userDefaults: defaults)
        let source = PersonalHealthFake()
        func model(_ controller: RelayPhoneController) throws -> AppModel {
            try self.trackedModel(AppModel.buildProduction(root: f.root, personalRelay: controller, healthStore: source,
                                         selectionStore: selection, defaults: defaults))
        }

        let initial = try model(f.controller)
        let setup = await initial.startRelaySetup(mode: .personal)
        XCTAssertTrue(setup)
        XCTAssertTrue(initial.updateSelection([.activity]))
        await initial.requestAuthorization()
        initial.previewRelayPairing(offerText: f.offerText)
        await initial.prepareRelayPairing(offerText: f.offerText, fingerprintVerified: true)
        let uploadKey = Data(repeating: 0x45, count: 32)
        let paired = await initial.activateRelayPairing(uploadKey: RelayEnvelope.base64(uploadKey), locallyVerified: true)
        XCTAssertTrue(paired)
        let old = try XCTUnwrap(f.controller.draft)
        let oldResultKeys = try XCTUnwrap(old.resultKeys)
        let invitation = try f.familyInvitation(expiresAt: now + 600, deviceID: old.deviceID)
        await initial.prepareFamilyPairing(invitation: invitation)
        XCTAssertTrue(initial.pairingValidationMessage?.contains("断开同步") == true)
        XCTAssertNil(initial.familyResponse)

        await initial.syncNow()
        XCTAssertGreaterThan(initial.syncState.relayAwaitingMac, 0)
        try await f.relay.commit(pairing: old, receiptKey: f.receipt)
        await initial.pollRelayReceipts(now: Date() + 61)
        XCTAssertEqual(initial.syncState.localPendingCount, 0)
        XCTAssertNotNil(initial.syncState.lastSuccessAt)
        let step = HKQuantityTypeIdentifier.stepCount.rawValue
        let oldAnchor = try await f.controller.healthState.anchor(for: step)
        XCTAssertEqual(oldAnchor, HKQueryAnchor(fromValue: 1))
        let oldSnapshot = try await f.controller.healthState.snapshot(for: source.stepUUID)
        XCTAssertNotNil(oldSnapshot)
        let personalRoot = f.root.appendingPathComponent("personal-relay")
        let metadata = personalRoot.appendingPathComponent("personal-sync-metadata.json")
        let state = personalRoot.appendingPathComponent("relay-checkpoints/health-state.sqlite")
        let originalCutoff = f.controller.initialSyncCutoff
        let originalMetadata = try Data(contentsOf: metadata)
        let originalState = try Data(contentsOf: state)
        let initialUploads = await f.relay.uploadedEnvelopes.count

        await initial.removeLocalData(.disconnect)
        XCTAssertFalse(initial.syncState.isPaired)
        XCTAssertTrue(initial.hasRetainedPersonalOwner)
        XCTAssertEqual(initial.localDataResetVersion, 0)
        await f.relay.revoke(pairing: old)
        let staleRequest = try PhoneRelayHTTP.request(pairing: old, uploadKey: uploadKey,
            envelopeID: UUID().uuidString.lowercased(), envelope: nil, now: now)
        let rejected = try await f.relay.send(staleRequest)
        XCTAssertEqual(rejected.status, 401)

        let reopened = try f.reopen(now: now + 1)
        let rebind = try model(reopened)
        await rebind.prepareFamilyPairing(invitation: invitation)
        let response = try XCTUnwrap(rebind.familyResponse)
        let next = try XCTUnwrap(reopened.draft)
        XCTAssertEqual(next.deviceID, old.deviceID)
        XCTAssertNotEqual(next.epoch, old.epoch)
        XCTAssertEqual(try Data(contentsOf: state), originalState)
        XCTAssertEqual(try Data(contentsOf: metadata), originalMetadata)

        let restarted = try f.reopen(now: now + 2)
        let resumed = try model(restarted)
        XCTAssertEqual(resumed.familyResponse, response)
        let retainedAnchor = try await restarted.healthState.anchor(for: step)
        let retainedSnapshot = try await restarted.healthState.snapshot(for: source.stepUUID)
        XCTAssertEqual(retainedAnchor, oldAnchor)
        XCTAssertEqual(retainedSnapshot, oldSnapshot)
        XCTAssertEqual(restarted.initialSyncCutoff, originalCutoff)
        // This tombstone only appears when HealthKit reads from the retained
        // step anchor. A fresh read would replay the old upsert and workout.
        source.deleteSteps = true
        var stateAtFirstRead: Data?
        source.beforeQuery = { if stateAtFirstRead == nil { stateAtFirstRead = try? Data(contentsOf: state) } }
        let activated = await resumed.activateFamilyPairing()
        XCTAssertTrue(activated)
        XCTAssertEqual(stateAtFirstRead, originalState)
        XCTAssertEqual(resumed.localDataResetVersion, 0)
        XCTAssertEqual(try Data(contentsOf: metadata), originalMetadata)
        XCTAssertThrowsError(try f.keys.load(warehouseID: old.warehouseID, purpose: .resultRecipient,
                                             keyID: oldResultKeys.recipientKeyID))
        let allUploads = await f.relay.uploadedEnvelopes
        let incremental = Array(allUploads.dropFirst(initialUploads))
        XCTAssertEqual(incremental.count, 1)
        let opened = try RelayEnvelope.open(XCTUnwrap(incremental.first), pairing: next.cryptoPairing(), key: f.recipient)
        let batch = try JSONDecoder().decode(IngestBatch.self, from: CanonicalJSON.encode(XCTUnwrap(opened["batch"])))
        XCTAssertEqual(batch.samples.map(\.operation), [.delete])
        XCTAssertEqual(batch.samples.first.flatMap { UUID(uuidString: $0.externalUUID) }, source.stepUUID)
        XCTAssertTrue(batch.workouts.isEmpty)
        let advancedAnchor = try await restarted.healthState.anchor(for: step)
        XCTAssertEqual(advancedAnchor, HKQueryAnchor(fromValue: 2))
        try await f.relay.commit(pairing: next, receiptKey: f.receipt)
        await resumed.pollRelayReceipts(now: Date() + 63)
        XCTAssertEqual(resumed.syncState.relayCommittedCount, 1)
        XCTAssertEqual(resumed.syncState.localPendingCount, 0)
    }

    func testFamilyDraftCancelAndReplacementPreserveHealthCheckpointAndHealMissingKey() async throws {
        let now = Date()
        let f = try PersonalRelayFixture(now: now)

        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let selection = HealthSelectionStore(userDefaults: defaults)
        let sleep = HKCategoryTypeIdentifier.sleepAnalysis.rawValue
        let anchor = HKQueryAnchor(fromValue: 19)
        try await f.controller.healthState.commit(typeIdentifier: sleep, anchor: anchor, snapshots: [])
        let expired = try f.familyInvitation(expiresAt: now + 60)
        let expiredResponse = try await f.controller.prepareFamily(invitation: expired)
        let reopened = try f.reopen(now: now + 61)
        let model = try self.trackedModel(AppModel.buildProduction(root: f.root, personalRelay: reopened, healthStore: PersonalHealthFake(),
                                                 selectionStore: selection, defaults: defaults))
        XCTAssertEqual(model.familyResponse, expiredResponse)
        await model.prepareFamilyPairing(invitation: expired)
        XCTAssertTrue(model.pairingValidationMessage?.contains("已过期") == true)
        let updated = try f.familyInvitation(expiresAt: now + 600)
        await model.prepareFamilyPairing(invitation: updated)
        let updatedResponse = try XCTUnwrap(model.familyResponse)
        XCTAssertNotEqual(updatedResponse, expiredResponse)
        XCTAssertEqual(f.keys.count, 2)

        let discarded = await model.discardFamilyDraft()
        XCTAssertTrue(discarded)
        XCTAssertFalse(model.hasPendingFamilyDraft)
        XCTAssertNil(model.familyResponse)
        XCTAssertNil(reopened.draft)
        XCTAssertEqual(f.keys.count, 0)
        let preserved = try await reopened.healthState.anchor(for: sleep)
        XCTAssertEqual(preserved, anchor)

        f.keys.refuseSave = true
        await model.prepareFamilyPairing(invitation: updated)
        f.keys.refuseSave = false
        let partial = try XCTUnwrap(reopened.draft)
        XCTAssertTrue(model.hasPendingFamilyDraft)
        XCTAssertNil(model.familyResponse)
        XCTAssertEqual(f.keys.count, 0)
        let restarted = try f.reopen(now: now + 62)
        let healed = try await restarted.prepareFamily(invitation: updated)
        XCTAssertEqual(f.keys.count, 2)
        XCTAssertNotEqual(restarted.draft?.deviceSigningKeyID, partial.deviceSigningKeyID)
        let openedAgain = try f.reopen(now: now + 63)
        XCTAssertEqual(try openedAgain.pendingFamilyResponse(), healed)
        let rescanned = try await openedAgain.prepareFamily(invitation: updated)
        XCTAssertEqual(rescanned, healed)
        XCTAssertEqual(f.keys.count, 2)
        let anchorAfterRestart = try await openedAgain.healthState.anchor(for: sleep)
        XCTAssertEqual(anchorAfterRestart, anchor)
    }

    func testCancelledReceiptPollDoesNotConsumeCollectionCooldown() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let source = PersonalHealthFake()
        let now = Date()
        try await f.controller.collect(groups: [.sleep], healthStore: source, now: now)
        _ = try await f.controller.outbox.synchronize(now: now)
        let model = relayIssueModel(f, source: source, issue: "原读取失败")
        let queries = source.queries
        await f.relay.cancelNextPoll()
        let poll = Task { await model.pollRelayReceipts(now: now + 61) }
        await poll.value
        XCTAssertTrue(poll.isCancelled)
        XCTAssertEqual(source.queries, queries)
        XCTAssertEqual(model.syncState.relayLocalIssue, "原读取失败")
        XCTAssertFalse(model.isBusy)
        await model.retryRelayCollectionIfNeeded(now: now + 62)
        XCTAssertEqual(source.queries, queries + 1, "cancelled A2 polling must leave the collection cooldown available")
        XCTAssertNil(model.syncState.relayLocalIssue)
    }

    func testAutomaticLocalRetryRequiresAuthorizationForEverySelectedGroup() async throws {
        for states: [HealthDataGroup: AuthorizationGroupState] in [[:], [.sleep: .requested]] {
            let f = try PersonalRelayFixture()

            try await f.activate()
            let source = PersonalHealthFake()
            let model = relayIssueModel(f, source: source, groups: [.sleep, .heart], issue: "原读取失败",
                                        authorizationStates: states)
            XCTAssertFalse(model.hasRequestedAllSelectedGroups)
            await model.retryRelayCollectionIfNeeded()
            await model.pollRelayReceipts()
            await model.syncOnForeground()
            XCTAssertEqual(source.queries, 0)
            XCTAssertEqual(model.syncState.relayLocalIssue, "原读取失败")
            XCTAssertEqual(source.authorizationCalls, 0)
        }
    }

    func testForegroundAndUnlockShareCooldownWhileManualSyncCanRetryImmediately() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let source = PersonalHealthFake()
        source.queryError = PhoneOutboxError.storageUnavailable
        let model = relayIssueModel(f, source: source)
        await model.syncNow()
        let queries = source.queries
        let issue = try XCTUnwrap(model.syncState.relayLocalIssue)
        for _ in 0..<3 {
            await model.syncOnForeground()
            await model.retryRelayCollectionIfNeeded()
            await model.pollRelayReceipts()
        }
        XCTAssertEqual(source.queries, queries)
        XCTAssertEqual(model.syncState.relayLocalIssue, issue)
        await model.syncNow()
        XCTAssertEqual(source.queries, queries + 1, "explicit manual sync bypasses only the retry cooldown")
        await model.retryRelayCollectionIfNeeded(now: Date() + 61)
        XCTAssertEqual(source.queries, queries + 2)
    }

    func testWallClockRollbackDoesNotExtendRetryCooldown() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let source = PersonalHealthFake()
        source.queryError = PhoneOutboxError.storageUnavailable
        let model = relayIssueModel(f, source: source)
        await model.syncNow()
        let queries = source.queries
        let rolledBack = Date() - 3600
        await model.retryRelayCollectionIfNeeded(now: rolledBack)
        XCTAssertEqual(source.queries, queries + 1)
        await model.retryRelayCollectionIfNeeded(now: rolledBack)
        await model.pollRelayReceipts(now: rolledBack + 59)
        XCTAssertEqual(source.queries, queries + 1)
        await model.retryRelayCollectionIfNeeded(now: rolledBack + 60)
        XCTAssertEqual(source.queries, queries + 2)
        XCTAssertNotNil(model.syncState.relayLocalIssue)
    }

    func testReceipt503SurvivesSamePollEmptyCollectionRetry() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let source = PersonalHealthFake()
        let now = Date()
        try await f.controller.collect(groups: [.sleep], healthStore: source, now: now)
        _ = try await f.controller.outbox.synchronize(now: now)
        let model = relayIssueModel(f, source: source, issue: "原读取失败")
        await f.relay.failNextPoll()
        let requests = await f.relay.requestCount
        let queries = source.queries
        await model.pollRelayReceipts(now: now + 61)
        XCTAssertEqual(source.queries, queries + 1, "an empty real HealthKit query can recover the local issue")
        XCTAssertNil(model.syncState.relayLocalIssue)
        XCTAssertEqual(model.syncState.errorCategory, .network, "zero-request success must not erase the receipt failure")
        let after = await f.relay.requestCount
        XCTAssertEqual(after, requests + 1)
        await model.pollRelayReceipts(now: now + 122)
        let recovered = await f.relay.requestCount
        XCTAssertEqual(recovered, after + 1)
        XCTAssertNil(model.syncState.errorCategory, "a later real successful receipt request recovers the transport issue")
    }

    func testPendingRemovalBlocksAutomaticRetryWithoutClearingIssue() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let source = PersonalHealthFake()
        let removal = SyncPauseState(paused: true)
        let model = relayIssueModel(f, source: source, issue: "原读取失败", pendingRemoval: { removal.isPaused() })
        let initialRequests = await f.relay.requestCount
        await model.retryRelayCollectionIfNeeded()
        await model.pollRelayReceipts()
        await model.syncOnForeground()
        XCTAssertEqual(source.queries, 0)
        XCTAssertEqual(model.syncState.relayLocalIssue, "原读取失败")
        let requests = await f.relay.requestCount
        XCTAssertEqual(requests, initialRequests)
        XCTAssertFalse(model.isBusy)
        removal.setPaused(false)
        await model.retryRelayCollectionIfNeeded()
        XCTAssertEqual(source.queries, 1)
        XCTAssertNil(model.syncState.relayLocalIssue)
    }

    func testLateTaskCancellationKeepsLocalIssueAfterSafeCheckpointCompletion() async throws {
        let writes = RelayBatchWriteFailure()
        let f = try PersonalRelayFixture(writeFailure: writes)

        try await f.activate()
        let source = PersonalHealthFake()
        let model = relayIssueModel(f, source: source, issue: "原读取失败")
        let initialRequests = await f.relay.requestCount
        // Cancel the real task while publishing the checkpoint-cleared batch, after state commit.
        writes.cancelTask(afterSuccessfulPublishes: 1)
        let task = Task { await model.retryRelayCollectionIfNeeded() }
        await task.value
        XCTAssertTrue(task.isCancelled)
        XCTAssertEqual(model.syncState.relayLocalIssue, "原读取失败")
        XCTAssertFalse(model.isBusy)
        let anchor = try await f.controller.healthState.anchor(for: HKCategoryTypeIdentifier.sleepAnalysis.rawValue)
        let checkpoints = try await f.controller.outbox.checkpointedIDs()
        let snapshot = try await f.controller.outbox.snapshot()
        let requests = await f.relay.requestCount
        XCTAssertEqual(anchor, HKQueryAnchor(fromValue: 1))
        XCTAssertTrue(checkpoints.isEmpty)
        XCTAssertEqual(snapshot.pendingUpload, 1)
        XCTAssertEqual(requests, initialRequests)
        XCTAssertTrue(model.canViewResults)
    }

    func testLocalReadKeychainAndProtectedWriteIssuesSurviveA2EmptyQueueThenRecover() async throws {
        for failure in 0..<3 {
            let writes = RelayBatchWriteFailure()
            let f = try PersonalRelayFixture(writeFailure: writes)

            try await f.activate()
            let source = PersonalHealthFake()
            let now = Date()
            try await f.controller.collect(groups: [.sleep], healthStore: source, now: now)
            _ = try await f.controller.outbox.synchronize(now: now)
            try await f.relay.commit(pairing: XCTUnwrap(f.controller.draft), receiptKey: f.receipt)
            let model = relayIssueModel(f, source: source, groups: [.heart])
            if failure == 0 { source.queryError = NSError(domain: HKErrorDomain, code: HKError.errorInvalidArgument.rawValue) }
            if failure == 1 { f.keys.refuseSignatureLoad = true }
            if failure == 2 { writes.fail(afterSuccessfulPublishes: 0) }
            await model.syncNow()
            let issue = try XCTUnwrap(model.syncState.relayLocalIssue)
            XCTAssertEqual(model.syncState.relayAwaitingMac, 1)
            let queries = source.queries
            source.queryError = nil
            f.keys.refuseSignatureLoad = false
            _ = try await f.controller.outbox.synchronize(now: now + 61)
            // Receipt-only refresh inside the cooldown must not clear an unverified local issue.
            await model.pollRelayReceipts(now: Date())
            XCTAssertEqual(model.syncState.relayPendingUpload, 0)
            XCTAssertEqual(model.syncState.relayAwaitingMac, 0)
            XCTAssertEqual(model.syncState.relayNeedsAttention, 0)
            XCTAssertEqual(model.syncState.relayLocalIssue, issue)
            XCTAssertEqual(source.queries, queries)
            XCTAssertTrue(model.canViewResults)
            if failure == 1 { await model.retryRelayCollectionIfNeeded(now: now + 61) }
            else { await model.pollRelayReceipts(now: now + 61) }
            XCTAssertGreaterThan(source.queries, queries)
            XCTAssertNil(model.syncState.relayLocalIssue)
            XCTAssertEqual(model.syncState.relayNeedsAttention, 0)
            XCTAssertTrue(model.canViewResults)
            XCTAssertEqual(source.authorizationCalls, 0)
        }
    }

    func testLocalIssueRetryKeepsPersistentFailureAndCancellationAndHonorsCooldown() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let source = PersonalHealthFake()
        source.queryError = PhoneOutboxError.storageUnavailable
        let model = relayIssueModel(f, source: source)
        await model.syncNow()
        let issue = try XCTUnwrap(model.syncState.relayLocalIssue)
        let now = Date() + 61
        await model.retryRelayCollectionIfNeeded(now: now)
        XCTAssertEqual(model.syncState.relayLocalIssue, issue)
        let queries = source.queries
        await model.retryRelayCollectionIfNeeded(now: now)
        await model.pollRelayReceipts(now: now + 59)
        XCTAssertEqual(source.queries, queries)
        source.queryError = CancellationError()
        await model.retryRelayCollectionIfNeeded(now: now + 60)
        XCTAssertEqual(source.queries, queries + 1)
        XCTAssertEqual(model.syncState.relayLocalIssue, issue)
        XCTAssertFalse(model.isBusy)
        source.queryError = nil
        await model.pollRelayReceipts(now: now + 120)
        XCTAssertNil(model.syncState.relayLocalIssue)
    }

    func testCheckpointRecoveryWithoutQueryPreservesLocalIssueUntilNextRealRead() async throws {
        let writes = RelayBatchWriteFailure()
        let f = try PersonalRelayFixture(writeFailure: writes)

        try await f.activate()
        let source = PersonalHealthFake()
        let model = relayIssueModel(f, source: source)
        // Enqueue succeeds, then clearing the durable checkpoint fails.
        writes.fail(afterSuccessfulPublishes: 1)
        await model.syncNow()
        let issue = try XCTUnwrap(model.syncState.relayLocalIssue)
        let queries = source.queries
        let checkpointed = try await f.controller.outbox.checkpointedIDs()
        XCTAssertEqual(checkpointed.count, 1)
        let now = Date() + 61
        await model.retryRelayCollectionIfNeeded(now: now)
        XCTAssertEqual(source.queries, queries)
        XCTAssertEqual(model.syncState.relayLocalIssue, issue)
        let recovered = try await f.controller.outbox.checkpointedIDs()
        XCTAssertTrue(recovered.isEmpty)
        await model.pollRelayReceipts(now: now + 60)
        XCTAssertEqual(source.queries, queries + 1)
        XCTAssertNil(model.syncState.relayLocalIssue)
    }

    func testPartialReadFailureKeepsFailedAnchorWhileOtherTypesQueueAndCommit() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let source = PersonalHealthFake()
        source.queryError = PhoneOutboxError.storageUnavailable
        source.failingTypes = [HKCategoryTypeIdentifier.sleepAnalysis.rawValue]
        let model = relayIssueModel(f, source: source, groups: [.sleep, .heart])
        await model.syncNow()
        XCTAssertNotNil(model.syncState.relayLocalIssue)
        XCTAssertTrue(model.syncState.relayLocalIssue?.contains("睡眠（读取或受保护存储不可用）") == true)
        let sleep = try await f.controller.healthState.anchor(for: HKCategoryTypeIdentifier.sleepAnalysis.rawValue)
        let heart = try await f.controller.healthState.anchor(for: HKQuantityTypeIdentifier.heartRate.rawValue)
        XCTAssertNil(sleep)
        XCTAssertEqual(heart, HKQueryAnchor(fromValue: 1))
        XCTAssertEqual(model.syncState.relayAwaitingMac, 1)
        source.queryError = nil
        await model.pollRelayReceipts(now: Date() + 61)
        XCTAssertNil(model.syncState.relayLocalIssue)
        let recovered = try await f.controller.healthState.anchor(for: HKCategoryTypeIdentifier.sleepAnalysis.rawValue)
        XCTAssertEqual(recovered, HKQueryAnchor(fromValue: 1))
    }

    func testCapacityRetryWaitsForA2AndHonorsPauseProtectionAndPairing() async throws {
        let f = try PersonalRelayFixture(countLimit: 1)

        try await f.activate()
        let source = PersonalHealthFake()
        let now = Date()
        try await f.controller.collect(groups: [.sleep], healthStore: source, now: now)
        _ = try await f.controller.outbox.synchronize(now: now)
        var protected = true
        let model = relayIssueModel(f, source: source, groups: [.heart], protectedDataAvailable: { protected })
        await model.syncNow()
        XCTAssertTrue(model.syncState.relayLocalIssue?.contains("容量已满") == true)
        let queries = source.queries
        let retryAt = Date() + 61
        model.setPaused(true)
        await model.retryRelayCollectionIfNeeded(now: retryAt)
        await model.pollRelayReceipts(now: retryAt)
        model.setPaused(false)
        protected = false
        await model.retryRelayCollectionIfNeeded(now: retryAt)
        await model.pollRelayReceipts(now: retryAt)
        XCTAssertEqual(source.queries, queries)
        XCTAssertNotNil(model.syncState.relayLocalIssue)
        protected = true
        try await f.relay.commit(pairing: XCTUnwrap(f.controller.draft), receiptKey: f.receipt)
        await model.pollRelayReceipts(now: retryAt)
        XCTAssertGreaterThan(source.queries, queries)
        XCTAssertNil(model.syncState.relayLocalIssue)
        XCTAssertEqual(model.syncState.relayAwaitingMac, 1)
        XCTAssertEqual(model.syncState.relayNeedsAttention, 0)
        try await f.controller.disconnect()
        let unpaired = relayIssueModel(f, source: source, issue: "原读取失败", paired: false)
        let after = source.queries
        await unpaired.retryRelayCollectionIfNeeded(now: retryAt + 60)
        await unpaired.pollRelayReceipts(now: retryAt + 60)
        XCTAssertEqual(source.queries, after)
        XCTAssertEqual(unpaired.syncState.relayLocalIssue, "原读取失败")
    }

    func testConcurrentUnlockAndPollDoNotStartAnotherCollection() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let source = PersonalHealthFake()
        let started = expectation(description: "retry query started")
        let gate = RelayReadGate()
        source.beforeQuery = { started.fulfill(); await gate.wait() }
        let model = relayIssueModel(f, source: source, issue: "原读取失败")
        let retry = Task { await model.retryRelayCollectionIfNeeded() }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertTrue(model.isBusy)
        await model.retryRelayCollectionIfNeeded(now: Date() + 120)
        await model.pollRelayReceipts(now: Date() + 120)
        XCTAssertEqual(source.queries, 1)
        source.beforeQuery = nil
        await gate.open()
        await retry.value
        XCTAssertNil(model.syncState.relayLocalIssue)
        XCTAssertFalse(model.isBusy)
    }

    func testSuccessfulLocalRetryDoesNotClearQueueAttentionOrResultEntry() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let source = PersonalHealthFake()
        try await f.controller.collect(groups: [.sleep], healthStore: source, now: Date())
        await f.relay.rejectUploads()
        do { _ = try await f.controller.outbox.synchronize(); XCTFail("queue must require attention") }
        catch { XCTAssertEqual(error as? PhoneOutboxError, .relayRejected) }
        let model = relayIssueModel(f, source: source, issue: "原读取失败")
        await model.pollRelayReceipts()
        XCTAssertNil(model.syncState.relayLocalIssue)
        XCTAssertEqual(model.syncState.relayNeedsAttention, 1)
        XCTAssertEqual(model.syncState.localPendingCount, 1)
        XCTAssertTrue(model.canViewResults)
        let queries = source.queries
        await model.pollRelayReceipts(now: Date() + 120)
        await model.retryRelayCollectionIfNeeded(now: Date() + 120)
        XCTAssertEqual(source.queries, queries, "no local issue means no automatic collection retry")
    }

    private func seedRelayQueue(_ f: PersonalRelayFixture, to count: Int, now: Date = Date()) async throws {
        let pairing = try XCTUnwrap(f.controller.draft)
        let current = try await f.controller.outbox.snapshot().unconfirmedCount
        for _ in current..<count {
            let batch = IngestBatch(deviceID: pairing.deviceID, batchID: UUID().uuidString.lowercased(),
                sentAt: try RFC3339Timestamp("2026-11-24T09:00:00Z"), source: .healthkit,
                samples: [], workouts: [], sleepSegments: [])
            _ = try await f.controller.outbox.enqueue(batch: JSONEncoder().encode(batch), checkpoint: nil, now: now)
        }
    }

    private func relayIssueModel(_ f: PersonalRelayFixture, source: any HealthStoreReading,
                                 groups: Set<HealthDataGroup> = [.sleep], issue: String? = nil,
                                 paired: Bool = true,
                                 paused: Bool = false,
                                 authorizationStates: [HealthDataGroup: AuthorizationGroupState]? = nil,
                                 pendingRemoval: @escaping @Sendable () -> Bool = { false },
                                 protectedDataAvailable: @escaping @MainActor () -> Bool = { true },
                                 isAvailable: Bool = true, isRelay: Bool = true, dataMode: RelayDataMode = .personal,
                                 controller: RelayPhoneController? = nil,
                                 pauseState: SyncPauseState = SyncPauseState(),
                                 authorizationRequest: @escaping @Sendable (Set<HealthDataGroup>) async throws -> [HealthDataGroup: AuthorizationGroupState] = { _ in [:] }) -> AppModel {
        let initial = SyncViewState(isPaired: paired, isPaused: paused,
            authorizationStates: authorizationStates ?? Dictionary(uniqueKeysWithValues: groups.map { ($0, .requested) }),
            isRelay: isRelay, relayDataMode: dataMode, relayLocalIssue: issue)
        let coordinator = SyncCoordinator(initialState: initial, loadPairing: { nil }, loadSecret: { _ in nil },
            collect: { _, _ in throw CancellationError() }, synchronizeRemote: { _, _, _ in throw CancellationError() },
            localPendingCount: { 0 }, pauseState: pauseState)
        return self.trackedModel(AppModel(coordinator: coordinator, initialState: initial, selectedGroups: groups,
            authorizationRequest: authorizationRequest, selectionSave: { _ in }, pairingValidate: { _, _ in },
            pairingCommit: { _, _ in }, retryFailedItems: {}, removeBridgeData: { _ in },
            pendingRemoval: pendingRemoval, isAvailable: isAvailable,
            personalRelayController: controller ?? f.controller,
            relayHealthStore: source, protectedDataAvailable: protectedDataAvailable))
    }

    func testDueUpsertRetryUploadsBeforeNewDeleteDespiteReverseBatchIDs() async throws {
        let initialNow = Date(timeIntervalSince1970: 1_800_000_000)
        let f = try PersonalRelayFixture(now: initialNow)

        try await f.activate()
        let source = RelayOrderedPagesFake()
        let pairing = try XCTUnwrap(f.controller.draft)
        let upsertReader = HealthKitReader(healthStore: source, outboxStore: RelayHealthOutbox(f.controller.outbox),
            stateStore: f.controller.healthState, groups: [.sleep], batchIDGenerator: { RelayOrderedPagesFake.batchIDs[0] },
            relayBatchPreflight: { _ in }, maxRelayPagesPerType: 1)
        try await upsertReader.collectIncremental(deviceID: pairing.deviceID, now: initialNow)
        await f.relay.failNextUpload()
        do {
            _ = try await f.controller.outbox.synchronize(now: initialNow)
            XCTFail("the first upload must enter backoff")
        } catch { XCTAssertEqual(error as? PhoneOutboxError, .transportUnavailable) }
        let entryURL = f.root.appendingPathComponent("personal-relay/relay-outbox")
            .appendingPathComponent(RelayOrderedPagesFake.batchIDs[0].uuidString.lowercased() + ".plist")
        let entry = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: entryURL), format: nil) as? [String: Any])
        XCTAssertEqual(entry["transientFailures"] as? Int, 1)
        let retryAt = try XCTUnwrap(entry["nextAttemptAt"] as? Date)
        let now = retryAt.addingTimeInterval(0.005)
        let deleteReader = HealthKitReader(healthStore: source, outboxStore: RelayHealthOutbox(f.controller.outbox),
            stateStore: f.controller.healthState, groups: [.sleep], batchIDGenerator: { RelayOrderedPagesFake.batchIDs[1] },
            relayBatchPreflight: { _ in }, maxRelayPagesPerType: 10)
        try await deleteReader.collectIncremental(deviceID: pairing.deviceID, now: now)
        let queued = try await f.controller.outbox.snapshot()
        XCTAssertEqual(queued.pendingUpload, 2)
        let synchronized = try await f.controller.outbox.synchronize(now: now)
        XCTAssertEqual(synchronized.pendingUpload, 0)
        XCTAssertEqual(synchronized.awaitingMac, 2)
        let uploaded = await f.relay.uploadedEnvelopes
        let batches = try uploaded.map { wire -> IngestBatch in
            let plain = try RelayEnvelope.open(wire, pairing: pairing.cryptoPairing(), key: f.recipient)
            return try JSONDecoder().decode(IngestBatch.self, from: CanonicalJSON.encode(XCTUnwrap(plain["batch"])))
        }
        XCTAssertEqual(batches.map(\.batchID), RelayOrderedPagesFake.batchIDs.map { $0.uuidString.lowercased() })
        XCTAssertEqual(batches.first?.sleepSegments.count, 100)
        XCTAssertTrue(batches.first?.sleepSegments.allSatisfy { $0.operation == .upsert } == true)
        XCTAssertEqual(batches.last?.sleepSegments.count, 1)
        XCTAssertEqual(batches.last?.sleepSegments.first?.operation, .delete)
        XCTAssertEqual(batches.last?.sleepSegments.first.flatMap { UUID(uuidString: $0.externalUUID) }, source.deletedUUID)
    }

    func testPersonalOnboardingRestoresPersonalRelayModeAfterAuthorizationAndRestart() async throws {
        let f = try PersonalRelayFixture()

        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let source = PersonalHealthFake()
        let model = try onboardingModel(f, defaults: defaults, source: source)
        let started = await model.startRelaySetup(mode: .personal)
        XCTAssertTrue(started)
        await model.requestAuthorization()
        XCTAssertEqual(source.authorizationCalls, 1)
        XCTAssertFalse(f.controller.hasIdentity)
        XCTAssertTrue(model.hasRequestedAllSelectedGroups)
        let restarted = try onboardingModel(f, defaults: defaults, source: source)
        XCTAssertTrue(restarted.hasRequestedAllSelectedGroups)
        XCTAssertTrue(restarted.isRelayMode)
        XCTAssertTrue(restarted.syncState.isRelay)
        XCTAssertEqual(restarted.syncState.relayDataMode, .personal)
        XCTAssertFalse(restarted.syncState.isPaired)
        XCTAssertNil(restarted.relayEnrollment)
        XCTAssertEqual(source.authorizationCalls, 1, "restart must not request or invent authorization")
        XCTAssertEqual(source.queries, 0)
        XCTAssertEqual(restarted.syncState.authorizationStates[.body], .notRequested)
    }

    func testPendingRelayModeRestoresBeforeAuthorizationWithoutInventingPersonalRequests() async throws {
        for mode in [RelayDataMode.personal, .synthetic] {
            let f = try PersonalRelayFixture()

            let domain = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
            defer { defaults.removePersistentDomain(forName: domain) }
            let source = PersonalHealthFake()
            let model = try onboardingModel(f, defaults: defaults, source: source)
            let started = await model.startRelaySetup(mode: mode)
            XCTAssertTrue(started)
            let restarted = try onboardingModel(f, defaults: defaults, source: source)
            XCTAssertTrue(restarted.isRelayMode)
            XCTAssertEqual(restarted.syncState.relayDataMode, mode)
            XCTAssertEqual(restarted.hasRequestedAllSelectedGroups, mode == .synthetic)
            XCTAssertEqual(source.authorizationCalls, 0)
        }
    }

    func testDirectSetupAndLocalDeletionClearPendingRelayModeAcrossRestart() async throws {
        let f = try PersonalRelayFixture()

        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let selection = HealthSelectionStore(userDefaults: defaults)
        let source = PersonalHealthFake()
        let model = try onboardingModel(f, defaults: defaults, source: source)
        let started = await model.startRelaySetup(mode: .personal)
        XCTAssertTrue(started)
        await model.requestAuthorization()
        XCTAssertTrue(model.startDirectSetup())
        XCTAssertNil(selection.pendingRelayMode())
        let direct = try onboardingModel(f, defaults: defaults, source: source)
        XCTAssertFalse(direct.isRelayMode)
        XCTAssertFalse(direct.syncState.isRelay)
        XCTAssertTrue(direct.hasRequestedAllSelectedGroups)
        let resumed = await direct.startRelaySetup(mode: .personal)
        XCTAssertTrue(resumed)
        await direct.removeLocalData(.deleteLocal)
        XCTAssertNil(selection.pendingRelayMode())
        let cleared = try onboardingModel(f, defaults: defaults, source: source)
        XCTAssertFalse(cleared.isRelayMode)
        XCTAssertFalse(cleared.syncState.isRelay)
        XCTAssertFalse(cleared.hasRequestedAllSelectedGroups)
        XCTAssertFalse(cleared.syncState.isPaired)
        XCTAssertEqual(cleared.syncState.authorizationStates.values.filter { $0 != .notRequested }.count, 0)
    }

    func testResidualPendingRelayModeCannotOverrideDirectPairingOrUnconfirmedQueue() async throws {
        for hasPairing in [true, false] {
            let f = try PersonalRelayFixture()

            let domain = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
            defer { defaults.removePersistentDomain(forName: domain) }
            let selection = HealthSelectionStore(userDefaults: defaults)
            selection.savePendingRelayMode(.personal)
            let configuration = PairingConfiguration(serverURL: URL(string: "http://localhost:8000")!, deviceID: UUID().uuidString)
            if hasPairing { try PairingStore(userDefaults: defaults).save(configuration) }
            else {
                let queue = try FileOutboxStore(root: f.root)
                let id = try await queue.enqueue(IngestBatch(deviceID: configuration.deviceID, batchID: UUID().uuidString,
                    sentAt: RFC3339Timestamp("2026-11-24T09:00:00Z"), source: .healthkit,
                    samples: [], workouts: [], sleepSegments: []))
                // Failed batches also retain direct ownership and must prevent mode restoration.
                try await queue.markFailed(id, category: .conflict, retryAt: nil)
            }
            let model = try onboardingModel(f, defaults: defaults, source: PersonalHealthFake())
            XCTAssertFalse(model.isRelayMode)
            XCTAssertFalse(model.syncState.isRelay)
            XCTAssertEqual(model.pairingConfiguration, hasPairing ? configuration : nil)
            let started = await model.startRelaySetup(mode: .personal)
            XCTAssertFalse(started)
            XCTAssertFalse(model.isRelayMode)
        }
    }

    func testSuccessfulDirectPairingClearsResidualPendingRelayMode() async {
        let domain = UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let selection = HealthSelectionStore(userDefaults: defaults)
        selection.savePendingRelayMode(.personal)
        let coordinator = SyncCoordinator(initialState: SyncViewState(), loadPairing: { nil }, loadSecret: { _ in nil },
            collect: { _, _ in }, synchronizeRemote: { _, _, _ in throw CancellationError() }, localPendingCount: { 0 })
        let model = self.trackedModel(AppModel(coordinator: coordinator, authorizationRequest: { _ in [:] }, selectionSave: { _ in },
            pairingValidate: { _, _ in }, pairingCommit: { _, _ in }, retryFailedItems: {},
            savePendingRelayMode: { selection.savePendingRelayMode($0) }))
        await model.savePairing(serverURL: "http://localhost:8000", deviceID: "fixture", secret: "fixture-only")
        XCTAssertTrue(model.syncState.isPaired)
        XCTAssertNil(selection.pendingRelayMode())
    }

    private func onboardingModel(_ f: PersonalRelayFixture, defaults: UserDefaults, source: PersonalHealthFake) throws -> AppModel {
        try self.trackedModel(AppModel.buildProduction(root: f.root,
            syntheticRelay: self.trackedController(RelayPhoneController(root: f.root, keys: f.keys)),
            personalRelay: self.trackedController(RelayPhoneController(root: f.root, mode: .personal, keys: f.keys)),
            healthStore: source, selectionStore: HealthSelectionStore(userDefaults: defaults), defaults: defaults))
    }

    func testWarehouseLedgerRejectsUnsafePathsWithoutPersistentChanges() async throws {
        for kind in ["dangling-link", "live-link", "directory", "unreadable"] {
            let f = try PersonalRelayFixture()

            let ledger = f.root.appendingPathComponent("relay-mode-warehouses.json")
            let target = f.root.appendingPathComponent("ledger-target.json")
            let bytes = try CanonicalJSON.encode([f.offer.warehouseID: "personal"])
            if kind == "dangling-link" || kind == "live-link" {
                if kind == "live-link" { try bytes.write(to: target) }
                try FileManager.default.createSymbolicLink(at: ledger, withDestinationURL: target)
            } else if kind == "directory" {
                try FileManager.default.createDirectory(at: ledger, withIntermediateDirectories: false)
            } else {
                try bytes.write(to: ledger)
                try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: ledger.path)
            }
            defer {
                if kind == "unreadable" {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: ledger.path)
                }
            }
            do { _ = try await f.controller.prepare(offer: f.offer); XCTFail("unsafe ledger path must fail closed: \(kind)") }
            catch { XCTAssertEqual(error as? PhoneOutboxError, .ownerMismatch) }
            XCTAssertFalse(f.controller.hasIdentity)
            XCTAssertNil(f.controller.initialSyncCutoff)
            XCTAssertEqual(f.keys.count, 0)
            XCTAssertEqual(f.keys.saveCount, 0)
            for name in ["relay-setup.json", "personal-sync-metadata.json"] {
                XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("personal-relay/" + name).path))
            }
            if kind == "dangling-link" || kind == "live-link" {
                XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: ledger.path), target.path)
                if kind == "live-link" { XCTAssertEqual(try Data(contentsOf: target), bytes) }
                else { XCTAssertFalse(FileManager.default.fileExists(atPath: target.path)) }
            } else if kind == "directory" {
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: ledger.path), [])
            } else {
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: ledger.path)
                XCTAssertEqual(try Data(contentsOf: ledger), bytes)
            }
        }
    }

    func testCanonicalWarehouseLedgerSupportsMultipleSortedBindings() async throws {
        let f = try PersonalRelayFixture()

        let ids = ["ffffffff-ffff-4fff-8fff-ffffffffffff", "11111111-1111-4111-8111-111111111111",
                   "88888888-8888-4888-8888-888888888888"]
        let ledger = f.root.appendingPathComponent("relay-mode-warehouses.json")
        var expected: [String: String] = [:]
        for id in ids {
            var fields = try CanonicalJSON.object(Data(f.offerText.utf8))
            fields["warehouse_id"] = id
            let offer = try RelayMacOffer(text: String(decoding: CanonicalJSON.encode(fields), as: UTF8.self))
            let controller = try self.trackedController(RelayPhoneController(root: f.root, mode: .personal, keys: f.keys))
            let enrollment = try await controller.prepare(offer: offer)
            expected[id] = "personal"
            let raw = try Data(contentsOf: ledger)
            XCTAssertEqual(raw, try CanonicalJSON.encode(expected))
            XCTAssertEqual(try CanonicalJSON.object(raw, limit: 65_536) as? [String: String], expected)
            let rebuilt = try self.trackedController(RelayPhoneController(root: f.root, mode: .personal, keys: f.keys))
            let repeated = try await rebuilt.prepare(offer: offer)
            XCTAssertEqual(repeated, enrollment)
            try await rebuilt.clear()
        }
        let sortedJSON = "{" + ids.sorted().map { "\"\($0)\":\"personal\"" }.joined(separator: ",") + "}"
        XCTAssertEqual(try Data(contentsOf: ledger), Data(sortedJSON.utf8))
        XCTAssertEqual(f.keys.count, 0)
    }

    func testMalformedWarehouseLedgerRejectsPrepareWithoutPersistentChanges() async throws {
        for bytes in try malformedWarehouseLedgers() {
            let f = try PersonalRelayFixture()

            let ledger = f.root.appendingPathComponent("relay-mode-warehouses.json")
            try ProtectedFileStore().write(bytes, to: ledger)
            do { _ = try await f.controller.prepare(offer: f.offer); XCTFail("malformed ledger must fail closed") }
            catch { XCTAssertEqual(error as? PhoneOutboxError, .ownerMismatch) }
            XCTAssertEqual(try Data(contentsOf: ledger), bytes)
            XCTAssertFalse(f.controller.hasIdentity)
            XCTAssertNil(f.controller.initialSyncCutoff)
            XCTAssertEqual(f.keys.count, 0)
            XCTAssertEqual(f.keys.saveCount, 0)
            for name in ["relay-setup.json", "personal-sync-metadata.json"] {
                XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("personal-relay/" + name).path))
            }
        }
    }

    func testMalformedWarehouseLedgerRejectsExistingDraftInitializationWithoutChanges() async throws {
        for bytes in try malformedWarehouseLedgers() {
            let f = try PersonalRelayFixture()

            _ = try await f.controller.prepare(offer: f.offer)
            let ledger = f.root.appendingPathComponent("relay-mode-warehouses.json")
            let draft = f.root.appendingPathComponent("personal-relay/relay-setup.json")
            let metadata = f.root.appendingPathComponent("personal-relay/personal-sync-metadata.json")
            let previousDraft = try Data(contentsOf: draft)
            let previousMetadata = try Data(contentsOf: metadata)
            let previousSaves = f.keys.saveCount
            try ProtectedFileStore().write(bytes, to: ledger)
            XCTAssertThrowsError(try self.trackedController(RelayPhoneController(root: f.root, mode: .personal, keys: f.keys))) {
                XCTAssertEqual($0 as? PhoneOutboxError, .ownerMismatch)
            }
            XCTAssertEqual(try Data(contentsOf: ledger), bytes)
            XCTAssertEqual(try Data(contentsOf: draft), previousDraft)
            XCTAssertEqual(try Data(contentsOf: metadata), previousMetadata)
            XCTAssertEqual(f.keys.count, 2)
            XCTAssertEqual(f.keys.saveCount, previousSaves)
        }
    }

    func testInvalidPersonalOfferHasNoWritesAndValidOfferCanRetry() async throws {
        for hasLedger in [false, true] {
            let f = try PersonalRelayFixture()

            let ledger = f.root.appendingPathComponent("relay-mode-warehouses.json")
            if hasLedger {
                try ProtectedFileStore().write(JSONEncoder().encode([UUID().uuidString.lowercased(): RelayDataMode.synthetic]), to: ledger)
            }
            let before = try? Data(contentsOf: ledger)
            var fields = try CanonicalJSON.object(Data(f.offerText.utf8))
            fields["result_signing_key_id"] = fields["receipt_key_id"]
            let invalid = try RelayMacOffer(text: String(decoding: CanonicalJSON.encode(fields), as: UTF8.self))
            do { _ = try await f.controller.prepare(offer: invalid); XCTFail("duplicate key IDs must fail validation") }
            catch { XCTAssertEqual(error as? PhoneOutboxError, .invalidPairing) }
            fields = try CanonicalJSON.object(Data(f.offerText.utf8))
            fields["result_signing_public"] = RelayEnvelope.base64(Data(repeating: 0, count: 31))
            XCTAssertThrowsError(try RelayMacOffer(text: String(decoding: CanonicalJSON.encode(fields), as: UTF8.self)))
            XCTAssertEqual(try? Data(contentsOf: ledger), before)
            XCTAssertFalse(f.controller.hasIdentity)
            XCTAssertNil(f.controller.initialSyncCutoff)
            XCTAssertEqual(f.keys.count, 0)
            XCTAssertEqual(f.keys.saveCount, 0)
            for name in ["relay-setup.json", "personal-sync-metadata.json"] {
                XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("personal-relay/" + name).path))
            }
            _ = try await f.controller.prepare(offer: f.offer)
            XCTAssertTrue(f.controller.hasIdentity)
            XCTAssertNotNil(f.controller.initialSyncCutoff)
            XCTAssertEqual(f.keys.count, 2)
            try await f.controller.clear()
        }
    }

    func testExistingIdentityKeysAreVerifiedBeforeRecreatingLedgerOrCutoff() async throws {
        for purpose in [RelayKeyPurpose.deviceSignature, .resultRecipient] {
            let f = try PersonalRelayFixture()

            let enrollment = try await f.controller.prepare(offer: f.offer)
            let ledger = f.root.appendingPathComponent("relay-mode-warehouses.json")
            let metadata = f.root.appendingPathComponent("personal-relay/personal-sync-metadata.json")
            let draft = f.root.appendingPathComponent("personal-relay/relay-setup.json")
            let beforeDraft = try Data(contentsOf: draft)
            try FileManager.default.removeItem(at: metadata)
            let reopened = try self.trackedController(RelayPhoneController(root: f.root, mode: .personal, keys: f.keys))
            try FileManager.default.removeItem(at: ledger)
            let pairing = try XCTUnwrap(reopened.draft)
            let keyID: String
            if purpose == .deviceSignature { keyID = pairing.deviceSigningKeyID }
            else { keyID = try XCTUnwrap(pairing.resultKeys).recipientKeyID }
            let original = try f.keys.load(warehouseID: pairing.warehouseID, purpose: purpose, keyID: keyID)
            try f.keys.saveNew(Curve25519.Signing.PrivateKey().rawRepresentation,
                               warehouseID: pairing.warehouseID, purpose: purpose, keyID: keyID)
            let beforeSaves = f.keys.saveCount
            do { _ = try await reopened.prepare(offer: f.offer); XCTFail("mismatched local public key") }
            catch { XCTAssertEqual(error as? PhoneOutboxError, .credentialUnavailable) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: metadata.path))
            XCTAssertNil(reopened.initialSyncCutoff)
            XCTAssertEqual(try Data(contentsOf: draft), beforeDraft)
            XCTAssertEqual(f.keys.count, 2)
            XCTAssertEqual(f.keys.saveCount, beforeSaves)
            try f.keys.saveNew(original, warehouseID: pairing.warehouseID, purpose: purpose, keyID: keyID)
            let retried = try await reopened.prepare(offer: f.offer)
            XCTAssertEqual(retried, enrollment)
            XCTAssertTrue(FileManager.default.fileExists(atPath: ledger.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: metadata.path))
            try await reopened.clear()
        }
    }

    func testPersonalRejectsV1BeforeCreatingIdentityMetadataOrWarehouseBinding() async throws {
        let f = try PersonalRelayFixture(withResults: false)

        do { _ = try await f.controller.prepare(offer: f.offer); XCTFail("personal requires result-capable v2") }
        catch { XCTAssertEqual(error as? PhoneOutboxError, .invalidPairing) }
        XCTAssertFalse(f.controller.hasIdentity)
        XCTAssertNil(f.controller.initialSyncCutoff)
        XCTAssertEqual(f.keys.count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("relay-mode-warehouses.json").path))
        let synthetic = try self.trackedController(RelayPhoneController(root: f.root, keys: f.keys))
        _ = try await synthetic.prepare(offer: f.offer)
        XCTAssertTrue(synthetic.hasIdentity)
        try await synthetic.clear()
    }

    func testExistingIdentityIsBoundBeforeCleanupEvenWhenLedgerWasAbsent() async throws {
        let f = try PersonalRelayFixture(mode: .synthetic, withResults: true)

        _ = try await f.controller.prepare(offer: f.offer)
        let ledger = f.root.appendingPathComponent("relay-mode-warehouses.json")
        try FileManager.default.removeItem(at: ledger) // Simulate an identity prepared by the pre-ledger app.
        let upgraded = try self.trackedController(RelayPhoneController(root: f.root, keys: f.keys))
        try await upgraded.clear()
        let personal = try self.trackedController(RelayPhoneController(root: f.root, mode: .personal, keys: f.keys))
        do { _ = try await personal.prepare(offer: f.offer); XCTFail("legacy synthetic warehouse remains bound") }
        catch { XCTAssertEqual(error as? PhoneOutboxError, .ownerMismatch) }
    }

    func testClearingInactivePersonalDraftPublishesResetAndRemovesCrashStaging() async throws {
        let f = try PersonalRelayFixture()

        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let model = try self.trackedModel(AppModel.buildProduction(root: f.root, personalRelay: f.controller,
            healthStore: PersonalHealthFake(), selectionStore: HealthSelectionStore(userDefaults: defaults), defaults: defaults))
        let started = await model.startRelaySetup(mode: .personal)
        XCTAssertTrue(started)
        await model.requestAuthorization()
        model.previewRelayPairing(offerText: f.offerText)
        await model.prepareRelayPairing(offerText: f.offerText, fingerprintVerified: true)
        XCTAssertTrue(f.controller.hasIdentity)
        XCTAssertFalse(model.syncState.isPaired)
        XCTAssertNotNil(model.relayEnrollment)
        XCTAssertNotNil(model.relayFingerprint)
        let before = model.localDataResetVersion
        let personalRoot = f.root.appendingPathComponent("personal-relay")
        for file in [".personal-sync-metadata.json.crashed.tmp", ".relay-setup.json.crashed.tmp"] {
            try Data("interrupted".utf8).write(to: personalRoot.appendingPathComponent(file))
        }
        await model.removeLocalData(.deleteLocal)
        XCTAssertEqual(model.localDataResetVersion, before + 1)
        XCTAssertFalse(model.isRelayMode)
        XCTAssertFalse(model.syncState.isRelay)
        XCTAssertEqual(model.syncState.relayDataMode, .synthetic)
        XCTAssertFalse(model.syncState.isPaired)
        XCTAssertNil(model.relayEnrollment)
        XCTAssertNil(model.relayFingerprint)
        XCTAssertNil(model.pairingValidationMessage)
        XCTAssertNil(model.resultSnapshot)
        XCTAssertFalse(f.controller.hasIdentity)
        XCTAssertNil(f.controller.initialSyncCutoff)
        XCTAssertEqual(f.keys.count, 0)
        let remaining = try XCTUnwrap(FileManager.default.enumerator(at: personalRoot,
            includingPropertiesForKeys: [.isRegularFileKey]))
        XCTAssertFalse(remaining.allObjects.compactMap { $0 as? URL }.contains {
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        })
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("relay-mode-warehouses.json").path))
    }

    func testPersonalAndSyntheticIdentitiesCannotCrossModesAndClearIsScoped() async throws {
        let f = try PersonalRelayFixture()

        let synthetic = try self.trackedController(RelayPhoneController(root: f.root, keys: f.keys))
        _ = try await synthetic.prepare(offer: f.offer)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("relay-setup.json").path))
        XCTAssertFalse(f.controller.hasIdentity)
        do { _ = try await f.controller.prepare(offer: f.offer); XCTFail("same warehouse must not cross modes") }
        catch { XCTAssertEqual(error as? PhoneOutboxError, .ownerMismatch) }
        do { _ = try await f.controller.prepare(offer: macOffer(withResults: true)); XCTFail("different warehouse still requires cleanup") }
        catch is RelayModeError {}
        try await f.controller.clear()
        XCTAssertTrue(synthetic.hasIdentity)
        XCTAssertNotNil(try self.trackedController(RelayPhoneController(root: f.root, keys: f.keys)).draft)
        try await synthetic.clear()
        let ledgerURL = f.root.appendingPathComponent("relay-mode-warehouses.json")
        let ledger = try Data(contentsOf: ledgerURL)
        do { _ = try await f.controller.prepare(offer: f.offer); XCTFail("clearing cannot reassign synthetic warehouse") }
        catch { XCTAssertEqual(error as? PhoneOutboxError, .ownerMismatch) }
        XCTAssertEqual(try Data(contentsOf: ledgerURL), ledger)
        _ = try await synthetic.prepare(offer: f.offer) // Re-enrollment in the same mode remains supported.
        try await synthetic.clear()
        let personalOffer = try macOffer(withResults: true)
        _ = try await f.controller.prepare(offer: personalOffer)
        try await f.controller.activate(uploadKey: RelayEnvelope.base64(Data(repeating: 0x45, count: 32)))
        try await f.controller.collect(groups: [.sleep], healthStore: PersonalHealthFake(), now: Date())
        let uploaded = try await f.controller.outbox.synchronize()
        XCTAssertEqual(uploaded.awaitingMac, 1)
        let reloaded = try self.trackedController(RelayPhoneController(root: f.root, mode: .personal, keys: f.keys))
        XCTAssertTrue(reloaded.hasIdentity)
        XCTAssertFalse(try self.trackedController(RelayPhoneController(root: f.root, keys: f.keys)).hasIdentity)
        do { _ = try await synthetic.prepare(offer: macOffer()); XCTFail("personal identity blocks synthetic setup") }
        catch is RelayModeError {}
        try await synthetic.clear()
        XCTAssertNotNil(try self.trackedController(RelayPhoneController(root: f.root, mode: .personal, keys: f.keys)).draft)
        XCTAssertNotNil(f.controller.initialSyncCutoff)
        let excluded = try f.root.appendingPathComponent("personal-relay").resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(excluded.isExcludedFromBackup, true)
        try await f.controller.clear()
        XCTAssertEqual(f.keys.count, 0)
        let reopenedSynthetic = try self.trackedController(RelayPhoneController(root: f.root, keys: f.keys))
        do { _ = try await reopenedSynthetic.prepare(offer: personalOffer); XCTFail("clearing cannot reassign personal warehouse") }
        catch { XCTAssertEqual(error as? PhoneOutboxError, .ownerMismatch) }
        let bindings = try JSONDecoder().decode([String: RelayDataMode].self, from: Data(contentsOf: ledgerURL))
        XCTAssertEqual(bindings, [f.offer.warehouseID: .synthetic, personalOffer.warehouseID: .personal])
        XCTAssertEqual(try ledgerURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertNotNil(reloaded.draft) // A stale object cannot activate after its journal/keys were cleared.
        do { try await reloaded.activate(uploadKey: RelayEnvelope.base64(Data(repeating: 3, count: 32))); XCTFail("cleared keys") }
        catch {}
    }

    func testPersonalCutoffPersistsAcrossRestartAndReachesAdapterBeforeEveryPage() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let f = try PersonalRelayFixture(now: now)

        try await f.activate()
        let cutoff = now - 14 * 86_400
        XCTAssertEqual(f.controller.initialSyncCutoff, cutoff)
        let executor = PersonalCutoffExecutor()
        let adapter = HealthStoreAdapter(anchoredQueryExecutor: executor)
        try await f.controller.collect(groups: [.sleep], healthStore: adapter, now: now + 86_400)
        XCTAssertEqual(executor.dates, [cutoff])
        let rebuilt = try self.trackedController(RelayPhoneController(root: f.root, mode: .personal, keys: f.keys,
                                               outbox: f.controller.outbox, now: { now + 30 * 86_400 }))
        XCTAssertEqual(rebuilt.initialSyncCutoff, cutoff)
        _ = try await rebuilt.prepare(offer: f.offer)
        try await rebuilt.collect(groups: [.sleep], healthStore: adapter, now: now + 30 * 86_400)
        XCTAssertEqual(executor.dates, [cutoff, cutoff])
        let metadata = f.root.appendingPathComponent("personal-relay/personal-sync-metadata.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: metadata.path))
        await f.controller.healthState.close()
        try await rebuilt.clear()
        XCTAssertNil(rebuilt.initialSyncCutoff)
        XCTAssertFalse(FileManager.default.fileExists(atPath: metadata.path))
        let fresh = try self.trackedController(RelayPhoneController(root: f.root, mode: .personal, keys: f.keys,
                                             personalLookbackDays: 7, now: { now + 30 * 86_400 }))
        _ = try await fresh.prepare(offer: macOffer(withResults: true))
        XCTAssertEqual(fresh.initialSyncCutoff, now + 23 * 86_400)
        try await fresh.clear()
    }

    func testPersonalAuthorizationUsesReadOnlyHealthStoreAndSyntheticNeverCallsIt() async throws {
        let f = try PersonalRelayFixture()

        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let selection = HealthSelectionStore(userDefaults: defaults)
        let source = PersonalHealthFake()
        let model = try self.trackedModel(AppModel.buildProduction(root: f.root, personalRelay: f.controller,
                                                 healthStore: source, selectionStore: selection, defaults: defaults))
        let started = await model.startRelaySetup(mode: .personal)
        XCTAssertTrue(started)
        XCTAssertEqual(model.selectedGroups, [.activity, .sleep, .heart])
        XCTAssertFalse(model.hasRequestedAllSelectedGroups)
        let unrequestedOffer = String(decoding: try CanonicalJSON.encode(offerFields()), as: UTF8.self)
        model.previewRelayPairing(offerText: unrequestedOffer)
        await model.prepareRelayPairing(offerText: unrequestedOffer, fingerprintVerified: true)
        XCTAssertFalse(f.controller.hasIdentity)
        XCTAssertTrue(model.pairingValidationMessage?.contains("前往系统授权") == true)
        source.denyAuthorization = true
        await model.requestAuthorization()
        XCTAssertFalse(model.hasRequestedAllSelectedGroups)
        XCTAssertTrue(model.isRelayMode)
        XCTAssertEqual(model.syncState.relayDataMode, .personal)
        XCTAssertEqual(model.syncState.errorCategory, .healthData)
        source.denyAuthorization = false
        await model.requestAuthorization()
        XCTAssertEqual(source.authorizationCalls, 2)
        let expected = Set([HealthDataGroup.activity, .sleep, .heart].flatMap { HealthDataCatalog.readTypes(for: $0) }.map { $0 as HKObjectType })
        XCTAssertEqual(source.requestedReadTypes, expected)
        XCTAssertTrue(model.hasRequestedAllSelectedGroups)
        XCTAssertEqual(selection.authorizationStates()[.body], .notRequested)
        let syntheticStarted = await model.startRelaySetup(mode: .synthetic)
        XCTAssertTrue(syntheticStarted)
        _ = model.updateSelection([.body])
        await model.requestAuthorization()
        XCTAssertEqual(source.authorizationCalls, 2)
        XCTAssertEqual(selection.authorizationStates()[.body], .notRequested)
        let personalStarted = await model.startRelaySetup(mode: .personal)
        XCTAssertTrue(personalStarted)
        XCTAssertEqual(model.syncState.authorizationStates[.body], .notRequested)
    }

    func testPersonalStartupNeverInventsAuthorizationAndRemovalClearsBothModes() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let selection = HealthSelectionStore(userDefaults: defaults)
        selection.markAuthorizationRequested([.sleep])
        let source = PersonalHealthFake()
        let synthetic = try self.trackedController(RelayPhoneController(root: f.root, keys: f.keys))
        let model = try self.trackedModel(AppModel.buildProduction(root: f.root, syntheticRelay: synthetic, personalRelay: f.controller,
                                                 healthStore: source, selectionStore: selection, defaults: defaults))
        XCTAssertEqual(model.syncState.relayDataMode, .personal)
        XCTAssertEqual(model.syncState.authorizationStates[.sleep], .requested)
        XCTAssertEqual(model.syncState.authorizationStates[.activity], .notRequested)
        XCTAssertFalse(model.hasRequestedAllSelectedGroups)
        await model.syncNow()
        XCTAssertEqual(source.queries, 0)
        XCTAssertEqual(source.authorizationCalls, 0)
        await model.requestAuthorization()
        XCTAssertEqual(source.authorizationCalls, 1)
        XCTAssertGreaterThan(source.queries, 0)
        XCTAssertEqual(model.syncState.relayAwaitingMac, 4)
        await model.removeLocalData(.disconnect)
        XCTAssertFalse(model.syncState.isPaired)
        XCTAssertEqual(model.syncState.relayDataMode, .personal)
        XCTAssertTrue(f.controller.hasIdentity)
        let blocked = await model.startRelaySetup(mode: .synthetic)
        XCTAssertFalse(blocked)
        XCTAssertTrue(model.pairingValidationMessage?.contains("清除原模式数据") == true)
        await model.removeLocalData(.deleteLocal)
        XCTAssertNil(model.pairingConfiguration)
        XCTAssertFalse(model.isRelayMode)
        XCTAssertFalse(f.controller.hasIdentity)
        XCTAssertFalse(synthetic.hasIdentity)
        XCTAssertEqual(f.keys.count, 0)
        XCTAssertNil(f.controller.initialSyncCutoff)
        XCTAssertTrue(selection.authorizationStates().values.allSatisfy { $0 == .notRequested })
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("personal-relay/relay-setup.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("relay-setup.json").path))
    }

    func testSyntheticStartupDoesNotRequestAuthorizationOrUseInjectedHealthStore() async throws {
        let f = try PersonalRelayFixture(mode: .synthetic)

        try await f.activate()
        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let source = PersonalHealthFake()
        let model = try self.trackedModel(AppModel.buildProduction(root: f.root, syntheticRelay: f.controller, healthStore: source,
            selectionStore: HealthSelectionStore(userDefaults: defaults), defaults: defaults))
        XCTAssertEqual(model.syncState.relayDataMode, .synthetic)
        XCTAssertTrue(model.hasRequestedAllSelectedGroups)
        await model.requestAuthorization()
        XCTAssertEqual(source.authorizationCalls, 0)
        XCTAssertEqual(source.queries, 0)
        XCTAssertEqual(model.syncState.relayAwaitingMac, 2)
        let resetVersion = model.localDataResetVersion
        await model.removeLocalData(.disconnect)
        XCTAssertEqual(model.localDataResetVersion, resetVersion)
        XCTAssertTrue(model.hasRequestedAllSelectedGroups)
        XCTAssertEqual(model.syncState.relayDataMode, .synthetic)
        try await f.controller.clear()
    }

    func testPersonalHealthShapedRecordsAreEncryptedAndOnlyA2ReleasesThem() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let source = PersonalHealthFake()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try await f.controller.collect(groups: [.activity, .heart, .sleep], healthStore: source, now: now)
        let pending = try await f.controller.outbox.snapshot()
        XCTAssertEqual(pending.pendingUpload, 4)
        source.deleteSteps = true
        try await f.controller.collect(groups: [.activity], healthStore: source, now: now)
        let withDeletion = try await f.controller.outbox.snapshot()
        XCTAssertEqual(withDeletion.pendingUpload, 5)
        let accepted = try await f.controller.outbox.synchronize(now: now)
        XCTAssertEqual(accepted.awaitingMac, 5)
        let envelopes = await f.relay.envelopes
        XCTAssertEqual(envelopes.count, 5)
        var batches: [IngestBatch] = []
        for bytes in envelopes.values {
            XCTAssertNil(bytes.range(of: Data("PERSONAL_TEST_SOURCE".utf8)))
            let plain = try RelayEnvelope.open(bytes, pairing: XCTUnwrap(f.controller.draft).cryptoPairing(), key: f.recipient)
            let batch = try JSONDecoder().decode(IngestBatch.self, from: CanonicalJSON.encode(XCTUnwrap(plain["batch"])))
            batches.append(batch)
        }
        let samples = batches.flatMap(\.samples)
        XCTAssertTrue(samples.contains { $0.metricType == "steps" && $0.value == 0 && $0.operation == .upsert })
        XCTAssertTrue(samples.contains { $0.metricType == "heart_rate_bpm" && $0.value == 72 })
        XCTAssertTrue(samples.contains { $0.operation == .delete && UUID(uuidString: $0.externalUUID) == source.stepUUID })
        XCTAssertEqual(batches.flatMap(\.workouts).count, 1)
        XCTAssertEqual(batches.flatMap(\.sleepSegments).count, 1)
        try await f.relay.commit(pairing: XCTUnwrap(f.controller.draft), receiptKey: f.receipt)
        let committed = try await f.controller.outbox.synchronize(now: now + 61)
        XCTAssertEqual(committed.unconfirmedCount, 0)
        XCTAssertNotNil(committed.lastCommittedAt)
        try await f.controller.clear()
    }

    func testPersonalCredentialPreflightStopsBeforeReadingHealthStore() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let source = PersonalHealthFake()
        let pairing = try XCTUnwrap(f.controller.draft)
        try f.keys.delete(warehouseID: pairing.warehouseID, purpose: .deviceSignature, keyID: pairing.deviceSigningKeyID)
        do { try await f.controller.collect(groups: [.sleep], healthStore: source, now: Date()); XCTFail("missing key") }
        catch {}
        XCTAssertEqual(source.queries, 0)
        try await f.controller.clear()
    }

    func testPersonalResultsAndCheckpointsStayInTheirOwnDirectories() async throws {
        let f = try PersonalRelayFixture(withResults: true)

        try await f.activate()
        let synthetic = try self.trackedController(RelayPhoneController(root: f.root, keys: f.keys))
        let identifier = HKCategoryTypeIdentifier.sleepAnalysis.rawValue
        try await synthetic.healthState.commit(changes: [.init(typeIdentifier: identifier,
            anchor: HKQueryAnchor(fromValue: 7), snapshots: [], removedUUIDs: [])])
        try await f.controller.healthState.commit(changes: [.init(typeIdentifier: identifier,
            anchor: HKQueryAnchor(fromValue: 9), snapshots: [], removedUUIDs: [])])
        let syntheticAnchor = try await synthetic.healthState.anchor(for: identifier)
        let personalAnchor = try await f.controller.healthState.anchor(for: identifier)
        XCTAssertEqual(syntheticAnchor, HKQueryAnchor(fromValue: 7))
        XCTAssertEqual(personalAnchor, HKQueryAnchor(fromValue: 9))
        var hooks = PhoneFiles.Hooks()
        hooks.simulateCompleteProtection = true
        let pairing = try XCTUnwrap(f.controller.draft)
        let personalResults = f.root.appendingPathComponent("personal-relay/relay-outbox.results")
        let syntheticResults = f.root.appendingPathComponent("relay-outbox.results")
        let resultName = [pairing.warehouseID, pairing.deviceID, pairing.epoch].joined(separator: ".") + ".plist"
        try PhoneResultStore(root: personalResults, hooks: hooks).save(.init(), for: pairing)
        try PhoneResultStore(root: syntheticResults, hooks: hooks).save(.init(), for: pairing)
        XCTAssertTrue(FileManager.default.fileExists(atPath: personalResults.appendingPathComponent(resultName).path))
        try await f.controller.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: personalResults.appendingPathComponent(resultName).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: syntheticResults.appendingPathComponent(resultName).path))
        let after = try await synthetic.healthState.anchor(for: identifier)
        XCTAssertEqual(after, HKQueryAnchor(fromValue: 7))
    }

    func testConflictingDurableModeIdentityBlocksActivationAndCollection() async throws {
        let f = try PersonalRelayFixture()

        try await f.activate()
        let competing = f.root.appendingPathComponent("relay-setup.json")
        try ProtectedFileStore().write(JSONEncoder().encode(try XCTUnwrap(f.controller.draft)), to: competing)
        let source = PersonalHealthFake()
        do { try await f.controller.activate(uploadKey: RelayEnvelope.base64(Data(repeating: 0x45, count: 32))); XCTFail("mixed modes") }
        catch is RelayModeError {}
        do { try await f.controller.collect(groups: [.sleep], healthStore: source, now: Date()); XCTFail("mixed modes") }
        catch is RelayModeError {}
        XCTAssertEqual(source.queries, 0)
        try FileManager.default.removeItem(at: competing)
        try await f.controller.clear()
    }

    func testConcurrentModePreparationCreatesOnlyOneIdentity() async throws {
        let f = try PersonalRelayFixture()

        let synthetic = try self.trackedController(RelayPhoneController(root: f.root, keys: f.keys))
        let first = Task { try await f.controller.prepare(offer: f.offer) }
        let second = Task { try await synthetic.prepare(offer: f.offer) }
        var successes = 0
        for task in [first, second] {
            do { _ = try await task.value; successes += 1 } catch {}
        }
        XCTAssertEqual(successes, 1)
        XCTAssertNotEqual(f.controller.hasIdentity, synthetic.hasIdentity)
        try await f.controller.clear()
        try await synthetic.clear()
    }

    #if DEBUG && targetEnvironment(simulator)
    func testResultCacheEvictsAtDeadlineWhilePresentedOrClosedAndOnForeground() async throws {
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil,
                                               create: true).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)

        let keys = RelayAppKeys()
        let requests = ResultRequestCounter()
        let outboxRoot = root.appendingPathComponent("relay-outbox")
        var storage = PhoneFiles.Hooks()
        storage.simulateCompleteProtection = true
        let outbox = PhoneOutbox(root: outboxRoot, keys: keys, fileHooks: storage, resultHooks: storage) { _ in
            await requests.reject()
        }
        let controller = try self.trackedController(RelayPhoneController(root: root, keys: keys, outbox: outbox))
        let signer = Curve25519.Signing.PrivateKey()
        var fields = offerFields()
        fields["protocol"] = "oha-relay-pairing-v2"
        fields["result_signing_key_id"] = UUID().uuidString.lowercased()
        fields["result_signing_public"] = RelayEnvelope.base64(signer.publicKey.rawRepresentation)
        let offer = try RelayMacOffer(text: String(decoding: CanonicalJSON.encode(fields), as: UTF8.self))
        _ = try await controller.prepare(offer: offer)
        let pairing = try XCTUnwrap(controller.draft)
        let resultKeys = try XCTUnwrap(pairing.resultKeys)
        try await outbox.activate(pairing, uploadKey: Data(repeating: 0x5a, count: 32))
        let resultRoot = outboxRoot.appendingPathExtension("results")
        let store = PhoneResultStore(root: resultRoot, hooks: storage)
        let resultFile = resultRoot.appendingPathComponent([pairing.warehouseID, pairing.deviceID, pairing.epoch].joined(separator: ".") + ".plist")
        let initialState = SyncViewState(isPaired: true, isRelay: true)
        let coordinator = SyncCoordinator(initialState: initialState, loadPairing: { nil }, loadSecret: { _ in nil },
            collect: { _, _ in throw CancellationError() }, synchronizeRemote: { _, _, _ in throw CancellationError() },
            localPendingCount: { 0 })
        let model = self.trackedModel(AppModel(coordinator: coordinator, initialState: initialState, authorizationRequest: { _ in [:] },
            selectionSave: { _ in }, pairingValidate: { _, _ in }, pairingCommit: { _, _ in }, retryFailedItems: {},
            relayController: controller))

        func seed(order: Int, expiresAt: Int64) throws -> Data {
            func uuid() -> String { UUID().uuidString.lowercased() }
            let binding = RelayResultBinding(warehouseID: pairing.warehouseID, deviceID: pairing.deviceID,
                epoch: pairing.epoch, envelopeID: uuid(), batchID: uuid(), commitID: uuid(),
                envelopeSHA256: String(repeating: "a", count: 64))
            let body = RelayResultBody(binding: binding, completedAt: expiresAt - 120, dailyMetrics: [])
            let wire = try RelayResultEnvelope.seal(body, pairing: pairing.resultPairing(resultKeys),
                                                   signingKey: signer, expiresAt: expiresAt)
            let anchor = PhoneResultStore.Anchor(binding: binding, confirmedAt: Date() - 1, order: order)
            let cache = PhoneResultStore.Cache(anchor: anchor, bytes: wire,
                                               expiresAt: Date(timeIntervalSince1970: Double(expiresAt)))
            try store.save(.init(anchors: [anchor], newestOrder: order, displayedOrder: order,
                                 displayedCommitID: binding.commitID, cache: cache), for: pairing)
            return wire
        }
        // Read the physical backing file directly so the assertion never triggers the purge.
        func inspectCache() throws -> Data? {
            try PropertyListDecoder().decode(PhoneResultStore.State.self, from: Data(contentsOf: resultFile)).cache?.bytes
        }
        func present() async throws {
            model.refreshProcessingResults()
            let deadline = ContinuousClock.now + .seconds(2)
            while model.resultRefreshing && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertFalse(model.resultRefreshing)
            XCTAssertNotNil(model.resultSnapshot?.latest)
        }
        func assertClockEvicted() async throws {
            let prior = await requests.count
            let deadline = ContinuousClock.now + .seconds(4)
            while try inspectCache() != nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertNil(try inspectCache())
            XCTAssertNil(model.resultSnapshot)
            let after = await requests.count
            XCTAssertEqual(after, prior)
        }

        let opening = try seed(order: 1, expiresAt: Int64(Date().timeIntervalSince1970) + 2)
        try await present()
        XCTAssertEqual(try inspectCache(), opening)
        try await assertClockEvicted()

        let oldDeadline = Int64(Date().timeIntervalSince1970) + 2
        _ = try seed(order: 2, expiresAt: oldDeadline)
        try await present()
        let newerDeadline = oldDeadline + 3
        let newer = try seed(order: 3, expiresAt: newerDeadline)
        try await present()
        // A stale expiry task must not clear the replacement at the old cutoff.
        let afterOldDeadline = Date(timeIntervalSince1970: Double(oldDeadline)) + 0.15
        try await Task.sleep(for: .seconds(max(0, afterOldDeadline.timeIntervalSinceNow)))
        XCTAssertEqual(try inspectCache(), newer)
        XCTAssertEqual(model.resultSnapshot?.expiresAt, Date(timeIntervalSince1970: Double(newerDeadline)))
        model.hideProcessingResults()
        XCTAssertNil(model.resultSnapshot)
        try await assertClockEvicted()

        let last = try seed(order: 4, expiresAt: Int64(Date().timeIntervalSince1970) - 5)
        XCTAssertEqual(try inspectCache(), last)
        model.setPaused(true)
        let prior = await requests.count
        await model.syncOnForeground()
        try await assertClockEvicted()
        let after = await requests.count
        XCTAssertEqual(after, prior)
    }
    #endif

    func testUnavailableProtectedStoresReopenAfterUnlockWithoutDiscardingModelEarly() {
        var available = false
        var builds = 0
        let host = ProtectedAppHost(stateName: nil, build: {
            builds += 1
            return .uiTest(stateName: builds == 1 ? "unavailable" : "relay-awaiting")
        }, dataAvailable: { available })
        host.reopenProtectedStores()
        XCTAssertEqual(builds, 1)
        XCTAssertFalse(host.model.isAvailable)
        available = true
        host.reopenProtectedStores()
        XCTAssertEqual(builds, 2)
        XCTAssertTrue(host.model.isAvailable)
        XCTAssertEqual(host.model.syncState.relayAwaitingMac, 1)
        host.reopenProtectedStores()
        XCTAssertEqual(builds, 2)
    }

    func testCanonicalOfferAliasCanReopenOriginalIdentityAndCleanupAfterRestart() async throws {
        let root = temporaryRoot()

        let keys = RelayAppKeys()
        let offer = try macOffer(origin: "https://EXAMPLE.invalid:443/")
        let first = try self.trackedController(RelayPhoneController(root: root, keys: keys))
        let registration = try await first.prepare(offer: offer)
        let reloaded = try self.trackedController(RelayPhoneController(root: root, keys: keys))
        let same = try await reloaded.prepare(offer: offer)
        XCTAssertEqual(same, registration)
        XCTAssertTrue(reloaded.hasIdentity)
        XCTAssertEqual(keys.count, 1)
        try await reloaded.clear()
        XCTAssertFalse(reloaded.hasIdentity)
        XCTAssertEqual(keys.count, 0)
        let after = try self.trackedController(RelayPhoneController(root: root, keys: keys))
        XCTAssertFalse(after.hasIdentity)
    }

    func testResultEnrollmentPinsMacSignerAndCreatesAndDeletesSeparateRecipient() async throws {
        let root = temporaryRoot()

        let keys = RelayAppKeys()
        var fields = offerFields()
        fields["protocol"] = "oha-relay-pairing-v2"
        fields["result_signing_key_id"] = UUID().uuidString.lowercased()
        fields["result_signing_public"] = RelayEnvelope.base64(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        func parse(_ fields: [String: String]) throws -> RelayMacOffer {
            try RelayMacOffer(text: String(decoding: CanonicalJSON.encode(fields), as: UTF8.self))
        }
        XCTAssertThrowsError(try parse(fields.filter { $0.key != "result_signing_public" }))
        let offer = try parse(fields)
        let controller = try self.trackedController(RelayPhoneController(root: root, keys: keys))
        let enrollment = try await controller.prepare(offer: offer)
        let publicFields = try CanonicalJSON.object(Data(enrollment.utf8))
        let pairing = try XCTUnwrap(controller.draft)
        let recipient = try XCTUnwrap(pairing.resultKeys)
        XCTAssertEqual(publicFields["protocol"] as? String, "oha-relay-device-enrollment-v2")
        XCTAssertEqual(publicFields["result_recipient_key_id"] as? String, recipient.recipientKeyID)
        XCTAssertEqual(try RelayEnvelope.unbase64(publicFields["result_recipient_public"], length: 32), recipient.recipientPublic)
        XCTAssertEqual(keys.count, 2)
        let secret = try keys.load(warehouseID: pairing.warehouseID, purpose: .resultRecipient, keyID: recipient.recipientKeyID)
        XCTAssertEqual(try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: secret).publicKey.rawRepresentation,
                       recipient.recipientPublic)
        XCTAssertThrowsError(try keys.load(warehouseID: pairing.warehouseID, purpose: .deviceSignature, keyID: recipient.recipientKeyID))
        let reopened = try self.trackedController(RelayPhoneController(root: root, keys: keys))
        let again = try await reopened.prepare(offer: offer)
        XCTAssertEqual(again, enrollment)
        fields["result_signing_public"] = RelayEnvelope.base64(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        do { _ = try await reopened.prepare(offer: parse(fields)); XCTFail("Pinned Mac result key must not change") }
        catch PhoneOutboxError.ownerMismatch {}
        fields["protocol"] = "oha-relay-pairing-v1"
        XCTAssertThrowsError(try parse(fields))
        try await reopened.clear()
        XCTAssertEqual(keys.count, 0)
        XCTAssertFalse(reopened.hasIdentity)
    }

    func testTransportRotationRetainsPublicOwnerAndSurvivesReopen() async throws {
        let root = temporaryRoot()

        let keys = RelayAppKeys()
        let offer = try macOffer()
        let first = try self.trackedController(RelayPhoneController(root: root, keys: keys))
        _ = try await first.prepare(offer: offer)
        let old = try XCTUnwrap(first.draft)
        let export = try await first.renewTransportRegistration()
        let replacement = try XCTUnwrap(first.draft)
        XCTAssertEqual(old.deviceID, replacement.deviceID)
        XCTAssertEqual(old.deviceSigningKeyID, replacement.deviceSigningKeyID)
        XCTAssertEqual(old.devicePublic, replacement.devicePublic)
        XCTAssertNotEqual(old.uploadKeyID, replacement.uploadKeyID)
        XCTAssertEqual(keys.count, 1)
        let reopened = try self.trackedController(RelayPhoneController(root: root, keys: keys))
        let stableExport = try await reopened.prepare(offer: offer)
        XCTAssertEqual(export, stableExport)
        try await reopened.clear()
        XCTAssertEqual(keys.count, 0)
    }

    func testFailedSigningKeyCreationKeepsClearableDraftAndNeverReplacesIdentity() async throws {
        let root = temporaryRoot()

        let keys = RelayAppKeys()
        keys.refuseSave = true
        let controller = try self.trackedController(RelayPhoneController(root: root, keys: keys))
        let offer = try macOffer()
        do { _ = try await controller.prepare(offer: offer); XCTFail("protected key must fail") } catch {}
        XCTAssertTrue(controller.hasIdentity)
        let oldID = controller.draft?.deviceID
        keys.refuseSave = false
        do { _ = try await controller.prepare(offer: offer); XCTFail("lost identity must not auto regenerate") } catch {}
        XCTAssertEqual(controller.draft?.deviceID, oldID)
        try await controller.clear()
        XCTAssertFalse(controller.hasIdentity)
    }

    func testSyntheticSourceHasFixedDataAndNeverRequestsHealthKitAuthorization() async throws {
        let source = SyntheticRelayHealthStore()
        let steps = try XCTUnwrap(HKObjectType.quantityType(forIdentifier: .stepCount))
        let first = try await source.anchoredChanges(for: steps, anchor: nil, limit: 1)
        XCTAssertEqual(first.records.count, 1)
        let next = try await source.anchoredChanges(for: steps, anchor: first.pageAnchor, limit: 1)
        XCTAssertTrue(next.records.isEmpty)
        do { try await source.requestReadAuthorization(readTypes: [steps]); XCTFail("must not call HealthKit") }
        catch is CancellationError {}
    }

    private func malformedWarehouseLedgers() throws -> [Data] {
        let id = UUID().uuidString.lowercased()
        return [Data("{}".utf8), Data([0xff, 0xfe]),
         try JSONEncoder().encode(["not-a-uuid": "synthetic"]),
         try JSONEncoder().encode([UUID().uuidString.lowercased(): "unknown-mode"]),
         Data("[]".utf8), Data("null".utf8), Data("\"scalar\"".utf8)] +
            ["synthetic", "invalid-mode", "personal"].map { second in
                Data("{\"\(id)\":\"personal\",\"\(id)\":\"\(second)\"}".utf8)
            }
    }

    private func macOffer(origin: String = "https://example.invalid", withResults: Bool = false) throws -> RelayMacOffer {
        var fields = offerFields(origin: origin)
        if withResults {
            fields["protocol"] = "oha-relay-pairing-v2"
            fields["result_signing_key_id"] = UUID().uuidString.lowercased()
            fields["result_signing_public"] = RelayEnvelope.base64(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        }
        let data = try CanonicalJSON.encode(fields)
        return try RelayMacOffer(text: String(decoding: data, as: UTF8.self))
    }

    private func offerFields(origin: String = "https://example.invalid") -> [String: String] {
        [
            "protocol": "oha-relay-pairing-v1", "origin": origin,
            "warehouse_id": UUID().uuidString.lowercased(), "pairing_epoch": UUID().uuidString.lowercased(),
            "recipient_key_id": UUID().uuidString.lowercased(), "receipt_key_id": UUID().uuidString.lowercased(),
            "recipient_public": RelayEnvelope.base64(Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation),
            "receipt_public": RelayEnvelope.base64(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        ]
    }
    private func temporaryRoot() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        RelayFixtureLifecycle.roots.append(root)
        return root
    }
}

@MainActor
private final class PersonalRelayFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let keys = RelayAppKeys()
    let recipient = Curve25519.KeyAgreement.PrivateKey()
    let receipt = Curve25519.Signing.PrivateKey()
    let relay = PersonalRelayServer()
    let offer: RelayMacOffer
    let offerText: String
    let controller: RelayPhoneController
    var mailboxSubmissionURL: URL { root.appendingPathComponent("personal-relay/family-mailbox-response.json") }

    init(mode: RelayDataMode = .personal, now: Date = Date(), withResults: Bool? = nil,
         countLimit: Int = 1000, writeFailure: RelayBatchWriteFailure? = nil,
         mailbox: FamilyMailboxTestRelay? = nil, healthStateSecurity: HistoricalStateSecurityFailure? = nil,
         metadataSecurity: HistoricalStateSecurityFailure? = nil, currentTime: (() -> Date)? = nil,
         monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
         beforeRemoving: (@Sendable (URL) throws -> Void)? = nil,
         beforePublishing: (@Sendable (URL) throws -> Void)? = nil) throws {
        var fields = ["protocol": "oha-relay-pairing-v1", "origin": "https://example.invalid",
            "warehouse_id": UUID().uuidString.lowercased(), "pairing_epoch": UUID().uuidString.lowercased(),
            "recipient_key_id": UUID().uuidString.lowercased(), "receipt_key_id": UUID().uuidString.lowercased(),
            "recipient_public": RelayEnvelope.base64(recipient.publicKey.rawRepresentation),
            "receipt_public": RelayEnvelope.base64(receipt.publicKey.rawRepresentation)]
        if withResults ?? (mode == .personal) {
            fields["protocol"] = "oha-relay-pairing-v2"
            fields["result_signing_key_id"] = UUID().uuidString.lowercased()
            fields["result_signing_public"] = RelayEnvelope.base64(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        }
        offerText = String(decoding: try CanonicalJSON.encode(fields), as: UTF8.self)
        offer = try RelayMacOffer(text: offerText)
        let modeRoot = mode == .personal ? root.appendingPathComponent("personal-relay") : root
        var hooks = PhoneFiles.Hooks()
        hooks.simulateCompleteProtection = true
        hooks.beforePublishing = { _, destination in
            try writeFailure?.beforePublishing(destination)
            try beforePublishing?(destination)
        }
        hooks.beforeRemoving = beforeRemoving
        let server = relay
        let outbox = PhoneOutbox(root: modeRoot.appendingPathComponent("relay-outbox"), keys: keys,
                                 countLimit: countLimit, fileHooks: hooks, resultHooks: hooks,
                                 monotonicNow: monotonicNow) { try await server.send($0) }
        let healthState = try healthStateSecurity.map {
            try HealthStateStore(root: modeRoot.appendingPathComponent("relay-checkpoints"),
                protectedFileStore: ProtectedFileStore(securityApplier: $0))
        }
        controller = try RelayPhoneController(root: root, mode: mode, keys: keys, outbox: outbox, healthState: healthState, now: currentTime ?? { now },
                                              mailboxClient: mailbox?.client(directory: modeRoot),
                                              protectedFileStore: metadataSecurity.map { ProtectedFileStore(securityApplier: $0) } ?? ProtectedFileStore())
        RelayFixtureLifecycle.roots.append(root)
        RelayFixtureLifecycle.controllers.append(controller)
    }

    func activate() async throws {
        _ = try await controller.prepare(offer: offer)
        try await controller.activate(uploadKey: RelayEnvelope.base64(Data(repeating: 0x45, count: 32)))
    }

    func familyInvitation(expiresAt: Date, memberID: String = UUID().uuidString.lowercased(),
                          deviceID: String = UUID().uuidString.lowercased(),
                          secret: Data = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }) throws -> String {
        let fields: [String: Any] = [
            "protocol": "oha-family-pair-v1", "kind": "invite", "invite_id": UUID().uuidString.lowercased(),
            "expires_at": Int(expiresAt.timeIntervalSince1970), "relay_origin": offer.origin.absoluteString,
            "warehouse_id": offer.warehouseID, "member_id": memberID, "pairing_epoch": UUID().uuidString.lowercased(),
            "device_id": deviceID, "upload_principal_id": UUID().uuidString.lowercased(),
            "upload_key_id": UUID().uuidString.lowercased(), "upload_secret": RelayEnvelope.base64(secret),
            "recipient_key_id": offer.recipientKeyID, "recipient_public": RelayEnvelope.base64(offer.recipientPublic),
            "receipt_key_id": offer.receiptKeyID, "receipt_public": RelayEnvelope.base64(offer.receiptPublic)
        ]
        return String(decoding: try CanonicalJSON.encode(fields), as: UTF8.self)
    }

    func combinedInvitation(expiresAt: Date) throws -> String {
        var fields = try CanonicalJSON.object(Data(familyInvitation(expiresAt: expiresAt).utf8))
        fields["protocol"] = "oha-family-pair-v2"
        fields["daily_offer"] = ["grant_id": UUID().uuidString.lowercased(),
            "daily_signing_key_id": UUID().uuidString.lowercased(),
            "daily_signing_public": RelayEnvelope.base64(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation),
            "scope": ["groups": ["activity", "body", "heart", "optionalEnhanced", "sleep"], "days": 60, "briefs": false, "hide_scores": false]] as [String: Any]
        return String(decoding: try CanonicalJSON.encode(fields), as: UTF8.self)
    }

    func reopen(now: Date, mailbox: FamilyMailboxTestRelay? = nil,
                beforeRemoving: (@Sendable (URL) throws -> Void)? = nil) throws -> RelayPhoneController {
        let server = relay
        var hooks = PhoneFiles.Hooks()
        hooks.simulateCompleteProtection = true
        hooks.beforeRemoving = beforeRemoving
        let modeRoot = root.appendingPathComponent("personal-relay")
        let outbox = PhoneOutbox(root: modeRoot.appendingPathComponent("relay-outbox"), keys: keys,
                                 fileHooks: hooks, resultHooks: hooks) { try await server.send($0) }
        let controller = try RelayPhoneController(root: root, mode: .personal, keys: keys, outbox: outbox, now: { now },
                                         mailboxClient: mailbox?.client(directory: modeRoot))
        RelayFixtureLifecycle.controllers.append(controller)
        return controller
    }
}

@MainActor
private final class FamilyMailboxTestRelay {
    enum Completion { case pending, invalidSignature, verified }
    var completion: Completion = .pending
    var isOffline = false
    var beforeDiscard: (() async -> Void)?
    private(set) var submissions: [PhoneFamilyMailboxSubmission] = []
    private let adminID = UUID().uuidString.lowercased()
    private let adminKey = Curve25519.Signing.PrivateKey()

    func client(directory: URL) -> any RelayFamilyMailboxClient {
        var files = PhoneFiles(root: directory)
        #if targetEnvironment(simulator)
        files.hooks.simulateCompleteProtection = true
        #endif
        return Client(files: files, relay: self)
    }

    func invitation(_ bareInvite: String) throws -> String {
        let wrapper: [String: Any] = [
            "protocol": "oha-family-pair-mailbox-v1",
            "invite": try CanonicalJSON.object(Data(bareInvite.utf8)),
            "mailbox": [
                "mailbox_id": UUID().uuidString.lowercased(),
                "mailbox_secret": RelayEnvelope.base64(SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }),
                "admin_key_id": adminID,
                "admin_public_key": RelayEnvelope.base64(adminKey.publicKey.rawRepresentation)
            ]
        ]
        return String(decoding: try CanonicalJSON.encode(wrapper), as: UTF8.self)
    }

    private func poll(pairing: PhonePairing, response: PhoneFamilyResponse, now: Date) throws -> PhoneFamilyMailboxStatus {
        if isOffline { throw PhoneOutboxError.transportUnavailable }
        let family = try XCTUnwrap(pairing.family)
        let binding = try XCTUnwrap(family.mailbox)
        var body: [String: Any] = [
            "mailbox_id": binding.mailboxID, "expires_at": Int(family.expiresAt.timeIntervalSince1970)
        ]
        switch completion {
        case .pending:
            body["status"] = "responded"
            body["activation"] = NSNull()
        case .invalidSignature, .verified:
            let submission = try XCTUnwrap(submissions.last)
            let key = completion == .verified ? adminKey : Curve25519.Signing.PrivateKey()
            let signature = try key.signature(for: binding.activationMessage(pairing: pairing, digest: submission.responseSHA256))
            body["status"] = "completed"
            body["activation"] = [
                "device_id": pairing.deviceID, "pairing_epoch": pairing.epoch, "admin_key_id": adminID,
                "response_sha256": submission.responseSHA256, "activation_signature": RelayEnvelope.base64(signature)
            ]
        }
        return try PhoneFamilyMailboxClient.decodePoll(
            PhoneHTTPResult(status: 200, body: JSONSerialization.data(withJSONObject: body)),
            pairing: pairing, response: response, now: now)
    }

    @MainActor
    private final class Client: RelayFamilyMailboxClient {
        private let files: PhoneFiles
        private let relay: FamilyMailboxTestRelay
        private let submissionFile = "family-mailbox-response.json"

        init(files: PhoneFiles, relay: FamilyMailboxTestRelay) {
            self.files = files
            self.relay = relay
        }

        func submitMailboxResponse(pairing: PhonePairing, response: PhoneFamilyResponse, now: Date) async throws {
            let mailbox = try XCTUnwrap(pairing.family?.mailbox)
            let submission: PhoneFamilyMailboxSubmission
            if let saved = try files.read(submissionFile, limit: 4096) {
                submission = try JSONDecoder().decode(PhoneFamilyMailboxSubmission.self, from: saved)
                XCTAssertEqual(submission.mailboxID, mailbox.mailboxID)
            } else {
                submission = try mailbox.sealResponse(pairing: pairing, response: response)
                try files.write(JSONEncoder().encode(submission), to: submissionFile)
            }
            relay.submissions.append(submission)
            if relay.isOffline { throw PhoneOutboxError.transportUnavailable }
        }

        func pollMailboxActivation(pairing: PhonePairing, response: PhoneFamilyResponse, now: Date) async throws -> PhoneFamilyMailboxStatus {
            try relay.poll(pairing: pairing, response: response, now: now)
        }

        func discardMailboxSubmission(for pairing: PhonePairing) async throws {
            await relay.beforeDiscard?()
            guard let saved = try files.read(submissionFile, limit: 4096),
                  try JSONDecoder().decode(PhoneFamilyMailboxSubmission.self, from: saved).mailboxID == pairing.family?.mailbox?.mailboxID
            else { return }
            try files.remove(submissionFile)
        }
    }
}

private actor PersonalRelayServer {
    private(set) var methods: [String] = []
    private(set) var envelopes: [String: Data] = [:]
    private(set) var uploadedEnvelopes: [Data] = []
    private var receipts: [String: Data] = [:]
    private var shouldFailNextUpload = false
    private var shouldFailNextPoll = false
    private var shouldCancelNextPoll = false
    private var shouldExpireNextPoll = false
    private var shouldRejectUploads = false
    private var revokedUploadKeys: Set<String> = []
    private var requestObserver: (@Sendable () async -> Void)?
    var requestCount: Int { methods.count }
    private var nextRetryAfter: TimeInterval?

    func limitNextRequest(retryAfter: TimeInterval) { nextRetryAfter = retryAfter }

    func failNextUpload() { shouldFailNextUpload = true }
    func failNextPoll() { shouldFailNextPoll = true }
    func cancelNextPoll() { shouldCancelNextPoll = true }
    func expireNextPoll() { shouldExpireNextPoll = true }
    func rejectUploads() { shouldRejectUploads = true }
    func revoke(pairing: PhonePairing) { revokedUploadKeys.insert(pairing.uploadKeyID) }
    func observeRequests(_ observer: @escaping @Sendable () async -> Void) { requestObserver = observer }

    func commit(pairing: PhonePairing, receiptKey: Curve25519.Signing.PrivateKey) throws {
        for (id, envelope) in envelopes {
            let header = try XCTUnwrap(CanonicalJSON.object(envelope)["header"] as? [String: String])
            guard header["pairing_epoch"] == pairing.epoch else { continue }
            receipts[id] = try RelayEnvelope.signReceipt(envelope, pairing: pairing.cryptoPairing(), key: receiptKey,
                                                         commitID: UUID().uuidString.lowercased())
        }
    }

    func send(_ request: URLRequest) async throws -> PhoneHTTPResult {
        await requestObserver?()
        methods.append(request.httpMethod ?? "")
        if let retryAfter = nextRetryAfter {
            nextRetryAfter = nil
            return PhoneHTTPResult(status: 429, body: Data(), retryAfter: retryAfter)
        }
        if let keyID = request.value(forHTTPHeaderField: "X-Relay-Key-Id"), revokedUploadKeys.contains(keyID) {
            return PhoneHTTPResult(status: 401, body: Data(#"{"error":"relay_request_rejected"}"#.utf8))
        }
        if request.httpBody == nil && shouldCancelNextPoll {
            shouldCancelNextPoll = false
            withUnsafeCurrentTask { $0?.cancel() }
        }
        if request.httpBody == nil && shouldExpireNextPoll {
            shouldExpireNextPoll = false
            return PhoneHTTPResult(status: 410, body: Data(#"{"error":"relay_request_rejected"}"#.utf8))
        }
        if request.httpBody == nil && shouldFailNextPoll {
            shouldFailNextPoll = false
            return PhoneHTTPResult(status: 503, body: Data())
        }
        let id: String
        if let body = request.httpBody {
            if shouldRejectUploads { return PhoneHTTPResult(status: 422, body: Data()) }
            if shouldFailNextUpload {
                shouldFailNextUpload = false
                return PhoneHTTPResult(status: 503, body: Data())
            }
            let header = try XCTUnwrap(CanonicalJSON.object(body)["header"] as? [String: String])
            id = try XCTUnwrap(header["envelope_id"])
            envelopes[id] = body
            uploadedEnvelopes.append(body)
        } else { id = try XCTUnwrap(request.url?.lastPathComponent) }
        guard let envelope = envelopes[id] else {
            return PhoneHTTPResult(status: 404, body: Data(#"{"error":"relay_request_rejected"}"#.utf8))
        }
        var status: [String: Any] = ["protocol": "oha-relay-status-v1", "status": "queued",
            "first_accepted_at": 1_800_000_000, "expires_at": 1_800_259_200,
            "envelope_id": id, "envelope_sha256": PhoneRelayHTTP.digest(envelope)]
        if let receipt = receipts[id] {
            status["status"] = "committed"
            status["receipt"] = try CanonicalJSON.object(receipt)
        }
        return PhoneHTTPResult(status: request.httpMethod == "POST" ? 202 : 200,
                               body: try CanonicalJSON.encode(status))
    }
}

private final class RelayUploadTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now
    var now: ContinuousClock.Instant { lock.withLock { instant } }
    func advance(by seconds: TimeInterval) { lock.withLock { instant = instant.advanced(by: .seconds(seconds)) } }
}

private final class HistoricalStateSecurityFailure: FileSecurityApplying {
    var shouldFail = false
    func applyCompleteProtection(to file: URL) throws {
        if shouldFail { throw PhoneOutboxError.storageUnavailable }
        try FileManagerSecurityApplier().applyCompleteProtection(to: file)
    }
    func excludeFromBackup(_ file: URL) throws { try FileManagerSecurityApplier().excludeFromBackup(file) }
}

/// Simulates limited history with advanced anchors, then the same immutable objects in a new timezone.
private final class UnlockedHistoricalHealthStoreFake: HealthStorePageReading, @unchecked Sendable {
    let isHealthDataAvailable = true
    var unlocked = false
    let recentSampleUUIDs = [UUID(), UUID()]
    let recentWorkoutUUIDs = [UUID(), UUID()]
    let oldSampleUUID = UUID()
    let oldWorkoutUUID = UUID()
    var recentUUIDs: [UUID] { recentSampleUUIDs + recentWorkoutUUIDs }

    func requestReadAuthorization(readTypes: Set<HKObjectType>) async throws {}
    func earliestAuthorizedSampleDates(for types: Set<HKObjectType>) async -> [HKObjectType: Date] {
        guard !unlocked else { return [:] }
        let lowerBound = ISO8601DateFormatter().date(from: "2026-11-02T00:00:00Z")!
        return Dictionary(uniqueKeysWithValues: types.map { ($0, lowerBound) })
    }
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?) async throws -> AnchoredChanges {
        try await anchoredChanges(for: type, anchor: anchor, limit: 100)
    }
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?, limit: Int) async throws -> AnchoredChanges {
        guard anchor == nil else { return AnchoredChanges(records: [], deletedUUIDs: [], newAnchor: anchor) }
        let dates = ["2026-11-02", "2026-12-04"]
        func recentStamp(_ index: Int) throws -> RFC3339Timestamp {
            let stamp = "\(dates[index])T00:30:00+14:00"
            guard unlocked else { return try RFC3339Timestamp(stamp) }
            return try RFC3339TimestampFormatter(timeZone: TimeZone(secondsFromGMT: -10 * 3600)!)
                .timestamp(for: ISO8601DateFormatter().date(from: stamp)!)
        }
        let oldStamp = try RFC3339Timestamp("2026-10-29T08:00:00+08:00")
        let records: [HealthStoreRecord]
        if type.identifier == HKQuantityTypeIdentifier.stepCount.rawValue {
            var samples = try recentSampleUUIDs.enumerated().map { index, uuid in
                let stamp = try recentStamp(index)
                return HealthStoreRecord.quantity(QuantityRecord(uuid: uuid, originalType: type.identifier, value: 10,
                    unit: "count", start: stamp, end: stamp, sourceName: "SYNTHETIC_RECENT", sourceDevice: nil))
            }
            if unlocked {
                samples.append(.quantity(QuantityRecord(uuid: oldSampleUUID, originalType: type.identifier, value: 10,
                    unit: "count", start: oldStamp, end: oldStamp, sourceName: "UNLOCKED_SYNTHETIC_SOURCE", sourceDevice: nil)))
            }
            records = samples
        } else if type == HKObjectType.workoutType() {
            func workout(_ uuid: UUID, _ stamp: RFC3339Timestamp, _ source: String) -> HealthStoreRecord {
                .workout(WorkoutRecord(uuid: uuid, workoutType: "walking", start: stamp, end: stamp,
                    durationSec: 60, totalEnergyKcal: nil, distanceM: nil, averageHeartRate: nil, maxHeartRate: nil,
                    sourceName: source, sourceDevice: "SYNTHETIC_WATCH", sourceBundleID: "test.synthetic"))
            }
            var workouts = try recentWorkoutUUIDs.enumerated().map { index, uuid in
                workout(uuid, try recentStamp(index), "SYNTHETIC_RECENT")
            }
            if unlocked { workouts.append(workout(oldWorkoutUUID, oldStamp, "UNLOCKED_SYNTHETIC_SOURCE")) }
            records = workouts
        } else { records = [] }
        return AnchoredChanges(records: records, deletedUUIDs: [], newAnchor: HKQueryAnchor(fromValue: unlocked ? 2 : 1))
    }
}

private final class PayloadHealthStoreFake: HealthStorePageReading, @unchecked Sendable {
    let isHealthDataAvailable = true
    var records: [String: [HealthStoreRecord]]
    var fullPageIdentifier: String?
    var failedIdentifier: String?
    var failure: Error = PhoneOutboxError.invalidBatch
    var beforeQuery: (() -> Void)?
    var deletionOnly = false
    var authorizedDates: [HKObjectType: Date] = [:]
    var dateQueryTypes: [Set<HKObjectType>] = []
    var beforeDateQuery: (() async -> Void)?
    var limits: [String: [Int]] = [:]
    private var pages: [String: Int] = [:]

    init(records: [String: [HealthStoreRecord]]) { self.records = records }
    func requestReadAuthorization(readTypes: Set<HKObjectType>) async throws {}
    func earliestAuthorizedSampleDates(for types: Set<HKObjectType>) async -> [HKObjectType: Date] {
        dateQueryTypes.append(types)
        let dates = authorizedDates
        await beforeDateQuery?()
        return dates
    }
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?) async throws -> AnchoredChanges {
        try await anchoredChanges(for: type, anchor: anchor, limit: 100)
    }
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?, limit: Int) async throws -> AnchoredChanges {
        limits[type.identifier, default: []].append(limit)
        beforeQuery?()
        if type.identifier == failedIdentifier { throw failure }
        if type.identifier == fullPageIdentifier {
            pages[type.identifier, default: 0] += 1
            let stamp = try RFC3339Timestamp("2026-11-24T08:00:00Z")
            let page: [HealthStoreRecord] = deletionOnly ? [] : (0..<limit).map { _ in
                .quantity(.init(uuid: UUID(), originalType: type.identifier, value: 1e-7, unit: "count/min",
                    start: stamp, end: stamp, sourceName: "SYNTHETIC", sourceDevice: nil))
            }
            return AnchoredChanges(records: page, deletedUUIDs: deletionOnly ? [UUID()] : [],
                newAnchor: HKQueryAnchor(fromValue: pages[type.identifier]!))
        }
        return AnchoredChanges(records: anchor == nil ? (records[type.identifier] ?? []) : [], deletedUUIDs: [],
            newAnchor: HKQueryAnchor(fromValue: 1))
    }
}

private final class WrappedLimitPagesFake: HealthStorePageReading, @unchecked Sendable {
    let isHealthDataAvailable = true
    let identifier: String
    let records: [HealthStoreRecord]
    var limits: [Int] = []
    var anchors: [HKQueryAnchor?] = []
    private var offsets: [HKQueryAnchor: Int] = [:]

    init(identifier: String, records: [HealthStoreRecord]) { self.identifier = identifier; self.records = records }
    func requestReadAuthorization(readTypes: Set<HKObjectType>) async throws {}
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?) async throws -> AnchoredChanges {
        try await anchoredChanges(for: type, anchor: anchor, limit: 100)
    }
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?, limit: Int) async throws -> AnchoredChanges {
        guard type.identifier == identifier else { return AnchoredChanges(records: [], deletedUUIDs: [], newAnchor: anchor) }
        limits.append(limit)
        anchors.append(anchor)
        let offset = anchor.flatMap { offsets[$0] } ?? 0
        let page = Array(records.dropFirst(offset).prefix(limit))
        let next = HKQueryAnchor(fromValue: offset + page.count)
        offsets[next] = offset + page.count
        return AnchoredChanges(records: page, deletedUUIDs: [], newAnchor: next)
    }
}

private final class HistoricalPagesFake: HealthStorePageReading, @unchecked Sendable {
    let isHealthDataAvailable = true
    var fullPages: Int
    var queries = 0
    var anchors: [HKQueryAnchor?] = []
    var queryError: Error?
    var deletionOnly = false
    var beforeQuery: (() async -> Void)?
    private var pageNumbers: [HKQueryAnchor: Int] = [:]
    private var records: [Int: [HealthStoreRecord]] = [:]

    init(fullPages: Int) { self.fullPages = fullPages }
    func requestReadAuthorization(readTypes: Set<HKObjectType>) async throws {}
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?) async throws -> AnchoredChanges {
        try await anchoredChanges(for: type, anchor: anchor, limit: 100)
    }
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?, limit: Int) async throws -> AnchoredChanges {
        queries += 1
        anchors.append(anchor)
        await beforeQuery?()
        if let queryError { throw queryError }
        let page = anchor.flatMap { pageNumbers[$0] } ?? 0
        let next = HKQueryAnchor(fromValue: page + 1)
        pageNumbers[next] = page + 1
        if deletionOnly {
            return AnchoredChanges(records: [], deletedUUIDs: page < fullPages ? [UUID()] : [], newAnchor: next)
        }
        let count = page < fullPages ? limit : (page == fullPages ? 1 : 0)
        if records[page] == nil {
            records[page] = (0..<count).map { _ in
                .sleep(SleepRecord(uuid: UUID(), value: HKCategoryValueSleepAnalysis.asleepCore.rawValue,
                    start: try! RFC3339Timestamp("2026-11-24T08:00:00Z"),
                    end: try! RFC3339Timestamp("2026-11-24T09:00:00Z"), sourceName: "HISTORICAL_TEST"))
            }
        }
        return AnchoredChanges(records: records[page] ?? [], deletedUUIDs: [], newAnchor: next)
    }
}

private final class PersonalHealthFake: HealthStorePageReading, @unchecked Sendable {
    var isHealthDataAvailable = true
    var denyAuthorization = false
    var deleteSteps = false
    var authorizationCalls = 0
    var queries = 0
    var queryError: Error?
    var failingTypes: Set<String> = []
    var wristTemperatures = [36.25]
    var beforeQuery: (() async -> Void)?
    var beforeAuthorization: (() async -> Void)?
    var requestedReadTypes: Set<HKObjectType> = []
    let stepUUID = UUID()
    private let start = try! RFC3339Timestamp("2026-11-24T08:00:00Z")
    private let end = try! RFC3339Timestamp("2026-11-24T09:00:00Z")

    func requestReadAuthorization(readTypes: Set<HKObjectType>) async throws {
        authorizationCalls += 1
        requestedReadTypes = readTypes
        await beforeAuthorization?()
        if denyAuthorization { throw CancellationError() }
    }
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?) async throws -> AnchoredChanges {
        try await anchoredChanges(for: type, anchor: anchor, limit: 100)
    }
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?, limit: Int) async throws -> AnchoredChanges {
        queries += 1
        await beforeQuery?()
        if let queryError, failingTypes.isEmpty || failingTypes.contains(type.identifier) { throw queryError }
        if deleteSteps && type.identifier == HKQuantityTypeIdentifier.stepCount.rawValue && anchor == HKQueryAnchor(fromValue: 1) {
            return AnchoredChanges(records: [], deletedUUIDs: [stepUUID], newAnchor: HKQueryAnchor(fromValue: 2))
        }
        guard anchor == nil else { return AnchoredChanges(records: [], deletedUUIDs: [], newAnchor: anchor) }
        let records: [HealthStoreRecord]
        switch type.identifier {
        case HKQuantityTypeIdentifier.stepCount.rawValue, HKQuantityTypeIdentifier.heartRate.rawValue:
            let steps = type.identifier == HKQuantityTypeIdentifier.stepCount.rawValue
            records = [.quantity(.init(uuid: steps ? stepUUID : UUID(), originalType: type.identifier,
                value: steps ? 0 : 72, unit: steps ? "count" : "count/min", start: start, end: end,
                sourceName: "PERSONAL_TEST_SOURCE", sourceDevice: "SIMULATED_WATCH"))]
        case HKQuantityTypeIdentifier.appleSleepingWristTemperature.rawValue:
            records = wristTemperatures.map { value in
                .quantity(.init(uuid: UUID(), originalType: type.identifier, value: value,
                    unit: "degC", start: start, end: end, sourceName: "PERSONAL_TEST_SOURCE", sourceDevice: "SIMULATED_WATCH"))
            }
        case HKCategoryTypeIdentifier.sleepAnalysis.rawValue:
            records = [.sleep(.init(uuid: UUID(), value: HKCategoryValueSleepAnalysis.asleepCore.rawValue,
                                   start: start, end: end, sourceName: "PERSONAL_TEST_SOURCE"))]
        case HKObjectType.workoutType().identifier:
            records = [.workout(.init(uuid: UUID(), workoutType: "walking", start: start, end: end,
                durationSec: 3600, totalEnergyKcal: 120, distanceM: 2000, averageHeartRate: 72, maxHeartRate: 100))]
        default: records = []
        }
        return AnchoredChanges(records: records, deletedUUIDs: [], newAnchor: HKQueryAnchor(fromValue: 1))
    }
}

private final class PersonalCutoffExecutor: HealthAnchoredQueryExecuting, @unchecked Sendable {
    private struct Token: HealthAnchoredQueryCancelling { func cancel() {} }
    private let lock = NSLock()
    private var values: [Date?] = []
    var dates: [Date?] { lock.withLock { values } }
    func execute(type: HKSampleType, anchor: HKQueryAnchor?, limit: Int,
                 completion: @escaping HealthAnchoredQueryCompletion) -> any HealthAnchoredQueryCancelling {
        execute(type: type, anchor: anchor, limit: limit, sampleStartDate: nil, completion: completion)
    }
    func execute(type: HKSampleType, anchor: HKQueryAnchor?, limit: Int, sampleStartDate: Date?,
                 completion: @escaping HealthAnchoredQueryCompletion) -> any HealthAnchoredQueryCancelling {
        lock.withLock { values.append(sampleStartDate) }
        completion([], [], HKQueryAnchor(fromValue: 1), nil)
        return Token()
    }
}

private actor ResultRequestCounter {
    private(set) var count = 0

    func reject() -> PhoneHTTPResult {
        count += 1
        return PhoneHTTPResult(status: 404, body: Data(#"{"error":"relay_request_rejected"}"#.utf8))
    }
}

private final class RelayAppKeys: PhoneKeyAccess, @unchecked Sendable {
    private var values: [String: Data] = [:]
    private(set) var saveCount = 0
    var refuseSave = false
    var refuseSignatureLoad = false
    var count: Int { values.count }
    func saveNew(_ data: Data, warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws {
        if refuseSave { throw RelayError.unavailableKeychain(errSecInteractionNotAllowed) }
        saveCount += 1
        values[warehouseID + purpose.rawValue + keyID] = data
    }
    func load(warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws -> Data {
        if refuseSignatureLoad && purpose == .deviceSignature { throw RelayError.unavailableKeychain(errSecInteractionNotAllowed) }
        guard let value = values[warehouseID + purpose.rawValue + keyID] else { throw RelayError.unavailableKeychain(errSecItemNotFound) }
        return value
    }
    func delete(warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws {
        values.removeValue(forKey: warehouseID + purpose.rawValue + keyID)
    }
}

private final class RelayBatchWriteFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Int?
    private var cancelRemaining: Int?

    func fail(afterSuccessfulPublishes count: Int) { lock.withLock { remaining = count } }
    func cancelTask(afterSuccessfulPublishes count: Int) { lock.withLock { cancelRemaining = count } }

    func beforePublishing(_ destination: URL) throws {
        guard UUID(uuidString: destination.deletingPathExtension().lastPathComponent) != nil else { return }
        try lock.withLock {
            if let count = cancelRemaining {
                if count == 0 {
                    cancelRemaining = nil
                    withUnsafeCurrentTask { $0?.cancel() }
                } else { cancelRemaining = count - 1 }
            }
            guard let count = remaining else { return }
            if count == 0 {
                remaining = nil
                throw PhoneOutboxError.storageUnavailable
            }
            remaining = count - 1
        }
    }
}

private struct RelayWakeHostProbe: View {
    @ObservedObject var host: ProtectedAppHost
    var body: some View {
        Color.clear.modifier(RelayForegroundPolling(model: host.model, scenePhase: .active, isFixture: false))
    }
}

/// Deliberately ignores cancellation to model a HealthKit callback that has not returned yet.
private actor SuspendedHistoricalAccessQuery {
    nonisolated let entered: XCTestExpectation
    private(set) var queries = 0
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    init(entered: XCTestExpectation) { self.entered = entered }
    func wait() async {
        queries += 1
        if queries == 1 { entered.fulfill() }
        guard !isOpen else { return }
        await withCheckedContinuation { continuations.append($0) }
    }
    func open() {
        isOpen = true
        for continuation in continuations { continuation.resume() }
        continuations = []
    }
}

private actor RelayAuthorizationSequence {
    private var calls = 0
    private let secondEntered: XCTestExpectation
    private let gate: RelayReadGate
    init(secondEntered: XCTestExpectation, gate: RelayReadGate) {
        self.secondEntered = secondEntered
        self.gate = gate
    }
    func request(_ groups: Set<HealthDataGroup>) async -> [HealthDataGroup: AuthorizationGroupState] {
        calls += 1
        if calls == 2 { secondEntered.fulfill(); await gate.wait() }
        return Dictionary(uniqueKeysWithValues: groups.map { ($0, .requested) })
    }
}

private actor RelayReadGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false
    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func open() { isOpen = true; continuation?.resume(); continuation = nil }
}

#if DEBUG
@MainActor
final class RM5QueueObservationTests: XCTestCase {
    func testResultsCollectionUsesTwoIndependentUploadSignals() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = UUID().uuidString.lowercased()
        let gate = RM5QueueObservation(session: session, directory: root, timeout: .seconds(1), testsResults: true)
        XCTAssertEqual(gate.beginCollection(groups: [.activity, .sleep]), [.activity])
        XCTAssertTrue(gate.blocksAutomaticUpload)
        let firstSignal = gate.commandURL
        try JSONSerialization.data(withJSONObject: ["session": session, "command": "upload"]).write(to: firstSignal)
        try await gate.waitForUpload()
        XCTAssertFalse(gate.blocksAutomaticUpload)
        XCTAssertEqual(gate.beginCollection(groups: [.activity, .sleep]), [.sleep])
        XCTAssertTrue(gate.blocksAutomaticUpload)
        XCTAssertNotEqual(gate.commandURL, firstSignal)
        let waiting = Task { try await gate.waitForUpload() }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(gate.blocksAutomaticUpload, "First upload signal must not release the second batch")
        try JSONSerialization.data(withJSONObject: ["session": session, "command": "upload_second"])
            .write(to: gate.commandURL, options: .atomic)
        try await waiting.value
        XCTAssertFalse(gate.blocksAutomaticUpload)
        XCTAssertEqual(gate.beginCollection(groups: [.activity, .sleep]), [])
        try gate.cleanup()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testObservationRequiresIsolatedAppAndCanonicalSession() {
        let id = UUID().uuidString.lowercased()
        XCTAssertNil(RM5QueueObservation.fromEnvironment(bundle: "local.openhealthagent.HealthBridge", environment: ["RM5_QUEUE_OBSERVATION": id]))
        XCTAssertNil(RM5QueueObservation.fromEnvironment(bundle: RM5QueueObservation.bundle, environment: ["RM5_QUEUE_OBSERVATION": "invalid"]))
        XCTAssertNotNil(RM5QueueObservation.fromEnvironment(bundle: RM5QueueObservation.bundle, environment: ["RM5_QUEUE_OBSERVATION": id]))
    }

    func testObservationWaitsForMatchingPublicSignalThenCleansIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString.lowercased()
        let gate = RM5QueueObservation(session: id, directory: root, timeout: .seconds(3))
        let waiting = Task { try await gate.waitForUpload() }
        try Data("{\"session\":".utf8).write(to: gate.commandURL)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(gate.blocksAutomaticUpload)
        try JSONSerialization.data(withJSONObject: ["session": id, "command": "upload"]).write(to: gate.commandURL, options: .atomic)
        try await waiting.value
        XCTAssertFalse(gate.blocksAutomaticUpload)
        XCTAssertTrue(FileManager.default.fileExists(atPath: gate.commandURL.path))
        try gate.cleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: gate.commandURL.path))
    }

    func testObservationTimeoutOrWrongSessionNeverReleasesUpload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for wrong in [false, true] {
            let gate = RM5QueueObservation(session: UUID().uuidString.lowercased(), directory: root, timeout: .milliseconds(100))
            if wrong { try Data("{\"session\":\"other\",\"command\":\"upload\"}".utf8).write(to: gate.commandURL) }
            do { try await gate.waitForUpload(); XCTFail("must remain held") } catch {}
            XCTAssertTrue(gate.blocksAutomaticUpload)
            try gate.cleanup()
        }
    }
}
#endif

private actor ReviewDoubleRequest: RefreshScheduling {
    private let started: XCTestExpectation
    private let gate: RelayReadGate
    private(set) var pending = false
    private(set) var submissions = 0

    init(_ started: XCTestExpectation, _ gate: RelayReadGate) {
        self.started = started
        self.gate = gate
    }
    func scheduleIfNeeded() async throws -> Bool {
        guard !pending else { return false }
        submissions += 1
        if submissions == 1 {
            started.fulfill()
            await gate.wait()
        }
        pending = true
        return true
    }
    func cancel() async { pending = false }
}
