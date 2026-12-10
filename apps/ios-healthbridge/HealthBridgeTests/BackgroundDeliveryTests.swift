import Foundation
import HealthKit
import UIKit
import XCTest
@testable import HealthBridge

@MainActor
final class BackgroundDeliveryTests: XCTestCase {
    func testConcurrentSentinelsDebounceIntoOneRunAndReleaseAfterRunnerReturns() async throws {
        let events = BackgroundTestEvents()
        let probe = BackgroundRunnerProbe(events: events)
        let f = makeFixture(events: events, runner: { await probe.run($0) })
        f.coordinator.syncRegistrations(for: [.sleep, .heart], eligible: true)
        await waitForOperations(3, in: f)
        let identifiers = f.health.observers.activeIdentifiers.sorted()
        let completed = XCTestExpectation(description: "all observer completions")
        completed.expectedFulfillmentCount = identifiers.count
        let observers = f.health.observers
        DispatchQueue.concurrentPerform(iterations: identifiers.count) { index in
            observers.send(identifier: identifiers[index]) {
                events.append("completion:\(index)")
                completed.fulfill()
            }
        }
        await fulfillment(of: [probe.entered[0]], timeout: 2)
        let triggers = await probe.triggers
        XCTAssertEqual(triggers, [.healthKitObserver])
        XCTAssertEqual(f.tasks.names, ["HealthBridge.BackgroundSync"])
        XCTAssertFalse(events.values.contains { $0.hasPrefix("completion:") })
        await probe.finish(.init(status: .completed(hasNewData: true), hasResidualWork: false))
        await fulfillment(of: [completed, f.tasks.ended], timeout: 2)
        for index in identifiers.indices {
            XCTAssertEqual(events.values.filter { $0 == "completion:\(index)" }.count, 1)
        }
        assertFinalizationFollowsRunner(events)
        XCTAssertEqual(f.tasks.endedIDs.count, 1)
    }

    func testCallbacksIncludingErrorsDuringProtectedStoreClosureStayQueued() async {
        let events = BackgroundTestEvents()
        let probe = BackgroundRunnerProbe(events: events)
        let f = makeFixture(events: events, runner: { await probe.run($0) })
        let completed = XCTestExpectation(description: "late callbacks drained")
        completed.expectedFulfillmentCount = 3
        func completion(_ label: String) -> @Sendable () -> Void {
            { events.append("completion:\(label)"); completed.fulfill() }
        }
        f.coordinator.receiveObserverUpdate(completionHandler: completion("first"), error: nil)
        await fulfillment(of: [probe.entered[0]], timeout: 2)
        // The runner remains suspended in its continuation, modelling closeProtectedStores().
        f.coordinator.receiveObserverUpdate(completionHandler: completion("late"), error: nil)
        f.coordinator.receiveObserverUpdate(completionHandler: completion("late_error"), error: BackgroundTestError.failed)
        XCTAssertFalse(events.values.contains { $0.hasPrefix("completion:") })
        XCTAssertTrue(f.tasks.endedIDs.isEmpty)
        await probe.finish(.init(status: .skippedLocked, hasResidualWork: true))
        await fulfillment(of: [completed, f.tasks.ended], timeout: 2)
        let triggers = await probe.triggers
        XCTAssertEqual(triggers.count, 1)
        assertFinalizationFollowsRunner(events)
    }

    func testSoftDeadlineThenSystemExpirationCancelsOnceAndWaitsForCleanup() async {
        await verifyExpirationRace(systemFirst: false)
    }

    func testSystemExpirationThenSoftDeadlineCancelsOnceAndWaitsForCleanup() async {
        await verifyExpirationRace(systemFirst: true)
    }

    private func verifyExpirationRace(systemFirst: Bool) async {
        let events = BackgroundTestEvents()
        let probe = BackgroundRunnerProbe(events: events)
        let f = makeFixture(events: events, deadline: .milliseconds(20), runner: { await probe.run($0) })
        let premature = XCTestExpectation(description: "no finalization before cancellation cleanup")
        premature.isInverted = true
        let completed = XCTestExpectation(description: "completion after cleanup")
        f.tasks.onEnd = { if !events.values.contains("runner_returned") { premature.fulfill() } }
        f.coordinator.receiveObserverUpdate(completionHandler: {
            if !events.values.contains("runner_returned") { premature.fulfill() }
            events.append("completion")
            completed.fulfill()
        }, error: nil)
        await fulfillment(of: [probe.entered[0]], timeout: 2)
        if systemFirst { f.tasks.expire(0) }
        await fulfillment(of: [probe.cancelled], timeout: 2)
        f.tasks.expire(0)
        f.tasks.expire(0)
        // Keep closeProtectedStores suspended past the real, injected soft deadline.
        await fulfillment(of: [premature], timeout: 0.08)
        XCTAssertEqual(probe.cancellationCount, 1)
        XCTAssertTrue(f.tasks.endedIDs.isEmpty)
        await probe.finish(.init(status: .interrupted, hasResidualWork: true))
        await fulfillment(of: [completed, f.tasks.ended], timeout: 2)
        XCTAssertEqual(events.values.filter { $0 == "completion" }.count, 1)
        XCTAssertEqual(f.tasks.endedIDs.count, 1)
        XCTAssertEqual(probe.cancellationCount, 1)
        assertFinalizationFollowsRunner(events)
    }

    func testExpirationDuringDebounceReleasesCallbacksWithoutStartingRunner() async {
        let events = BackgroundTestEvents()
        let probe = BackgroundRunnerProbe(events: events)
        let f = makeFixture(events: events, debounce: .milliseconds(50), runner: { await probe.run($0) })
        let completed = XCTestExpectation(description: "debounce cancellation completions")
        completed.expectedFulfillmentCount = 2
        for _ in 0..<2 {
            f.coordinator.receiveObserverUpdate(completionHandler: { completed.fulfill() }, error: nil)
        }
        f.tasks.expire(0)
        f.tasks.expire(0)
        await fulfillment(of: [completed, f.tasks.ended], timeout: 2)
        let triggers = await probe.triggers
        XCTAssertTrue(triggers.isEmpty)
        XCTAssertEqual(f.tasks.endedIDs.count, 1)
    }

    func testIdleObserverErrorCompletesImmediatelyWithoutBackgroundTaskOrRunner() {
        let events = BackgroundTestEvents()
        let f = makeFixture(events: events)
        f.coordinator.receiveObserverUpdate(completionHandler: { events.append("completion") }, error: BackgroundTestError.failed)
        XCTAssertEqual(events.values, ["completion"])
        XCTAssertTrue(f.tasks.names.isEmpty)
        XCTAssertTrue(f.tasks.endedIDs.isEmpty)
    }

    func testRemovingHeartStopsAndDisablesOnlyRemovedSentinels() async {
        let f = makeFixture()
        f.coordinator.syncRegistrations(for: [.sleep, .heart], eligible: true)
        await waitForOperations(3, in: f)
        f.coordinator.syncRegistrations(for: [.sleep], eligible: true)
        let heart = identifiers(for: [.heart])
        XCTAssertEqual(f.health.observers.activeIdentifiers, identifiers(for: [.sleep]))
        for identifier in heart { XCTAssertEqual(f.health.observers.stopCount(for: identifier), 1) }
        await waitForOperations(5, in: f)
        let enabled = await f.health.registrations.enabledIdentifiers
        let operations = await f.health.registrations.operations
        XCTAssertEqual(enabled, identifiers(for: [.sleep]))
        XCTAssertEqual(Set(operations.suffix(2)), Set(heart.map { "disable:\($0)" }))
        XCTAssertEqual(f.health.observers.executeCount(for: HKCategoryTypeIdentifier.sleepAnalysis.rawValue), 1)
        XCTAssertTrue(f.selection.backgroundDeliveryEligible)
    }

    func testSupersededDiffStillDisablesPreviouslyEnabledTypes() async {
        let f = makeFixture()
        f.coordinator.syncRegistrations(for: [.sleep, .heart], eligible: true)
        await waitForOperations(3, in: f)
        f.coordinator.syncRegistrations(for: [.sleep], eligible: true)
        f.coordinator.syncRegistrations(for: [.sleep, .body], eligible: true)
        await waitForOperations(6, in: f)
        let enabled = await f.health.registrations.enabledIdentifiers
        XCTAssertEqual(enabled, identifiers(for: [.sleep, .body]))
        XCTAssertEqual(f.health.observers.activeIdentifiers, identifiers(for: [.sleep, .body]))
    }

    func testDisableAllWinsOverInFlightEnableAndStopsHandlesImmediately() async {
        let f = makeFixture()
        let gate = BackgroundTestGate()
        await f.health.registrations.blockNextEnable(on: gate)
        f.coordinator.syncRegistrations(for: [.sleep, .heart], eligible: true)
        await fulfillment(of: [gate.entered], timeout: 2)
        let stopped = XCTestExpectation(description: "queries stopped synchronously")
        f.health.observers.notifyWhenStopped(3, expectation: stopped)
        let disabled = XCTestExpectation(description: "global deregistration finished")
        Task { await f.coordinator.disableAll(); disabled.fulfill() }
        await fulfillment(of: [stopped], timeout: 2)
        XCTAssertTrue(f.health.observers.activeIdentifiers.isEmpty)
        XCTAssertFalse(f.selection.backgroundDeliveryEligible)
        let inFlightOperations = await f.health.registrations.operations
        XCTAssertFalse(inFlightOperations.contains("disableAll"))
        await gate.open()
        await fulfillment(of: [disabled], timeout: 2)
        let enabled = await f.health.registrations.enabledIdentifiers
        let operations = await f.health.registrations.operations
        XCTAssertTrue(enabled.isEmpty)
        XCTAssertEqual(operations, ["enable:\(HKCategoryTypeIdentifier.sleepAnalysis.rawValue)", "disableAll"])
    }

    func testLaterReadditionWinsOverInFlightTypeDisable() async {
        let f = makeFixture()
        f.coordinator.syncRegistrations(for: [.sleep, .heart], eligible: true)
        await waitForOperations(3, in: f)
        let gate = BackgroundTestGate()
        await f.health.registrations.blockNextDisable(on: gate)
        f.coordinator.syncRegistrations(for: [.sleep], eligible: true)
        await fulfillment(of: [gate.entered], timeout: 2)
        f.coordinator.syncRegistrations(for: [.sleep, .heart], eligible: true)
        await gate.open()
        await waitForOperations(5, in: f)
        let enabled = await f.health.registrations.enabledIdentifiers
        XCTAssertEqual(enabled, identifiers(for: [.sleep, .heart]))
        XCTAssertEqual(f.health.observers.activeIdentifiers, identifiers(for: [.sleep, .heart]))
    }

    func testRemovingTypeWhileEnableIsInFlightDisablesItsLateRegistration() async throws {
        let f = makeFixture()
        let gate = BackgroundTestGate()
        await f.health.registrations.blockNextEnable(on: gate)
        f.coordinator.syncRegistrations(for: [.heart], eligible: true)
        await fulfillment(of: [gate.entered], timeout: 2)
        f.coordinator.syncRegistrations(for: [.sleep], eligible: true)
        XCTAssertEqual(f.health.observers.activeIdentifiers, identifiers(for: [.sleep]))
        await gate.open()
        await waitForOperations(3, in: f)
        let enabled = await f.health.registrations.enabledIdentifiers
        let operations = await f.health.registrations.operations
        let removed = try XCTUnwrap(HealthDataCatalog.backgroundSentinels(for: [.heart]).first?.sampleType.identifier)
        XCTAssertEqual(enabled, identifiers(for: [.sleep]))
        XCTAssertEqual(operations, ["enable:\(removed)", "disable:\(removed)",
            "enable:\(HKCategoryTypeIdentifier.sleepAnalysis.rawValue)"])
    }

    func testLaterEligibleRegistrationRunsAfterInFlightGlobalDisable() async {
        let f = makeFixture()
        f.coordinator.syncRegistrations(for: [.body], eligible: true)
        await waitForOperations(1, in: f)
        let gate = BackgroundTestGate()
        await f.health.registrations.blockNextDisableAll(on: gate)
        let disabled = XCTestExpectation(description: "superseded global disable returned")
        Task { await f.coordinator.disableAll(); disabled.fulfill() }
        await fulfillment(of: [gate.entered], timeout: 2)
        f.coordinator.syncRegistrations(for: [.heart], eligible: true)
        await gate.open()
        await fulfillment(of: [disabled], timeout: 2)
        await waitForOperations(4, in: f)
        let enabled = await f.health.registrations.enabledIdentifiers
        XCTAssertEqual(enabled, identifiers(for: [.heart]))
        XCTAssertEqual(f.health.observers.activeIdentifiers, identifiers(for: [.heart]))
        XCTAssertTrue(f.selection.backgroundDeliveryEligible)
    }

    func testIneligibleOutcomeDeregistersBeforeDrainingCallbacksArrivingDuringDisableAll() async {
        let events = BackgroundTestEvents()
        let f = makeFixture(events: events, runner: { _ in
            events.append("runner_returned")
            return .init(status: .skippedIneligible(shouldDeregister: true), hasResidualWork: false)
        })
        f.coordinator.syncRegistrations(for: [.sleep], eligible: true)
        await waitForOperations(1, in: f)
        let gate = BackgroundTestGate()
        await f.health.registrations.blockNextDisableAll(on: gate)
        let completed = XCTestExpectation(description: "all callbacks after deregistration")
        completed.expectedFulfillmentCount = 3
        let completion: @Sendable () -> Void = { events.append("completion"); completed.fulfill() }
        f.coordinator.receiveObserverUpdate(completionHandler: completion, error: nil)
        await fulfillment(of: [gate.entered], timeout: 2)
        f.coordinator.receiveObserverUpdate(completionHandler: completion, error: nil)
        f.coordinator.receiveObserverUpdate(completionHandler: completion, error: BackgroundTestError.failed)
        XCTAssertFalse(events.values.contains("completion"))
        XCTAssertTrue(f.tasks.endedIDs.isEmpty)
        XCTAssertFalse(f.selection.backgroundDeliveryEligible)
        XCTAssertTrue(f.health.observers.activeIdentifiers.isEmpty)
        await gate.open()
        await fulfillment(of: [completed, f.tasks.ended], timeout: 2)
        let enabled = await f.health.registrations.enabledIdentifiers
        XCTAssertTrue(enabled.isEmpty)
        let disableIndex = events.values.firstIndex(of: "disableAll")
        let completionIndex = events.values.firstIndex(of: "completion")
        XCTAssertNotNil(disableIndex)
        XCTAssertNotNil(completionIndex)
        XCTAssertLessThan(disableIndex ?? .max, completionIndex ?? .min)
        assertFinalizationFollowsRunner(events)
    }

    func testOtherOutcomesDoNotDeregisterHealthySubscriptions() async {
        let statuses: [BackgroundSyncOutcome.Status] = [.completed(hasNewData: false), .skippedLocked, .skippedBusy,
            .interrupted, .failed, .skippedIneligible(shouldDeregister: false)]
        for status in statuses {
            let f = makeFixture(runner: { _ in .init(status: status, hasResidualWork: true) })
            f.coordinator.syncRegistrations(for: [.sleep], eligible: true)
            await waitForOperations(1, in: f)
            f.coordinator.receiveObserverUpdate(completionHandler: {}, error: nil)
            await fulfillment(of: [f.tasks.ended], timeout: 2)
            XCTAssertTrue(f.selection.backgroundDeliveryEligible)
            let enabled = await f.health.registrations.enabledIdentifiers
            let operations = await f.health.registrations.operations
            XCTAssertEqual(enabled, identifiers(for: [.sleep]))
            XCTAssertEqual(operations.count, 1)
        }
    }

    func testLaunchObserversRequireMirrorNonemptyCoreAndAllCoreAuthorization() async throws {
        let cases: [(Bool, Set<HealthDataGroup>, Set<HealthDataGroup>, Bool)] = [
            (false, HealthDataGroup.coreGroups, HealthDataGroup.coreGroups, false),
            (true, [.sleep, .heart], [.sleep], false),
            (true, [.optionalEnhanced], [.optionalEnhanced], false),
            (true, [.sleep, .optionalEnhanced], [.sleep], true),
            (true, HealthDataGroup.coreGroups, HealthDataGroup.coreGroups, true),
        ]
        for (mirror, selected, requested, installs) in cases {
            let f = makeFixture()
            try f.selection.saveSelectedGroups(selected)
            f.selection.markAuthorizationRequested(requested)
            f.selection.setBackgroundDeliveryEligible(mirror)
            f.coordinator.installLaunchObserversIfEligible()
            let expected = installs ? identifiers(for: selected.intersection(HealthDataGroup.coreGroups)) : []
            // Mounting is synchronous; no actor yield or protected-store preparation is needed.
            XCTAssertEqual(f.health.observers.activeIdentifiers, expected)
            if installs {
                await waitForOperations(expected.count, in: f)
                let frequencies = await f.health.registrations.enabledFrequencies
                XCTAssertEqual(frequencies, Dictionary(uniqueKeysWithValues:
                    HealthDataCatalog.backgroundSentinels(for: selected.intersection(HealthDataGroup.coreGroups))
                        .map { ($0.sampleType.identifier, $0.frequency) }))
            }
        }
    }

    func testIneligibleSyncAndSynchronousDisableClearMirrorAndQueriesBeforeAwaiting() async {
        for useEligibility in [true, false] {
            let f = makeFixture()
            f.coordinator.syncRegistrations(for: [.sleep, .heart], eligible: true)
            await waitForOperations(3, in: f)
            if useEligibility { f.coordinator.syncRegistrations(for: HealthDataGroup.coreGroups, eligible: false) }
            else { f.coordinator.requestDisableAll() }
            XCTAssertFalse(f.selection.backgroundDeliveryEligible)
            XCTAssertTrue(f.health.observers.activeIdentifiers.isEmpty)
            await waitForOperations(4, in: f)
            let enabled = await f.health.registrations.enabledIdentifiers
            XCTAssertTrue(enabled.isEmpty)
        }
    }

    func testDisableAllFailureRetainsNoLocalQueriesAndCanBeRetried() async {
        let f = makeFixture()
        f.coordinator.syncRegistrations(for: [.sleep], eligible: true)
        await waitForOperations(1, in: f)
        await f.health.registrations.setDisableAllFailure(true)
        await f.coordinator.disableAll()
        XCTAssertFalse(f.selection.backgroundDeliveryEligible)
        XCTAssertTrue(f.health.observers.activeIdentifiers.isEmpty)
        await f.health.registrations.setDisableAllFailure(false)
        await f.coordinator.disableAll()
        let enabled = await f.health.registrations.enabledIdentifiers
        let operations = await f.health.registrations.operations
        XCTAssertTrue(enabled.isEmpty)
        XCTAssertEqual(operations.filter { $0 == "disableAll" }.count, 2)
    }

    func testStaleExpirationCannotCancelTheNextRun() async {
        let events = BackgroundTestEvents()
        let secondEntry = XCTestExpectation(description: "second runner entered")
        let probe = BackgroundRunnerProbe(events: events, secondEntry: secondEntry)
        let f = makeFixture(events: events, runner: { await probe.run($0) })
        f.tasks.ended.expectedFulfillmentCount = 2
        let first = XCTestExpectation(description: "first completion")
        f.coordinator.receiveObserverUpdate(completionHandler: { first.fulfill() }, error: nil)
        await fulfillment(of: [probe.entered[0]], timeout: 2)
        await probe.finish(.init(status: .completed(hasNewData: false), hasResidualWork: false))
        await fulfillment(of: [first], timeout: 2)
        let second = XCTestExpectation(description: "second completion")
        f.coordinator.receiveObserverUpdate(completionHandler: { second.fulfill() }, error: nil)
        await fulfillment(of: [secondEntry], timeout: 2)
        probe.cancelled.isInverted = true
        f.tasks.expire(0)
        await fulfillment(of: [probe.cancelled], timeout: 0.03)
        XCTAssertEqual(probe.cancellationCount, 0)
        await probe.finish(.init(status: .completed(hasNewData: false), hasResidualWork: false))
        await fulfillment(of: [second, f.tasks.ended], timeout: 2)
        XCTAssertEqual(f.tasks.endedIDs.count, 2)
    }

    private func makeFixture(events: BackgroundTestEvents = BackgroundTestEvents(),
                             debounce: Duration = .milliseconds(20), deadline: Duration = .seconds(1),
                             runner: @escaping BackgroundSyncRunner = { _ in
                                 .init(status: .completed(hasNewData: false), hasResidualWork: false)
                             }) -> BackgroundFixture {
        let suite = "BackgroundDeliveryTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let selection = HealthSelectionStore(userDefaults: defaults)
        let health = BackgroundHealthStoreMock(events: events)
        let tasks = BackgroundTestTasks(events: events)
        let coordinator = BackgroundDeliveryCoordinator(healthStore: health, selectionStore: selection,
            backgroundTasks: tasks, debounceDuration: debounce, softDeadlineDuration: deadline, runner: runner)
        addTeardownBlock {
            await health.registrations.openAllGates()
            await coordinator.disableAll()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        return BackgroundFixture(coordinator: coordinator, health: health, selection: selection, tasks: tasks)
    }

    private func waitForOperations(_ count: Int, in fixture: BackgroundFixture) async {
        let reached = XCTestExpectation(description: "registration operation count \(count)")
        await fixture.health.registrations.notifyWhenOperationCount(count, expectation: reached)
        await fulfillment(of: [reached], timeout: 2)
    }

    private func identifiers(for groups: Set<HealthDataGroup>) -> Set<String> {
        Set(HealthDataCatalog.backgroundSentinels(for: groups).map(\.sampleType.identifier))
    }

    private func assertFinalizationFollowsRunner(_ events: BackgroundTestEvents) {
        let values = events.values
        let returned = values.firstIndex(of: "runner_returned")
        XCTAssertNotNil(returned)
        for (index, event) in values.enumerated() where event.hasPrefix("completion") || event == "end" {
            XCTAssertGreaterThan(index, returned ?? .max)
        }
        XCTAssertEqual(values.last, "end")
    }
}

private struct BackgroundFixture {
    let coordinator: BackgroundDeliveryCoordinator
    let health: BackgroundHealthStoreMock
    let selection: HealthSelectionStore
    let tasks: BackgroundTestTasks
}

private final class BackgroundTestEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []
    var values: [String] { lock.withLock { events } }
    func append(_ value: String) { lock.withLock { events.append(value) } }
}

private actor BackgroundTestGate {
    nonisolated let entered = XCTestExpectation(description: "async operation suspended")
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false
    func wait() async {
        entered.fulfill()
        if !isOpen { await withCheckedContinuation { continuation = $0 } }
    }
    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}

private actor BackgroundRunnerProbe {
    nonisolated let entered: [XCTestExpectation]
    nonisolated let cancelled = XCTestExpectation(description: "runner cancellation requested")
    nonisolated let events: BackgroundTestEvents
    private var continuation: CheckedContinuation<BackgroundSyncOutcome, Never>?
    private(set) var triggers: [BackgroundSyncTrigger] = []
    nonisolated var cancellationCount: Int { events.values.filter { $0 == "cancel" }.count }

    init(events: BackgroundTestEvents, secondEntry: XCTestExpectation? = nil) {
        self.events = events
        entered = [XCTestExpectation(description: "runner entered")] + (secondEntry.map { [$0] } ?? [])
        cancelled.assertForOverFulfill = true
    }

    func run(_ trigger: BackgroundSyncTrigger) async -> BackgroundSyncOutcome {
        triggers.append(trigger)
        let entry = entered[triggers.count - 1]
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation = $0; entry.fulfill() }
        } onCancel: {
            self.events.append("cancel")
            self.cancelled.fulfill()
        }
        events.append("runner_returned")
        return outcome
    }

    func finish(_ outcome: BackgroundSyncOutcome) {
        continuation?.resume(returning: outcome)
        continuation = nil
    }
}

@MainActor
private final class BackgroundTestTasks: BackgroundTaskControlling {
    let ended = XCTestExpectation(description: "background task ended")
    let events: BackgroundTestEvents
    var names: [String] = []
    var endedIDs: [UIBackgroundTaskIdentifier] = []
    var handlers: [@Sendable () -> Void] = []
    var onEnd: (() -> Void)?
    init(events: BackgroundTestEvents) { self.events = events; ended.assertForOverFulfill = true }
    func beginBackgroundTask(withName name: String, expirationHandler: @escaping @Sendable () -> Void) -> UIBackgroundTaskIdentifier {
        names.append(name)
        handlers.append(expirationHandler)
        return UIBackgroundTaskIdentifier(rawValue: names.count)
    }
    func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) {
        onEnd?()
        endedIDs.append(identifier)
        events.append("end")
        ended.fulfill()
    }
    func expire(_ index: Int) { handlers[index]() }
}

private final class BackgroundHealthStoreMock: HealthBackgroundDelivering, @unchecked Sendable {
    let observers = BackgroundObserverLedger()
    let registrations: BackgroundRegistrationProbe
    init(events: BackgroundTestEvents) { registrations = BackgroundRegistrationProbe(events: events) }
    func executeObserver(for sampleType: HKSampleType,
        updateHandler: @escaping @Sendable (@escaping @Sendable () -> Void, (any Error)?) -> Void
    ) -> any HealthObserverQueryCancelling {
        observers.install(identifier: sampleType.identifier, handler: updateHandler)
    }
    func enableBackgroundDelivery(for sampleType: HKSampleType, frequency: HKUpdateFrequency) async throws {
        try await registrations.enable(sampleType.identifier, frequency: frequency)
    }
    func disableBackgroundDelivery(for sampleType: HKSampleType) async throws { await registrations.disable(sampleType.identifier) }
    func disableAllBackgroundDelivery() async throws { try await registrations.disableAll() }
}

private final class BackgroundObserverLedger: @unchecked Sendable {
    typealias Handler = @Sendable (@escaping @Sendable () -> Void, (any Error)?) -> Void
    private let lock = NSLock()
    private var handlers: [String: Handler] = [:]
    private var active: Set<String> = []
    private var starts: [String: Int] = [:]
    private var stops: [String: Int] = [:]
    private var stoppedExpectation: (Int, XCTestExpectation)?
    var activeIdentifiers: Set<String> { lock.withLock { active } }
    func stopCount(for identifier: String) -> Int { lock.withLock { stops[identifier, default: 0] } }
    func executeCount(for identifier: String) -> Int { lock.withLock { starts[identifier, default: 0] } }
    func notifyWhenStopped(_ count: Int, expectation: XCTestExpectation) {
        lock.withLock { stoppedExpectation = (count, expectation) }
    }
    func install(identifier: String, handler: @escaping Handler) -> any HealthObserverQueryCancelling {
        lock.withLock {
            active.insert(identifier)
            handlers[identifier] = handler
            starts[identifier, default: 0] += 1
        }
        return BackgroundObserverToken { [self] in
            lock.withLock {
                active.remove(identifier)
                stops[identifier, default: 0] += 1
                if let (count, expectation) = stoppedExpectation, stops.values.reduce(0, +) >= count {
                    stoppedExpectation = nil
                    expectation.fulfill()
                }
            }
        }
    }
    func send(identifier: String, completion: @escaping @Sendable () -> Void) {
        let handler = lock.withLock { handlers[identifier] }
        handler?(completion, nil)
    }
}

private struct BackgroundObserverToken: HealthObserverQueryCancelling {
    let stop: @Sendable () -> Void
    init(_ stop: @escaping @Sendable () -> Void) { self.stop = stop }
    func cancel() { stop() }
}

private actor BackgroundRegistrationProbe {
    private let events: BackgroundTestEvents
    private var enabled: [String: HKUpdateFrequency] = [:]
    private(set) var operations: [String] = []
    private var enableGate: BackgroundTestGate?
    private var disableGate: BackgroundTestGate?
    private var disableAllGate: BackgroundTestGate?
    private var gates: [BackgroundTestGate] = []
    private var disableAllFailure = false
    private var waiters: [(Int, XCTestExpectation)] = []
    var enabledIdentifiers: Set<String> { Set(enabled.keys) }
    var enabledFrequencies: [String: HKUpdateFrequency] { enabled }
    init(events: BackgroundTestEvents) { self.events = events }
    func blockNextEnable(on gate: BackgroundTestGate) { enableGate = gate; gates.append(gate) }
    func blockNextDisable(on gate: BackgroundTestGate) { disableGate = gate; gates.append(gate) }
    func blockNextDisableAll(on gate: BackgroundTestGate) { disableAllGate = gate; gates.append(gate) }
    func setDisableAllFailure(_ enabled: Bool) { disableAllFailure = enabled }
    func openAllGates() async { for gate in gates { await gate.open() } }
    func notifyWhenOperationCount(_ count: Int, expectation: XCTestExpectation) {
        if operations.count >= count { expectation.fulfill() }
        else { waiters.append((count, expectation)) }
    }
    private func record(_ operation: String) {
        operations.append(operation)
        events.append(operation)
        let ready = waiters.filter { operations.count >= $0.0 }
        waiters.removeAll { operations.count >= $0.0 }
        for (_, expectation) in ready { expectation.fulfill() }
    }
    func enable(_ identifier: String, frequency: HKUpdateFrequency) async throws {
        let gate = enableGate
        enableGate = nil
        await gate?.wait()
        enabled[identifier] = frequency
        record("enable:\(identifier)")
    }
    func disable(_ identifier: String) async {
        let gate = disableGate
        disableGate = nil
        await gate?.wait()
        enabled.removeValue(forKey: identifier)
        record("disable:\(identifier)")
    }
    func disableAll() async throws {
        let gate = disableAllGate
        disableAllGate = nil
        await gate?.wait()
        record("disableAll")
        if disableAllFailure { throw BackgroundTestError.failed }
        enabled.removeAll()
    }
}

private enum BackgroundTestError: Error { case failed }
