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
        await waitForRegistrations(in: f)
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
        let f = makeFixture(events: events, debounce: .zero, deadline: .milliseconds(20), runner: { await probe.run($0) })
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
        await fulfillment(of: [f.tasks.began], timeout: 2)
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

    func testSoftDeadlineAlsoBoundsTheDebouncePhase() async {
        let events = BackgroundTestEvents()
        let probe = BackgroundRunnerProbe(events: events)
        let f = makeFixture(events: events, debounce: .milliseconds(50), deadline: .milliseconds(20),
                            runner: { await probe.run($0) })
        let completed = XCTestExpectation(description: "debounce soft deadline completion")
        f.coordinator.receiveObserverUpdate(completionHandler: { completed.fulfill() }, error: nil)
        await fulfillment(of: [completed, f.tasks.ended], timeout: 2)
        let triggers = await probe.triggers
        XCTAssertTrue(triggers.isEmpty)
        XCTAssertEqual(f.tasks.endedIDs.count, 1)
    }

    func testNormalEventDuringErrorBarrierKeepsItsCompletionAndRunsInTheNextCycle() async {
        let events = BackgroundTestEvents()
        let barrier = BackgroundTestGate()
        let probe = BackgroundRunnerProbe(events: events)
        let f = makeFixture(events: events, debounce: .zero, closeBarrier: {
            await barrier.wait()
            events.append("storesClosed")
        }, runner: { await probe.run($0) })
        f.tasks.ended.expectedFulfillmentCount = 2
        let errorCompleted = expectation(description: "error released after barrier")
        let normalCompleted = expectation(description: "normal event released after its runner")
        f.coordinator.receiveObserverUpdate(completionHandler: {
            events.append("errorCompletion"); errorCompleted.fulfill()
        }, error: BackgroundTestError.failed)
        await fulfillment(of: [barrier.entered], timeout: 2)
        let triggersBefore = await probe.triggers
        XCTAssertTrue(triggersBefore.isEmpty)
        XCTAssertTrue(f.tasks.endedIDs.isEmpty)
        let coordinator = f.coordinator
        await Task.detached {
            coordinator.receiveObserverUpdate(completionHandler: {
                events.append("normalCompletion"); normalCompleted.fulfill()
            }, error: nil)
        }.value
        await barrier.open()
        await fulfillment(of: [errorCompleted, probe.entered[0]], timeout: 2)
        XCTAssertEqual(Array(events.values.prefix(3)), ["storesClosed", "errorCompletion", "end"])
        XCTAssertFalse(events.values.contains("normalCompletion"))
        await probe.finish(.init(status: .completed(hasNewData: true), hasResidualWork: false))
        await fulfillment(of: [normalCompleted, f.tasks.ended], timeout: 2)
        let triggers = await probe.triggers
        XCTAssertEqual(triggers, [.healthKitObserver])
        XCTAssertEqual(f.tasks.endedIDs.count, 2)
        XCTAssertEqual(events.values.filter { $0 == "errorCompletion" }.count, 1)
        XCTAssertEqual(events.values.filter { $0 == "normalCompletion" }.count, 1)
    }

    func testStaleLaunchMirrorMountsObserversButNeverEnablesBeforeIneligibleCleanup() async throws {
        let f = makeFixture(debounce: .zero, runner: { _ in
            .init(status: .skippedIneligible(shouldDeregister: true), hasResidualWork: true)
        })
        try f.selection.saveSelectedGroups([.sleep])
        f.selection.markAuthorizationRequested([.sleep])
        f.selection.setBackgroundDeliveryState(.enabled)
        f.coordinator.installLaunchObserversIfEligible()
        XCTAssertEqual(f.health.observers.activeIdentifiers, identifiers(for: [.sleep]))
        await waitForRegistrations(in: f)
        let launchOperations = await f.health.registrations.operations
        XCTAssertTrue(launchOperations.isEmpty)
        let completed = expectation(description: "stale launch cleaned before callback")
        f.health.observers.send(identifier: HKCategoryTypeIdentifier.sleepAnalysis.rawValue) { completed.fulfill() }
        await fulfillment(of: [completed, f.tasks.ended], timeout: 2)
        let operations = await f.health.registrations.operations
        XCTAssertEqual(operations, ["disableAll"])
        XCTAssertEqual(f.selection.backgroundDeliveryState, .clean)
        XCTAssertTrue(f.health.observers.activeIdentifiers.isEmpty)
    }

    func testRemovingHeartStopsAndDisablesOnlyRemovedSentinels() async {
        let f = makeFixture()
        f.coordinator.syncRegistrations(for: [.sleep, .heart], eligible: true)
        await waitForRegistrations(in: f)
        f.coordinator.syncRegistrations(for: [.sleep], eligible: true)
        let heart = identifiers(for: [.heart])
        XCTAssertEqual(f.health.observers.activeIdentifiers, identifiers(for: [.sleep]))
        for identifier in heart { XCTAssertEqual(f.health.observers.stopCount(for: identifier), 1) }
        await waitForRegistrations(in: f)
        let enabled = await f.health.registrations.enabledIdentifiers
        let operations = await f.health.registrations.operations
        XCTAssertEqual(enabled, identifiers(for: [.sleep]))
        XCTAssertEqual(Set(operations.suffix(heart.count)), Set(heart.map { "disable:\($0)" }))
        XCTAssertEqual(f.health.observers.executeCount(for: HKCategoryTypeIdentifier.sleepAnalysis.rawValue), 1)
        XCTAssertTrue(f.selection.backgroundDeliveryEligible)
    }

    func testSupersededDiffStillDisablesPreviouslyEnabledTypes() async {
        let f = makeFixture()
        f.coordinator.syncRegistrations(for: [.sleep, .heart], eligible: true)
        await waitForRegistrations(in: f)
        f.coordinator.syncRegistrations(for: [.sleep], eligible: true)
        f.coordinator.syncRegistrations(for: [.sleep, .body], eligible: true)
        await waitForRegistrations(in: f)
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
        XCTAssertEqual(operations.filter { $0.hasPrefix("enable:") }, ["enable:\(HKCategoryTypeIdentifier.sleepAnalysis.rawValue)"])
        XCTAssertEqual(operations.last, "disableAll")
    }

    func testLaterReadditionWinsOverInFlightTypeDisable() async {
        let f = makeFixture()
        f.coordinator.syncRegistrations(for: [.sleep, .heart], eligible: true)
        await waitForRegistrations(in: f)
        let gate = BackgroundTestGate()
        await f.health.registrations.blockNextDisable(on: gate, identifier: identifiers(for: [.heart]).sorted().first)
        f.coordinator.syncRegistrations(for: [.sleep], eligible: true)
        await fulfillment(of: [gate.entered], timeout: 2)
        f.coordinator.syncRegistrations(for: [.sleep, .heart], eligible: true)
        await gate.open()
        await waitForRegistrations(in: f)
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
        await waitForRegistrations(in: f)
        let enabled = await f.health.registrations.enabledIdentifiers
        let operations = await f.health.registrations.operations
        let removed = try XCTUnwrap(HealthDataCatalog.backgroundSentinels(for: [.heart]).first?.sampleType.identifier)
        XCTAssertEqual(enabled, identifiers(for: [.sleep]))
        XCTAssertEqual(operations.filter { $0.hasPrefix("enable:") },
            ["enable:\(removed)", "enable:\(HKCategoryTypeIdentifier.sleepAnalysis.rawValue)"])
        XCTAssertTrue(operations.contains("disable:\(removed)"))
        XCTAssertLessThan(operations.firstIndex(of: "enable:\(removed)") ?? .max,
                          operations.firstIndex(of: "disable:\(removed)") ?? .min)
    }

    func testLaterEligibleRegistrationRunsAfterInFlightGlobalDisable() async {
        let f = makeFixture()
        f.coordinator.syncRegistrations(for: [.body], eligible: true)
        await waitForRegistrations(in: f)
        let gate = BackgroundTestGate()
        await f.health.registrations.blockNextDisableAll(on: gate)
        let disabled = XCTestExpectation(description: "superseded global disable returned")
        Task { await f.coordinator.disableAll(); disabled.fulfill() }
        await fulfillment(of: [gate.entered], timeout: 2)
        f.coordinator.syncRegistrations(for: [.heart], eligible: true)
        await gate.open()
        await fulfillment(of: [disabled], timeout: 2)
        await waitForRegistrations(in: f)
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
        await waitForRegistrations(in: f)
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
            await waitForRegistrations(in: f)
            f.coordinator.receiveObserverUpdate(completionHandler: {}, error: nil)
            await fulfillment(of: [f.tasks.ended], timeout: 2)
            XCTAssertTrue(f.selection.backgroundDeliveryEligible)
            let enabled = await f.health.registrations.enabledIdentifiers
            let operations = await f.health.registrations.operations
            XCTAssertEqual(enabled, identifiers(for: [.sleep]))
            XCTAssertFalse(operations.contains("disableAll"))
            XCTAssertEqual(operations.count, identifiers(for: HealthDataGroup.coreGroups).count)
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
            f.selection.setBackgroundDeliveryState(mirror ? .enabled : .clean)
            f.coordinator.installLaunchObserversIfEligible()
            let expected = installs ? identifiers(for: selected.intersection(HealthDataGroup.coreGroups)) : []
            // Mounting is synchronous; no actor yield or protected-store preparation is needed.
            XCTAssertEqual(f.health.observers.activeIdentifiers, expected)
            if installs {
                await waitForRegistrations(in: f)
                let launchOperations = await f.health.registrations.operations
                XCTAssertTrue(launchOperations.isEmpty, "defaults cannot authorize healthd enable or disable")
                f.coordinator.syncRegistrations(for: selected.intersection(HealthDataGroup.coreGroups), eligible: true)
                await waitForRegistrations(in: f)
                let frequencies = await f.health.registrations.enabledFrequencies
                XCTAssertEqual(frequencies, Dictionary(uniqueKeysWithValues:
                    HealthDataCatalog.backgroundSentinels(for: selected.intersection(HealthDataGroup.coreGroups))
                        .map { ($0.sampleType.identifier, $0.frequency) }))
            } else {
                XCTAssertEqual(f.selection.backgroundDeliveryState, mirror ? .disablePending : .clean)
                await waitForRegistrations(in: f)
                let operations = await f.health.registrations.operations
                XCTAssertEqual(operations, mirror ? ["disableAll"] : [])
                XCTAssertEqual(f.selection.backgroundDeliveryState, .clean)
            }
        }
    }

    func testIneligibleSyncAndSynchronousDisableClearMirrorAndQueriesBeforeAwaiting() async {
        for useEligibility in [true, false] {
            let f = makeFixture()
            f.coordinator.syncRegistrations(for: [.sleep, .heart], eligible: true)
            await waitForRegistrations(in: f)
            if useEligibility { f.coordinator.syncRegistrations(for: HealthDataGroup.coreGroups, eligible: false) }
            else { f.coordinator.requestDisableAll() }
            XCTAssertFalse(f.selection.backgroundDeliveryEligible)
            XCTAssertTrue(f.health.observers.activeIdentifiers.isEmpty)
            await waitForRegistrations(in: f)
            let enabled = await f.health.registrations.enabledIdentifiers
            XCTAssertTrue(enabled.isEmpty)
        }
    }

    func testDisableAllFailureRetainsNoLocalQueriesAndCanBeRetried() async {
        let f = makeFixture()
        f.coordinator.syncRegistrations(for: [.sleep], eligible: true)
        await waitForRegistrations(in: f)
        await f.health.registrations.setDisableAllFailure(true)
        await f.coordinator.disableAll()
        XCTAssertFalse(f.selection.backgroundDeliveryEligible)
        XCTAssertTrue(f.selection.backgroundDeliveryDisablePending)
        XCTAssertTrue(f.health.observers.activeIdentifiers.isEmpty)
        await f.health.registrations.setDisableAllFailure(false)
        await f.coordinator.disableAll()
        let enabled = await f.health.registrations.enabledIdentifiers
        let operations = await f.health.registrations.operations
        XCTAssertTrue(enabled.isEmpty)
        XCTAssertFalse(f.selection.backgroundDeliveryDisablePending)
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

    func testStaleIneligibleRunnerDoesNotRevokeReactivatedSubscriptions() async {
        let events = BackgroundTestEvents()
        let probe = BackgroundRunnerProbe(events: events)
        let f = makeFixture(events: events, runner: { await probe.run($0) })
        f.coordinator.syncRegistrations(for: [.sleep], eligible: true)
        await waitForRegistrations(in: f)
        let completed = XCTestExpectation(description: "old cycle completion")
        f.health.observers.send(identifier: HKCategoryTypeIdentifier.sleepAnalysis.rawValue) { completed.fulfill() }
        await fulfillment(of: [probe.entered[0]], timeout: 2)
        f.coordinator.syncRegistrations(for: [.heart], eligible: true)
        await waitForRegistrations(in: f)
        let before = await f.health.registrations.operations
        await probe.finish(.init(status: .skippedIneligible(shouldDeregister: true), hasResidualWork: false))
        await fulfillment(of: [completed, f.tasks.ended], timeout: 2)
        let after = await f.health.registrations.operations
        let enabled = await f.health.registrations.enabledIdentifiers
        XCTAssertEqual(after, before)
        XCTAssertEqual(enabled, identifiers(for: [.heart]))
        XCTAssertEqual(f.health.observers.activeIdentifiers, identifiers(for: [.heart]))
        XCTAssertTrue(f.selection.backgroundDeliveryEligible)
    }

    func testSelfHealFollowsSupersedingDisableAllUntilTheRealDeregistrationCompletes() async {
        let events = BackgroundTestEvents()
        let f = makeFixture(events: events, runner: { _ in
            events.append("runner_returned")
            return .init(status: .skippedIneligible(shouldDeregister: true), hasResidualWork: false)
        })
        let enable = BackgroundTestGate()
        let deregister = BackgroundTestGate()
        await f.health.registrations.blockNextEnable(on: enable)
        await f.health.registrations.blockNextDisableAll(on: deregister)
        f.coordinator.syncRegistrations(for: [.sleep], eligible: true)
        await fulfillment(of: [enable.entered], timeout: 2)
        let stopped = XCTestExpectation(description: "self-heal queued first disableAll")
        f.health.observers.notifyWhenStopped(1, expectation: stopped)
        let completed = XCTestExpectation(description: "completion after replacement disableAll")
        let premature = XCTestExpectation(description: "replacement deregistration still pending")
        premature.isInverted = true
        f.health.observers.send(identifier: HKCategoryTypeIdentifier.sleepAnalysis.rawValue) {
            if !events.values.contains("deregister_released") { premature.fulfill() }
            events.append("completion"); completed.fulfill()
        }
        await fulfillment(of: [stopped], timeout: 2)
        // Supersede the self-heal's queued disableAll before its preceding enable can finish.
        f.coordinator.requestDisableAll()
        await enable.open()
        await fulfillment(of: [deregister.entered], timeout: 2)
        XCTAssertFalse(events.values.contains("completion"))
        XCTAssertTrue(f.tasks.endedIDs.isEmpty)
        await fulfillment(of: [premature], timeout: 0.03)
        events.append("deregister_released")
        await deregister.open()
        await fulfillment(of: [completed, f.tasks.ended], timeout: 2)
        let operations = await f.health.registrations.operations
        XCTAssertEqual(operations.filter { $0 == "disableAll" }.count, 1)
        XCTAssertLessThan(events.values.firstIndex(of: "disableAll") ?? .max,
                          events.values.firstIndex(of: "completion") ?? .min)
    }

    func testNewerRevocationAlreadyInFlightWhenOldRunnerReturnsIsAwaitedWithoutAnotherDisableAll() async {
        let events = BackgroundTestEvents()
        let probe = BackgroundRunnerProbe(events: events)
        let f = makeFixture(events: events, runner: { await probe.run($0) })
        f.coordinator.syncRegistrations(for: [.sleep], eligible: true)
        await waitForRegistrations(in: f)
        let deregister = BackgroundTestGate()
        await f.health.registrations.blockNextDisableAll(on: deregister)
        let completed = XCTestExpectation(description: "callback after newer revocation")
        let premature = XCTestExpectation(description: "new revocation has not completed")
        premature.isInverted = true
        f.health.observers.send(identifier: HKCategoryTypeIdentifier.sleepAnalysis.rawValue) {
            if !events.values.contains("deregister_released") { premature.fulfill() }
            events.append("completion"); completed.fulfill()
        }
        await fulfillment(of: [probe.entered[0]], timeout: 2)
        f.coordinator.requestDisableAll()
        await fulfillment(of: [deregister.entered], timeout: 2)
        await probe.finish(.init(status: .skippedIneligible(shouldDeregister: true), hasResidualWork: false))
        await fulfillment(of: [premature], timeout: 0.03)
        XCTAssertTrue(f.tasks.endedIDs.isEmpty)
        events.append("deregister_released")
        await deregister.open()
        await fulfillment(of: [completed, f.tasks.ended], timeout: 2)
        let operations = await f.health.registrations.operations
        XCTAssertEqual(operations.filter { $0 == "disableAll" }.count, 1)
    }

    func testNativeCallbacksDuringClosureAndDrainAreCapturedBeforeEndingTheSameCycle() async {
        await verifyNativeCallbackInbox(deregistering: false)
    }

    func testNativeCallbacksDuringDeregistrationAndDrainAreCapturedBeforeEndingTheSameCycle() async {
        await verifyNativeCallbackInbox(deregistering: true)
    }

    private func verifyNativeCallbackInbox(deregistering: Bool) async {
        let events = BackgroundTestEvents()
        let closing = BackgroundTestGate()
        let deregister = BackgroundTestGate()
        let f = makeFixture(events: events, runner: { _ in
            await closing.wait()
            events.append("runner_returned")
            return .init(status: deregistering ? .skippedIneligible(shouldDeregister: true) : .completed(hasNewData: false),
                         hasResidualWork: false)
        })
        f.coordinator.syncRegistrations(for: [.sleep], eligible: true)
        await waitForRegistrations(in: f)
        if deregistering { await f.health.registrations.blockNextDisableAll(on: deregister) }
        let observers = f.health.observers
        let identifier = HKCategoryTypeIdentifier.sleepAnalysis.rawValue
        let completed = XCTestExpectation(description: "all native callbacks drained in one cycle")
        completed.expectedFulfillmentCount = deregistering ? 6 : 4
        await Task.detached {
            observers.send(identifier: identifier) {
                events.append("completion:first")
                // Keep the main actor inside the drain while a genuine background update returns.
                // A Task-to-main-actor-only inbox would miss this callback until after endBackgroundTask.
                let delivered = DispatchSemaphore(value: 0)
                DispatchQueue.global().async {
                    observers.send(identifier: identifier, error: BackgroundTestError.failed) {
                        events.append("completion:during_drain"); completed.fulfill()
                    }
                    delivered.signal()
                }
                XCTAssertEqual(delivered.wait(timeout: .now() + 1), .success)
                completed.fulfill()
            }
        }.value
        await fulfillment(of: [closing.entered], timeout: 2)
        await Task.detached {
            DispatchQueue.concurrentPerform(iterations: 2) { index in
                observers.send(identifier: identifier, error: index == 0 ? nil : BackgroundTestError.failed) {
                    events.append("completion:during_close:\(index)"); completed.fulfill()
                }
            }
        }.value
        XCTAssertFalse(events.values.contains { $0.hasPrefix("completion:") })
        await closing.open()
        if deregistering {
            await fulfillment(of: [deregister.entered], timeout: 2)
            await Task.detached {
                DispatchQueue.concurrentPerform(iterations: 2) { index in
                    observers.send(identifier: identifier, error: index == 0 ? nil : BackgroundTestError.failed) {
                        events.append("completion:during_deregister:\(index)"); completed.fulfill()
                    }
                }
            }.value
            XCTAssertFalse(events.values.contains { $0.hasPrefix("completion:") })
            XCTAssertTrue(f.tasks.endedIDs.isEmpty)
            await deregister.open()
        }
        await fulfillment(of: [completed, f.tasks.ended], timeout: 2)
        XCTAssertEqual(f.tasks.names.count, 1)
        XCTAssertEqual(f.tasks.endedIDs.count, 1)
        XCTAssertEqual(events.values.filter { $0.hasPrefix("completion:") }.count, deregistering ? 6 : 4)
        assertFinalizationFollowsRunner(events)
        if deregistering {
            XCTAssertLessThan(events.values.firstIndex(of: "disableAll") ?? .max,
                              events.values.firstIndex(of: "completion:first") ?? .min)
        }
    }

    func testSoftDeadlineInterruptsAnIndefinitelySuspendedDeregistrationWait() async {
        await verifyInterruptedDeregistration(systemExpiration: false)
    }

    func testSystemExpirationInterruptsAnIndefinitelySuspendedDeregistrationWait() async {
        await verifyInterruptedDeregistration(systemExpiration: true)
    }

    private func verifyInterruptedDeregistration(systemExpiration: Bool) async {
        let events = BackgroundTestEvents()
        let f = makeFixture(events: events, deadline: .milliseconds(50), runner: { _ in
            events.append("runner_returned")
            return .init(status: .skippedIneligible(shouldDeregister: true), hasResidualWork: false)
        })
        f.coordinator.syncRegistrations(for: [.sleep], eligible: true)
        await waitForRegistrations(in: f)
        let deregister = BackgroundTestGate()
        await f.health.registrations.blockNextDisableAll(on: deregister)
        let completed = XCTestExpectation(description: "callbacks released without a HealthKit response")
        completed.expectedFulfillmentCount = 2
        let observers = f.health.observers
        let identifier = HKCategoryTypeIdentifier.sleepAnalysis.rawValue
        observers.send(identifier: identifier) { events.append("completion:first"); completed.fulfill() }
        await fulfillment(of: [deregister.entered], timeout: 2)
        await Task.detached {
            observers.send(identifier: identifier, error: BackgroundTestError.failed) {
                events.append("completion:late"); completed.fulfill()
            }
        }.value
        if systemExpiration { f.tasks.expire(0) }
        // HealthKit remains suspended until after all UIKit/callback assertions have passed.
        await fulfillment(of: [completed, f.tasks.ended], timeout: 2)
        let beforeRelease = await f.health.registrations.operations
        XCTAssertFalse(beforeRelease.contains("disableAll"))
        XCTAssertFalse(f.selection.backgroundDeliveryEligible)
        XCTAssertTrue(observers.activeIdentifiers.isEmpty)
        XCTAssertEqual(f.tasks.endedIDs.count, 1)
        assertFinalizationFollowsRunner(events)
        await deregister.open()
        await waitForRegistrations(in: f)
        f.tasks.expire(0)
        XCTAssertEqual(events.values.filter { $0.hasPrefix("completion:") }.count, 2)
        XCTAssertEqual(f.tasks.endedIDs.count, 1)
    }

    func testColdCoordinatorClearsAllUnselectedPersistedManagedSentinels() async {
        let f = makeFixture()
        await f.health.registrations.seedEnabled(HealthDataCatalog.backgroundSentinels(for: HealthDataGroup.coreGroups))
        XCTAssertTrue(f.health.observers.activeIdentifiers.isEmpty)
        f.coordinator.syncRegistrations(for: [.sleep], eligible: true)
        await waitForRegistrations(in: f)
        let operations = await f.health.registrations.operations
        let enabled = await f.health.registrations.enabledIdentifiers
        let unselected = identifiers(for: HealthDataGroup.coreGroups).subtracting(identifiers(for: [.sleep]))
        XCTAssertEqual(unselected.count, 5)
        let disables = operations.filter { $0.hasPrefix("disable:") }
        XCTAssertEqual(Set(disables), Set(unselected.map { "disable:\($0)" }))
        XCTAssertEqual(disables.count, unselected.count)
        XCTAssertEqual(enabled, identifiers(for: [.sleep]))
        XCTAssertEqual(f.health.observers.activeIdentifiers, identifiers(for: [.sleep]))
    }

    func testCompletedAndInterruptedRunnerWaitForConcurrentPauseDeregistration() async {
        let outcomes: [BackgroundSyncOutcome] = [
            .init(status: .completed(hasNewData: true), hasResidualWork: false),
            .init(status: .interrupted, hasResidualWork: true),
        ]
        for outcome in outcomes {
            let events = BackgroundTestEvents()
            let probe = BackgroundRunnerProbe(events: events)
            let f = makeFixture(events: events, runner: { await probe.run($0) })
            f.coordinator.syncRegistrations(for: [.sleep], eligible: true)
            await waitForRegistrations(in: f)
            let deregister = BackgroundTestGate()
            await f.health.registrations.blockNextDisableAll(on: deregister)
            let completed = XCTestExpectation(description: "completion after concurrent pause deregistration")
            let premature = XCTestExpectation(description: "neither callback nor UIKit task may finish before deregistration")
            premature.isInverted = true
            f.tasks.onEnd = { if !events.values.contains("deregister_released") { premature.fulfill() } }
            f.health.observers.send(identifier: HKCategoryTypeIdentifier.sleepAnalysis.rawValue) {
                if !events.values.contains("deregister_released") { premature.fulfill() }
                events.append("completion"); completed.fulfill()
            }
            await fulfillment(of: [probe.entered[0]], timeout: 2)
            f.coordinator.requestDisableAll()
            await fulfillment(of: [deregister.entered], timeout: 2)
            await probe.finish(outcome)
            await fulfillment(of: [premature], timeout: 0.03)
            XCTAssertTrue(f.tasks.endedIDs.isEmpty)
            XCTAssertFalse(events.values.contains("completion"))
            XCTAssertEqual(probe.cancellationCount, 0)
            XCTAssertTrue(f.selection.backgroundDeliveryDisablePending)
            events.append("deregister_released")
            await deregister.open()
            await fulfillment(of: [completed, f.tasks.ended], timeout: 2)
            XCTAssertFalse(f.selection.backgroundDeliveryDisablePending)
            XCTAssertLessThan(events.values.firstIndex(of: "disableAll") ?? .max,
                              events.values.firstIndex(of: "completion") ?? .min)
            XCTAssertEqual(f.tasks.endedIDs.count, 1)
            assertFinalizationFollowsRunner(events)
        }
    }

    func testInterruptedDisableAllIsRecoveredOnColdLaunchAndCleanLaunchMakesNoHealthKitCalls() async throws {
        let suite = "BackgroundDeliveryTests.relaunch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let selectionA = HealthSelectionStore(userDefaults: defaults)
        let events = BackgroundTestEvents()
        let health = BackgroundHealthStoreMock(events: events)
        let tasksA = BackgroundTestTasks(events: events)
        let coordinatorA = BackgroundDeliveryCoordinator(healthStore: health, selectionStore: selectionA,
            backgroundTasks: tasksA, runner: { _ in .init(status: .completed(hasNewData: false), hasResidualWork: false) })
        let interrupted = BackgroundTestGate()
        addTeardownBlock {
            await interrupted.open()
            await coordinatorA.waitForRegistrationUpdates()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }

        XCTAssertFalse(selectionA.backgroundDeliveryDisablePending)
        coordinatorA.installLaunchObserversIfEligible()
        await coordinatorA.waitForRegistrationUpdates()
        let cleanOperations = await health.registrations.operations
        XCTAssertTrue(cleanOperations.isEmpty)
        XCTAssertTrue(health.observers.activeIdentifiers.isEmpty)

        coordinatorA.syncRegistrations(for: HealthDataGroup.coreGroups, eligible: true)
        await coordinatorA.waitForRegistrationUpdates()
        await health.registrations.blockNextDisableAll(on: interrupted)
        coordinatorA.requestDisableAll()
        await fulfillment(of: [interrupted.entered], timeout: 2)
        XCTAssertFalse(selectionA.backgroundDeliveryEligible)
        XCTAssertTrue(HealthSelectionStore(userDefaults: defaults).backgroundDeliveryDisablePending)
        let stillEnabled = await health.registrations.enabledIdentifiers
        XCTAssertEqual(stillEnabled, identifiers(for: HealthDataGroup.coreGroups))
        let queriesBeforeRelaunch = Dictionary(uniqueKeysWithValues:
            identifiers(for: HealthDataGroup.coreGroups).map { ($0, health.observers.executeCount(for: $0)) })

        // The old process's suspended API response is deliberately withheld. A new coordinator
        // has empty in-memory state and shares only the persisted defaults and healthd mock.
        let selectionB = HealthSelectionStore(userDefaults: defaults)
        let coordinatorB = BackgroundDeliveryCoordinator(healthStore: health, selectionStore: selectionB,
            backgroundTasks: BackgroundTestTasks(events: events),
            runner: { _ in .init(status: .completed(hasNewData: false), hasResidualWork: false) })
        coordinatorB.installLaunchObserversIfEligible()
        await coordinatorB.waitForRegistrationUpdates()
        let recoveredOperations = await health.registrations.operations
        let recoveredEnabled = await health.registrations.enabledIdentifiers
        XCTAssertEqual(recoveredOperations.filter { $0 == "disableAll" }.count, 1)
        XCTAssertTrue(recoveredEnabled.isEmpty)
        XCTAssertFalse(selectionB.backgroundDeliveryDisablePending)
        XCTAssertFalse(selectionB.backgroundDeliveryEligible)
        XCTAssertTrue(health.observers.activeIdentifiers.isEmpty)
        for (identifier, count) in queriesBeforeRelaunch {
            XCTAssertEqual(health.observers.executeCount(for: identifier), count)
        }

        let selectionC = HealthSelectionStore(userDefaults: defaults)
        let coordinatorC = BackgroundDeliveryCoordinator(healthStore: health, selectionStore: selectionC,
            backgroundTasks: BackgroundTestTasks(events: events),
            runner: { _ in .init(status: .completed(hasNewData: false), hasResidualWork: false) })
        coordinatorC.installLaunchObserversIfEligible()
        await coordinatorC.waitForRegistrationUpdates()
        let afterCleanRelaunch = await health.registrations.operations
        XCTAssertEqual(afterCleanRelaunch, recoveredOperations)
        for (identifier, count) in queriesBeforeRelaunch {
            XCTAssertEqual(health.observers.executeCount(for: identifier), count)
        }
        await interrupted.open()
        await coordinatorA.waitForRegistrationUpdates()
        selectionC.setBackgroundDeliveryState(.disablePending)
        selectionC.clear()
        XCTAssertTrue(HealthSelectionStore(userDefaults: defaults).backgroundDeliveryDisablePending)
        selectionC.setBackgroundDeliveryState(.clean)
        XCTAssertTrue(defaults.persistentDomain(forName: suite)?.isEmpty ?? true)
    }

    func testRepeatedSelectionRefreshSkipsConfirmedDisabledTypesAndReenabledHeartIsDisabledOnce() async {
        let f = makeFixture()
        f.coordinator.syncRegistrations(for: [.sleep], eligible: true)
        await waitForRegistrations(in: f)
        let initial = await f.health.registrations.operations
        let initiallyUnselected = identifiers(for: HealthDataGroup.coreGroups).subtracting(identifiers(for: [.sleep]))
        XCTAssertEqual(Set(initial.filter { $0.hasPrefix("disable:") }), Set(initiallyUnselected.map { "disable:\($0)" }))
        XCTAssertEqual(initial.filter { $0.hasPrefix("enable:") }, ["enable:\(HKCategoryTypeIdentifier.sleepAnalysis.rawValue)"])

        f.coordinator.syncRegistrations(for: [.sleep], eligible: true)
        await waitForRegistrations(in: f)
        let repeated = await f.health.registrations.operations
        XCTAssertEqual(repeated, initial)

        let heart = identifiers(for: [.heart])
        f.coordinator.syncRegistrations(for: [.sleep, .heart], eligible: true)
        await waitForRegistrations(in: f)
        let withHeart = await f.health.registrations.operations
        let additions = Array(withHeart.dropFirst(repeated.count))
        XCTAssertEqual(Set(additions), Set(heart.map { "enable:\($0)" }))
        XCTAssertEqual(additions.count, heart.count)

        f.coordinator.syncRegistrations(for: [.sleep], eligible: true)
        await waitForRegistrations(in: f)
        let withoutHeart = await f.health.registrations.operations
        let removals = Array(withoutHeart.dropFirst(withHeart.count))
        XCTAssertEqual(Set(removals), Set(heart.map { "disable:\($0)" }))
        XCTAssertEqual(removals.count, heart.count)
        let enabled = await f.health.registrations.enabledIdentifiers
        XCTAssertEqual(enabled, identifiers(for: [.sleep]))

        f.coordinator.syncRegistrations(for: [.sleep], eligible: true)
        await waitForRegistrations(in: f)
        let final = await f.health.registrations.operations
        XCTAssertEqual(final, withoutHeart)
    }

    func testCleanIneligibleRegistrationsAndLaunchNeverTouchHealthKit() async {
        let f = makeFixture()
        f.coordinator.installLaunchObserversIfEligible()
        f.coordinator.syncRegistrations(for: HealthDataGroup.coreGroups, eligible: false)
        f.coordinator.syncRegistrations(for: [], eligible: false)
        f.coordinator.syncRegistrations(for: [.optionalEnhanced], eligible: true)
        await f.coordinator.waitForRegistrationUpdates()
        XCTAssertEqual(f.selection.backgroundDeliveryState, .clean)
        XCTAssertTrue(f.health.observers.activeIdentifiers.isEmpty)
        for identifier in identifiers(for: HealthDataGroup.coreGroups) {
            XCTAssertEqual(f.health.observers.executeCount(for: identifier), 0)
        }
        let operations = await f.health.registrations.operations
        XCTAssertTrue(operations.isEmpty)
    }

    func testAtomicDisablePendingSurvivesClearUntilHealthKitConfirms() async {
        let f = makeFixture()
        f.coordinator.syncRegistrations(for: [.sleep], eligible: true)
        await waitForRegistrations(in: f)
        XCTAssertEqual(f.selection.backgroundDeliveryState, .enabled)
        let gate = BackgroundTestGate()
        await f.health.registrations.blockNextDisableAll(on: gate)
        f.coordinator.requestDisableAll()
        XCTAssertEqual(f.selection.backgroundDeliveryState, .disablePending)
        await fulfillment(of: [gate.entered], timeout: 2)
        f.selection.clear()
        XCTAssertEqual(f.selection.backgroundDeliveryState, .disablePending)
        XCTAssertFalse(f.selection.backgroundDeliveryEligible)
        await gate.open()
        await waitForRegistrations(in: f)
        XCTAssertEqual(f.selection.backgroundDeliveryState, .clean)
    }

    private func makeFixture(events: BackgroundTestEvents = BackgroundTestEvents(),
                             debounce: Duration = .milliseconds(20), deadline: Duration = .seconds(1),
                             closeBarrier: (@Sendable () async -> Void)? = nil,
                             runner: @escaping BackgroundSyncRunner = { _ in
                                 .init(status: .completed(hasNewData: false), hasResidualWork: false)
                             }) -> BackgroundFixture {
        let suite = "BackgroundDeliveryTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let selection = HealthSelectionStore(userDefaults: defaults)
        let health = BackgroundHealthStoreMock(events: events)
        let tasks = BackgroundTestTasks(events: events)
        let coordinator = BackgroundDeliveryCoordinator(healthStore: health, selectionStore: selection,
            backgroundTasks: tasks, debounceDuration: debounce, softDeadlineDuration: deadline,
            closeBarrier: closeBarrier, runner: runner)
        addTeardownBlock {
            await health.registrations.openAllGates()
            await coordinator.disableAll()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        return BackgroundFixture(coordinator: coordinator, health: health, selection: selection, tasks: tasks)
    }

    private func waitForRegistrations(in fixture: BackgroundFixture) async {
        let reached = XCTestExpectation(description: "latest registration intent completed")
        Task { await fixture.coordinator.waitForRegistrationUpdates(); reached.fulfill() }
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
    let began = XCTestExpectation(description: "background task began")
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
        began.fulfill()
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
    func send(identifier: String, error: (any Error)? = nil, completion: @escaping @Sendable () -> Void) {
        let handler = lock.withLock { handlers[identifier] }
        handler?(completion, error)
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
    private var disableGateIdentifier: String?
    private var disableAllGate: BackgroundTestGate?
    private var gates: [BackgroundTestGate] = []
    private var disableAllFailure = false
    var enabledIdentifiers: Set<String> { Set(enabled.keys) }
    var enabledFrequencies: [String: HKUpdateFrequency] { enabled }
    init(events: BackgroundTestEvents) { self.events = events }
    func seedEnabled(_ sentinels: [BackgroundSentinel]) {
        enabled = Dictionary(uniqueKeysWithValues: sentinels.map { ($0.sampleType.identifier, $0.frequency) })
    }
    func blockNextEnable(on gate: BackgroundTestGate) { enableGate = gate; gates.append(gate) }
    func blockNextDisable(on gate: BackgroundTestGate, identifier: String? = nil) {
        disableGate = gate; disableGateIdentifier = identifier; gates.append(gate)
    }
    func blockNextDisableAll(on gate: BackgroundTestGate) { disableAllGate = gate; gates.append(gate) }
    func setDisableAllFailure(_ enabled: Bool) { disableAllFailure = enabled }
    func openAllGates() async { for gate in gates { await gate.open() } }
    private func record(_ operation: String) {
        operations.append(operation)
        events.append(operation)
    }
    func enable(_ identifier: String, frequency: HKUpdateFrequency) async throws {
        let gate = enableGate
        enableGate = nil
        await gate?.wait()
        enabled[identifier] = frequency
        record("enable:\(identifier)")
    }
    func disable(_ identifier: String) async {
        let gate = disableGateIdentifier == nil || disableGateIdentifier == identifier ? disableGate : nil
        if gate != nil { disableGate = nil; disableGateIdentifier = nil }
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
