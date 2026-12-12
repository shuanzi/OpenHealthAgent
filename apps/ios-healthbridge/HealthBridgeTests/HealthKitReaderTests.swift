import CryptoKit
import HealthKit
@testable import RelayPhone
import RelaySecurity
import Security
import XCTest
@testable import HealthBridge

final class HealthKitReaderTests: XCTestCase {
    func testObserverAdapterExecutesObserverAndConcurrentCancellationStopsItOnce() throws {
        let store = ReaderObservingHealthStoreFake()
        let adapter = HealthStoreAdapter(healthStore: store)
        let token = adapter.executeObserver(for: HKObjectType.workoutType()) { completion, _ in completion() }
        let query = try XCTUnwrap(store.executedQueries.first)
        XCTAssertTrue(query is HKObserverQuery)
        XCTAssertEqual(store.executedQueries.count, 1)
        DispatchQueue.concurrentPerform(iterations: 16) { _ in token.cancel() }
        XCTAssertEqual(store.stoppedQueries.count, 1)
        XCTAssertTrue(store.stoppedQueries.first === query)
    }

    func testCoreDatabaseInaccessibleCancelsRelayAndDirectWithoutAdvancingLockedAnchor() async throws {
        for relay in [false, true] {
            try await verifyDatabaseInaccessibleCancellation(lockedIdentifier: HKQuantityTypeIdentifier.stepCount.rawValue,
                groups: [.body, .activity], relay: relay)
        }
    }

    func testEnhancedDatabaseInaccessibleCancelsRelayAndDirectAndRetainsCommittedCore() async throws {
        for relay in [false, true] {
            try await verifyDatabaseInaccessibleCancellation(lockedIdentifier: HKQuantityTypeIdentifier.oxygenSaturation.rawValue,
                groups: [.body, .optionalEnhanced], relay: relay)
        }
    }

    private func verifyDatabaseInaccessibleCancellation(lockedIdentifier: String, groups: Set<HealthDataGroup>,
                                                      relay: Bool) async throws {
        let source = ReaderHealthStoreFake()
        source.inaccessibleIdentifier = lockedIdentifier
        let committedIdentifier = HKQuantityTypeIdentifier.bodyMass.rawValue
        let timestamp = try RFC3339Timestamp("2026-07-12T00:00:00Z")
        let uuid = UUID()
        source.changes[committedIdentifier] = .init(records: [.quantity(.init(uuid: uuid,
            originalType: committedIdentifier, value: 70, unit: "kg", start: timestamp, end: timestamp,
            sourceName: nil, sourceDevice: nil))], deletedUUIDs: [], newAnchor: HKQueryAnchor(fromValue: 1))
        let outbox = ReaderOutboxFake()
        let state = ReaderStateStoreFake()
        let oldAnchor = HKQueryAnchor(fromValue: 7)
        await state.seed(anchor: oldAnchor, for: lockedIdentifier)
        // Direct commits a whole core batch. Seed it in an earlier successful pass as well.
        if !relay {
            let priorReader = HealthKitReader(healthStore: source, outboxStore: outbox, stateStore: state, groups: [.body])
            _ = try await priorReader.collectIncremental(deviceID: "device-1", now: instant)
            source.changes[committedIdentifier] = .init(records: [], deletedUUIDs: [], newAnchor: HKQueryAnchor(fromValue: 1))
        }
        let reader = HealthKitReader(healthStore: source, outboxStore: outbox, stateStore: state,
            groups: groups, relayBatchPreflight: relay ? { _ in } : nil)
        do {
            _ = try await reader.collectIncremental(deviceID: "device-1", now: instant)
            XCTFail("locked HealthKit must interrupt collection")
        } catch {
            XCTAssertTrue(error is CancellationError)
            XCTAssertFalse(error is RelayTypeCollectionFailure)
        }
        let retainedAnchor = try await state.anchor(for: lockedIdentifier)
        let committedAnchor = try await state.anchor(for: committedIdentifier)
        let snapshot = try await state.snapshot(for: uuid)
        let batches = await outbox.enqueuedBatches
        let pending = await outbox.checkpointedItemIDs()
        XCTAssertEqual(retainedAnchor, oldAnchor)
        XCTAssertEqual(committedAnchor, HKQueryAnchor(fromValue: 1))
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(batches.flatMap(\.samples).map(\.metricType), ["body_mass_kg"])
        XCTAssertTrue(pending.isEmpty)
        XCTAssertEqual(source.queriedIdentifiers.last, lockedIdentifier)
    }

    @MainActor
    func testPersonalControllerDefaultsToTenPagesPerType() async throws {
        let (controller, _) = try await makeRelayController(mode: .personal)
        let source = RelaySequenceFake(record: makeSleepRecord(), sizes: [100])
        let outcome = try await controller.collectWithProgress(groups: [.sleep], healthStore: source, now: instant)
        XCTAssertEqual(source.anchors.count, 10)
        XCTAssertTrue(outcome.hasMorePages)
        let anchor = try await controller.healthState.anchor(for: HKCategoryTypeIdentifier.sleepAnalysis.rawValue)
        XCTAssertEqual(anchor, HKQueryAnchor(fromValue: 10))
    }

    @MainActor
    func testPersonalControllerBackgroundBudgetReadsOnePageAndReportsRemainingWork() async throws {
        let (controller, _) = try await makeRelayController(mode: .personal)
        let source = RelaySequenceFake(record: makeSleepRecord(), sizes: [100])
        let outcome = try await controller.collectWithProgress(groups: [.sleep], healthStore: source, now: instant,
                                                               maxPagesPerType: 1)
        XCTAssertEqual(source.anchors.count, 1)
        XCTAssertTrue(outcome.hasMorePages)
        XCTAssertTrue(controller.backfillRemaining)
        let anchor = try await controller.healthState.anchor(for: HKCategoryTypeIdentifier.sleepAnalysis.rawValue)
        XCTAssertEqual(anchor, HKQueryAnchor(fromValue: 1))
    }

    @MainActor
    func testPersonalControllerOversizeRetriesConsumeOneCommittedPageAndForegroundContinues() async throws {
        let timestamp = try RFC3339Timestamp("2026-07-12T00:00:00Z")
        let records = (0..<100).map { _ in
            SleepRecord(uuid: UUID(), value: HKCategoryValueSleepAnalysis.asleepCore.rawValue,
                start: timestamp, end: timestamp, sourceName: String(repeating: "x", count: 20_000))
        }
        for budget: Int? in [1, nil] {
            let (controller, _) = try await makeRelayController(mode: .personal)
            let pairing = try XCTUnwrap(controller.draft)
            func batchData(count: Int) throws -> Data {
                try JSONEncoder().encode(IngestBatch(deviceID: pairing.deviceID, batchID: UUID().uuidString.lowercased(),
                    sentAt: timestamp, source: .healthkit, samples: [], workouts: [],
                    sleepSegments: records.prefix(count).map { HealthPayloadMapper().mapSleep($0) }))
            }
            for count in [100, 50] {
                XCTAssertThrowsError(try PhoneOutbox.validateBatchPayload(batchData(count: count), pairing: pairing)) {
                    XCTAssertEqual($0 as? PhoneOutboxError, .batchTooLarge)
                }
            }
            XCTAssertNoThrow(try PhoneOutbox.validateBatchPayload(batchData(count: 25), pairing: pairing))
            let source = RelayOversizeBudgetPagesFake(records: records.map(HealthStoreRecord.sleep))
            let progress = CollectionProgressRecorder()
            let outcome: RelayCollectionOutcome
            if let budget {
                outcome = try await controller.collectWithProgress(groups: [.sleep], healthStore: source, now: instant,
                    maxPagesPerType: budget, onProgress: { progress.append($0) })
            } else {
                outcome = try await controller.collectWithProgress(groups: [.sleep], healthStore: source, now: instant,
                    onProgress: { progress.append($0) })
            }
            let background = budget == 1
            let committedRecords = background ? 25 : 100
            let expectedBatches = background ? 1 : 4
            let expectedLimits = background ? [100, 50, 25] : [100, 50, 25, 100, 50, 25, 100, 50, 25, 100]
            let expectedAnchors: [HKQueryAnchor?] = background ? [nil, nil, nil] : [nil, nil, nil,
                HKQueryAnchor(fromValue: 25), HKQueryAnchor(fromValue: 25), HKQueryAnchor(fromValue: 25),
                HKQueryAnchor(fromValue: 50), HKQueryAnchor(fromValue: 50), HKQueryAnchor(fromValue: 50),
                HKQueryAnchor(fromValue: 75)]
            XCTAssertEqual(source.limits, expectedLimits)
            XCTAssertEqual(source.anchors, expectedAnchors)
            XCTAssertEqual(outcome, .init(result: .queriedSelectedTypes(hasNewData: true), hasMorePages: background))
            XCTAssertEqual(controller.backfillRemaining, background)
            let batches = try await controller.outbox.unconfirmedBatchIDs()
            XCTAssertEqual(batches.count, expectedBatches)
            XCTAssertEqual(progress.events.last?.enqueuedBatches, expectedBatches)
            XCTAssertEqual(progress.events.last?.enqueuedBatchIDs, batches)
            let anchor = try await controller.healthState.anchor(for: HKCategoryTypeIdentifier.sleepAnalysis.rawValue)
            XCTAssertEqual(anchor, HKQueryAnchor(fromValue: committedRecords))
            let lastCommitted = try await controller.healthState.snapshot(for: records[committedRecords - 1].uuid)
            XCTAssertNotNil(lastCommitted)
            if background {
                let unread = try await controller.healthState.snapshot(for: records[committedRecords].uuid)
                XCTAssertNil(unread)
            }
        }
    }

    @MainActor
    func testPersonalControllerClampsNonpositivePageBudgetToOne() async throws {
        let (controller, _) = try await makeRelayController(mode: .personal)
        let source = RelaySequenceFake(record: makeSleepRecord(), sizes: [100])
        let outcome = try await controller.collectWithProgress(groups: [.sleep], healthStore: source, now: instant,
                                                               maxPagesPerType: 0)
        XCTAssertEqual(source.anchors.count, 1)
        XCTAssertTrue(outcome.hasMorePages)
    }

    @MainActor
    func testSyntheticControllerKeepsOnePageWithDefaultOrExplicitBudget() async throws {
        for budget: Int? in [nil, 10] {
            let (controller, _) = try await makeRelayController(mode: .synthetic)
            let source = RelaySequenceFake(record: makeSleepRecord(), sizes: [100])
            let outcome = try await controller.collectWithProgress(groups: [.sleep], healthStore: source, now: instant,
                                                                   maxPagesPerType: budget)
            XCTAssertEqual(source.anchors.count, 1)
            XCTAssertTrue(outcome.hasMorePages)
        }
    }

    @MainActor
    func testLockedControllerCollectionDoesNotPersistFailureAndKeepsEarlierTypeCheckpoint() async throws {
        let (controller, root) = try await makeRelayController(mode: .personal)
        let metadataURL = root.appendingPathComponent("personal-relay/personal-sync-metadata.json")
        let metadataBefore = try Data(contentsOf: metadataURL)
        let source = ReaderHealthStoreFake()
        let identifier = HKQuantityTypeIdentifier.stepCount.rawValue
        source.inaccessibleIdentifier = identifier
        let body = HKQuantityTypeIdentifier.bodyMass.rawValue
        let timestamp = try RFC3339Timestamp("2026-07-12T00:00:00Z")
        source.changes[body] = .init(records: [.quantity(.init(uuid: UUID(), originalType: body,
            value: 70, unit: "kg", start: timestamp, end: timestamp, sourceName: nil, sourceDevice: nil))],
            deletedUUIDs: [], newAnchor: HKQueryAnchor(fromValue: 1))
        do {
            _ = try await controller.collectWithProgress(groups: [.body, .activity], healthStore: source, now: instant)
            XCTFail("locked collection must cancel")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertNil(controller.collectionFailure)
        XCTAssertEqual(try Data(contentsOf: metadataURL), metadataBefore)
        let lockedAnchor = try await controller.healthState.anchor(for: identifier)
        let committedAnchor = try await controller.healthState.anchor(for: body)
        XCTAssertNil(lockedAnchor)
        XCTAssertEqual(committedAnchor, HKQueryAnchor(fromValue: 1))
    }

    @MainActor
    private func makeRelayController(mode: RelayDataMode) async throws -> (RelayPhoneController, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let keys = ReaderPhoneKeys()
        let modeRoot = mode == .personal ? root.appendingPathComponent("personal-relay") : root
        var hooks = PhoneFiles.Hooks()
        hooks.simulateCompleteProtection = true
        let outbox = PhoneOutbox(root: modeRoot.appendingPathComponent("relay-outbox"), keys: keys,
                                 fileHooks: hooks, resultHooks: hooks) { request in
            // Activation probes a fresh envelope ID before installing the upload key.
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNil(request.httpBody)
            return PhoneHTTPResult(status: 404, body: Data(#"{"error":"relay_request_rejected"}"#.utf8))
        }
        let controller = try RelayPhoneController(root: root, mode: mode, keys: keys, outbox: outbox, now: { self.instant })
        let state = controller.healthState
        addTeardownBlock {
            await state.close()
            try FileManager.default.removeItem(at: root)
        }
        let fields = ["protocol": "oha-relay-pairing-v2", "origin": "https://example.invalid",
            "warehouse_id": UUID().uuidString.lowercased(), "pairing_epoch": UUID().uuidString.lowercased(),
            "recipient_key_id": UUID().uuidString.lowercased(), "receipt_key_id": UUID().uuidString.lowercased(),
            "recipient_public": RelayEnvelope.base64(Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation),
            "receipt_public": RelayEnvelope.base64(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation),
            "result_signing_key_id": UUID().uuidString.lowercased(),
            "result_signing_public": RelayEnvelope.base64(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)]
        let offer = try RelayMacOffer(text: String(decoding: CanonicalJSON.encode(fields), as: UTF8.self))
        _ = try await controller.prepare(offer: offer)
        try await controller.activate(uploadKey: RelayEnvelope.base64(Data(repeating: 0x45, count: 32)))
        return (controller, root)
    }

    func testRelayProgressReportsActualTypesAndEveryEnqueuedPageInOrder() async throws {
        let source = RelayOrderedPagesFake()
        let outbox = ReaderOutboxFake()
        let recorder = CollectionProgressRecorder()
        let groups: Set<HealthDataGroup> = [.sleep, .heart]
        let types = Set(groups.flatMap(HealthDataCatalog.readTypes(for:))).sorted { $0.identifier < $1.identifier }
        let reader = HealthKitReader(healthStore: source, outboxStore: outbox,
            stateStore: ReaderStateStoreFake(), groups: groups, relayBatchPreflight: { _ in }, maxRelayPagesPerType: 10)
        _ = try await reader.collectRelayIncremental(deviceID: "device-1", now: instant,
                                                    onProgress: { recorder.append($0) })
        let events = recorder.events
        let batches = await outbox.enqueuedBatches
        XCTAssertTrue(events.allSatisfy { $0.totalTypes == types.count })
        var expected: [RelayCollectionProgress] = []
        var enqueued = 0
        for (index, type) in types.enumerated() {
            expected.append(.init(completedTypes: index, totalTypes: types.count,
                                  currentTypeIdentifier: type.identifier, enqueuedBatches: enqueued))
            if type.identifier == HKCategoryTypeIdentifier.sleepAnalysis.rawValue {
                for _ in 0..<2 {
                    enqueued += 1
                    expected.append(.init(completedTypes: index, totalTypes: types.count,
                                          currentTypeIdentifier: type.identifier, enqueuedBatches: enqueued))
                }
            }
            expected.append(.init(completedTypes: index + 1, totalTypes: types.count,
                                  currentTypeIdentifier: nil, enqueuedBatches: enqueued))
        }
        for index in expected.indices {
            expected[index].enqueuedBatchIDs = Set(batches.prefix(expected[index].enqueuedBatches).map(\.batchID))
        }
        XCTAssertEqual(events, expected)
        XCTAssertEqual(enqueued, batches.count)
    }

    func testRelayProgressCountsEnqueueEvenWhenCheckpointCommitFails() async throws {
        let store = ReaderStateStoreFake()
        await store.failNextCheckpointCommit(with: ReaderTestError.stateCommitFailed)
        let recorder = CollectionProgressRecorder()
        let reader = HealthKitReader(healthStore: RelayOrderedPagesFake(), outboxStore: ReaderOutboxFake(),
            stateStore: store, groups: [.sleep], relayBatchPreflight: { _ in })
        do {
            _ = try await reader.collectRelayIncremental(deviceID: "device-1", now: instant,
                                                         onProgress: { recorder.append($0) })
            XCTFail("checkpoint failure must remain fail closed")
        } catch { XCTAssertTrue(error is RelayTypeCollectionFailure) }
        XCTAssertEqual(recorder.events.map(\.enqueuedBatches), [0, 1, 1])
        XCTAssertEqual(recorder.events.map(\.completedTypes), [0, 0, 1])
    }

    func testWorkoutDeletionRetainsPersistedSourcesAndOriginalOffsetAcrossTimeZones() async throws {
        for relay in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let state = try HealthStateStore(root: root)
            let source = ReaderHealthStoreFake()
            let outbox = ReaderOutboxFake()
            let identifier = HKObjectType.workoutType().identifier
            let uuid = UUID()
            let original = WorkoutRecord(
                uuid: uuid, workoutType: "running",
                start: try RFC3339Timestamp("2026-11-06T00:30:00+08:00"),
                end: try RFC3339Timestamp("2026-11-06T01:00:00+08:00"),
                durationSec: 1_800, totalEnergyKcal: 220.5, distanceM: 5_000,
                averageHeartRate: 140, maxHeartRate: 165,
                sourceName: "Strava", sourceDevice: "Apple Watch", sourceBundleID: "com.strava.stravaride"
            )
            source.changes[identifier] = .init(records: [.workout(original)], deletedUUIDs: [], newAnchor: HKQueryAnchor(fromValue: 1))
            let first = HealthKitReader(healthStore: source, outboxStore: outbox, stateStore: state, groups: [.activity],
                timeZone: TimeZone(secondsFromGMT: 8 * 3600)!, relayBatchPreflight: relay ? { _ in } : nil)
            _ = try await first.collectIncremental(deviceID: "device-1", now: instant)
            let reloaded = try HealthStateStore(root: root)
            let snapshot = try await reloaded.snapshot(for: uuid)
            XCTAssertEqual(snapshot?.payload, .workout(HealthPayloadMapper().mapWorkout(original)))
            source.changes[identifier] = .init(records: [], deletedUUIDs: [uuid], newAnchor: HKQueryAnchor(fromValue: 2))
            let second = HealthKitReader(healthStore: source, outboxStore: outbox, stateStore: reloaded, groups: [.activity],
                timeZone: TimeZone(secondsFromGMT: -8 * 3600)!, relayBatchPreflight: relay ? { _ in } : nil)
            _ = try await second.collectIncremental(deviceID: "device-1", now: instant + 60)

            let batches = await outbox.enqueuedBatches
            XCTAssertEqual(batches.count, 2)
            let deletion = try XCTUnwrap(batches.last?.workouts.first)
            XCTAssertEqual(deletion.externalUUID, uuid.uuidString)
            XCTAssertEqual(deletion.operation, .delete)
            XCTAssertEqual(deletion.sourceName, "Strava")
            XCTAssertEqual(deletion.sourceDevice, "Apple Watch")
            XCTAssertEqual(deletion.sourceBundleID, "com.strava.stravaride")
            XCTAssertEqual(deletion.startTime, original.start)
            XCTAssertEqual(deletion.endTime, original.end)
            XCTAssertNil(deletion.durationSec)
            XCTAssertNil(deletion.totalEnergyKcal)
            XCTAssertNil(deletion.distanceM)
            XCTAssertNil(deletion.averageHeartRate)
            XCTAssertNil(deletion.maxHeartRate)
            let removed = try await reloaded.snapshot(for: uuid)
            XCTAssertNil(removed)
        }
    }

    func testRelayDeterministicPreflightFailuresDoNotShrinkAndStillCollectOtherTypes() async throws {
        for cause: Error in [PhoneOutboxError.invalidBatch, RelayError.invalidProtocol] {
            let pages = RelaySizedPagesFake(oversizeSourceLength: 0)
            let state = ReaderStateStoreFake()
            let outbox = ReaderOutboxFake()
            let reader = HealthKitReader(healthStore: pages, outboxStore: outbox, stateStore: state,
                groups: [.sleep, .body], relayBatchPreflight: { batch in
                    if !batch.sleepSegments.isEmpty { throw cause }
                }, maxRelayPagesPerType: 10)
            do { _ = try await reader.collectRelayIncremental(deviceID: "device-1", now: instant); XCTFail("must report failed type") }
            catch {
                let failure = try XCTUnwrap(error as? RelayTypeCollectionFailure)
                XCTAssertEqual(failure.typeIdentifier, HKCategoryTypeIdentifier.sleepAnalysis.rawValue)
                XCTAssertFalse(failure.hasMorePages)
            }
            XCTAssertEqual(pages.sleepLimits, [100])
            let sleepAnchor = try await state.anchor(for: HKCategoryTypeIdentifier.sleepAnalysis.rawValue)
            let bodyAnchor = try await state.anchor(for: HKQuantityTypeIdentifier.bodyMass.rawValue)
            let batches = await outbox.enqueuedBatches
            XCTAssertNil(sleepAnchor)
            XCTAssertEqual(bodyAnchor, HKQueryAnchor(fromValue: 1))
            XCTAssertEqual(batches.flatMap(\.samples).map(\.metricType), ["body_mass_kg"])
        }
    }

    func testRelayBackfillAcrossTimeZonesSkipsKnownImmutableObjectAndPreservesDeletionPayload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = try HealthStateStore(root: root)
        let outbox = ReaderOutboxFake()
        let source = ReaderHealthStoreFake()
        let type = try XCTUnwrap(HKObjectType.quantityType(forIdentifier: .stepCount))
        let sample = HKQuantitySample(type: type, quantity: HKQuantity(unit: .count(), doubleValue: 42),
            start: date("2026-11-05T16:30:00Z"), end: date("2026-11-05T16:35:00Z"))
        let east = TimeZone(secondsFromGMT: 8 * 3600)!
        let west = TimeZone(secondsFromGMT: -8 * 3600)!
        source.changes[type.identifier] = AnchoredChanges(records: [try HealthStoreAdapter(timeZone: east).record(for: sample)],
            deletedUUIDs: [], newAnchor: HKQueryAnchor(fromValue: 1))
        let first = HealthKitReader(healthStore: source, outboxStore: outbox, stateStore: state, groups: [.activity],
            timeZone: east, relayBatchPreflight: { _ in })
        _ = try await first.collectRelayIncremental(deviceID: "device-1", now: instant)
        let original = try await state.snapshot(for: sample.uuid)
        try await state.clearAnchors()
        source.changes[type.identifier] = AnchoredChanges(records: [try HealthStoreAdapter(timeZone: west).record(for: sample)],
            deletedUUIDs: [], newAnchor: HKQueryAnchor(fromValue: 2))
        let backfill = HealthKitReader(healthStore: source, outboxStore: outbox, stateStore: state, groups: [.activity],
            timeZone: west, relayBatchPreflight: { _ in })
        let outcome = try await backfill.collectRelayIncremental(deviceID: "device-1", now: instant + 60)
        let afterReplay = await outbox.enqueuedBatches
        let retained = try await state.snapshot(for: sample.uuid)
        let anchor = try await state.anchor(for: type.identifier)
        XCTAssertEqual(outcome.result, .queriedSelectedTypes(hasNewData: false))
        XCTAssertEqual(afterReplay.count, 1)
        XCTAssertEqual(retained, original)
        XCTAssertEqual(anchor, HKQueryAnchor(fromValue: 2))
        source.changes[type.identifier] = AnchoredChanges(records: [], deletedUUIDs: [sample.uuid], newAnchor: HKQueryAnchor(fromValue: 3))
        _ = try await backfill.collectRelayIncremental(deviceID: "device-1", now: instant + 120)
        let batches = await outbox.enqueuedBatches
        let tombstone = try XCTUnwrap(batches.last?.samples.first)
        XCTAssertEqual(batches.count, 2)
        XCTAssertEqual(tombstone.operation, .delete)
        XCTAssertEqual(tombstone.startTime.rawValue, "2026-11-06T00:30:00+08:00")
        XCTAssertEqual(tombstone.startTime, batches[0].samples[0].startTime)
        let removed = try await state.snapshot(for: sample.uuid)
        XCTAssertNil(removed)
    }

    func testOptionalAuthorizationFailureStillSyncsCoreAndOtherEnhancedSamples() async throws {
        for relay in [false, true] {
            let source = ReaderHealthStoreFake()
            let deniedType = HKQuantityTypeIdentifier.oxygenSaturation.rawValue
            let optionalType = HKQuantityTypeIdentifier.dietaryWater.rawValue
            source.deniedIdentifier = deniedType
            source.changes[HKCategoryTypeIdentifier.sleepAnalysis.rawValue] = .init(
                records: [makeSleepRecord()], deletedUUIDs: [], newAnchor: HKQueryAnchor(fromValue: 1)
            )
            let timestamp = try RFC3339Timestamp("2026-07-12T00:00:00Z")
            source.changes[optionalType] = .init(records: [
                .quantity(.init(uuid: UUID(), originalType: optionalType, value: 150, unit: "mL",
                                start: timestamp, end: timestamp, sourceName: nil, sourceDevice: nil)),
            ], deletedUUIDs: [], newAnchor: HKQueryAnchor(fromValue: 2))
            let outbox = ReaderOutboxFake()
            let state = ReaderStateStoreFake()
            let oldAnchor = HKQueryAnchor(fromValue: 3)
            await state.seed(anchor: oldAnchor, for: deniedType)
            let reader = HealthKitReader(healthStore: source, outboxStore: outbox, stateStore: state,
                groups: [.sleep, .optionalEnhanced], relayBatchPreflight: relay ? { _ in } : nil)

            let result = try await reader.collectIncremental(deviceID: "device-1", now: instant)

            XCTAssertEqual(result, .queriedSelectedTypes(hasNewData: true))
            let batches = await outbox.enqueuedBatches
            XCTAssertEqual(batches.count, 2)
            XCTAssertEqual(batches.first?.sleepSegments.count, 1)
            XCTAssertTrue(batches.first?.samples.isEmpty == true)
            XCTAssertEqual(batches.last?.samples.map(\.metricType), ["dietary_water_ml"])
            let retainedAnchor = try await state.anchor(for: deniedType)
            XCTAssertEqual(retainedAnchor, oldAnchor)
        }
    }

    func testRelayLateTaskCancellationFinishesCheckpointThenThrowsWithoutSuccessResult() async throws {
        let source = RelaySizedPagesFake(oversizeSourceLength: 0)
        let outbox = ReaderOutboxFake()
        await outbox.cancelTaskOnCheckpointClear()
        let state = ReaderStateStoreFake()
        let reader = HealthKitReader(healthStore: source, outboxStore: outbox, stateStore: state,
            groups: [.sleep], relayBatchPreflight: { _ in })
        let task = Task { try await reader.collectIncremental(deviceID: "device-1", now: instant) }
        do { _ = try await task.value; XCTFail("a late-cancelled task must not report query success") }
        catch is CancellationError {}
        XCTAssertTrue(task.isCancelled)
        let anchor = try await state.anchor(for: HKCategoryTypeIdentifier.sleepAnalysis.rawValue)
        let batches = await outbox.enqueuedBatches
        let checkpoints = await outbox.checkpointedItemIDs()
        XCTAssertEqual(anchor, HKQueryAnchor(fromValue: 1))
        XCTAssertEqual(batches.count, 1)
        XCTAssertTrue(checkpoints.isEmpty)
    }

    func testCollectionResultRequiresSelectedTypesToBeQueriedAndCheckpointed() async throws {
        for relay in [false, true] {
            let source = RelaySizedPagesFake(oversizeSourceLength: 0)
            let empty = HealthKitReader(healthStore: source, outboxStore: ReaderOutboxFake(),
                stateStore: ReaderStateStoreFake(), groups: [], relayBatchPreflight: relay ? { _ in } : nil)
            let skipped = try await empty.collectIncremental(deviceID: "device-1", now: instant)
            XCTAssertEqual(skipped, .noQuery)
            XCTAssertTrue(source.sleepLimits.isEmpty)
            let state = ReaderStateStoreFake()
            let reader = HealthKitReader(healthStore: source, outboxStore: ReaderOutboxFake(),
                stateStore: state, groups: [.sleep], relayBatchPreflight: relay ? { _ in } : nil)
            let queried = try await reader.collectIncremental(deviceID: "device-1", now: instant)
            XCTAssertEqual(queried, .queriedSelectedTypes(hasNewData: true))
            XCTAssertEqual(source.sleepLimits, [100])
            let commits = await state.batchCommitCount
            XCTAssertEqual(commits, 1)
        }
    }

    func testRelayQueryFailureRetainsFailedAnchorAndCommitsOtherTypesBeforeThrowing() async throws {
        let source = RelaySizedPagesFake(oversizeSourceLength: 0)
        source.failSleepQuery = true
        let state = ReaderStateStoreFake()
        let outbox = ReaderOutboxFake()
        let identifier = HKCategoryTypeIdentifier.sleepAnalysis.rawValue
        let old = HKQueryAnchor(fromValue: 7)
        await state.seed(anchor: old, for: identifier)
        let reader = HealthKitReader(healthStore: source, outboxStore: outbox, stateStore: state,
            groups: [.sleep, .body], relayBatchPreflight: { _ in })
        do {
            _ = try await reader.collectIncremental(deviceID: "device-1", now: instant)
            XCTFail("a partial query failure must not report success")
        } catch {
            let failure = try XCTUnwrap(error as? RelayTypeCollectionFailure)
            XCTAssertEqual(failure.typeIdentifier, identifier)
            XCTAssertEqual(failure.underlying as? ReaderTestError, .queryFailed)
        }
        let sleep = try await state.anchor(for: identifier)
        let body = try await state.anchor(for: HKQuantityTypeIdentifier.bodyMass.rawValue)
        let batches = await outbox.enqueuedBatches
        let checkpoints = await outbox.checkpointedItemIDs()
        XCTAssertEqual(sleep, old)
        XCTAssertEqual(body, HKQueryAnchor(fromValue: 1))
        XCTAssertEqual(batches.flatMap(\.samples).map(\.metricType), ["body_mass_kg"])
        XCTAssertTrue(checkpoints.isEmpty)
    }

    func testRelayRecoveryResultDoesNotClaimQuerySuccess() async throws {
        let source = RelaySizedPagesFake(oversizeSourceLength: 0)
        let outbox = ReaderOutboxFake()
        let state = ReaderStateStoreFake()
        await state.failNextCheckpointCommit(with: ReaderTestError.stateCommitFailed)
        let reader = HealthKitReader(healthStore: source, outboxStore: outbox, stateStore: state,
            groups: [.sleep], relayBatchPreflight: { _ in })
        do { _ = try await reader.collectIncremental(deviceID: "device-1", now: instant); XCTFail("commit must fail") }
        catch { XCTAssertEqual((error as? RelayTypeCollectionFailure)?.underlying as? ReaderTestError, .stateCommitFailed) }
        let recovered = try await reader.collectIncremental(deviceID: "device-1", now: instant)
        XCTAssertEqual(recovered, .recoveredCheckpoints)
        XCTAssertEqual(source.sleepLimits, [100])
        let queried = try await reader.collectIncremental(deviceID: "device-1", now: instant)
        XCTAssertEqual(queried, .queriedSelectedTypes(hasNewData: true))
        XCTAssertEqual(source.sleepLimits, [100, 100])
    }

    func testRelayPagesEnqueueInCallOrderAtExactNowDespiteReverseBatchIDs() async throws {
        let source = RelayOrderedPagesFake()
        let outbox = ReaderOutboxFake()
        var ids = RelayOrderedPagesFake.batchIDs.makeIterator()
        let reader = HealthKitReader(healthStore: source, outboxStore: outbox, stateStore: ReaderStateStoreFake(),
            groups: [.sleep], timeZone: TimeZone(secondsFromGMT: 0)!, batchIDGenerator: { ids.next()! },
            relayBatchPreflight: { _ in }, maxRelayPagesPerType: 10)
        try await reader.collectIncremental(deviceID: "device-1", now: instant)
        let batches = await outbox.enqueuedBatches
        let dates = await outbox.enqueuedDates
        XCTAssertEqual(batches.map(\.batchID), RelayOrderedPagesFake.batchIDs.map { $0.uuidString.lowercased() })
        XCTAssertEqual(batches.first?.sleepSegments.count, 100)
        XCTAssertTrue(batches.first?.sleepSegments.allSatisfy { $0.operation == .upsert } == true)
        XCTAssertEqual(batches.last?.sleepSegments.first?.operation, .delete)
        XCTAssertEqual(batches.last?.sleepSegments.first?.externalUUID, source.deletedUUID.uuidString)
        XCTAssertEqual(dates, [instant, instant])
        let sentAt = try RFC3339TimestampFormatter(timeZone: TimeZone(secondsFromGMT: 0)!).timestamp(for: instant)
        XCTAssertTrue(batches.allSatisfy { $0.sentAt == sentAt })
    }

    func testSingleRelayPagePerTypeUsesExactNowForSingleAndMultipleTypes() async throws {
        for groups: Set<HealthDataGroup> in [[.sleep], [.activity, .sleep, .body]] {
            let outbox = ReaderOutboxFake()
            let reader = HealthKitReader(healthStore: RelaySizedPagesFake(oversizeSourceLength: 0),
                outboxStore: outbox, stateStore: ReaderStateStoreFake(), groups: groups,
                relayBatchPreflight: { _ in }, maxRelayPagesPerType: 1)
            try await reader.collectIncremental(deviceID: "device-1", now: instant)
            let dates = await outbox.enqueuedDates
            let batches = await outbox.enqueuedBatches
            let expected = groups.count == 1 ? 1 : 2
            XCTAssertEqual(batches.count, expected)
            XCTAssertEqual(dates, Array(repeating: instant, count: expected))
            XCTAssertEqual(batches.flatMap(\.samples).map(\.metricType), groups.count == 1 ? [] : ["body_mass_kg"])
        }
    }

    func testPersonalCutoffReachesAnchoredQueryExecutor() async throws {
        let started = expectation(description: "bounded query")
        let executor = AnchoredQueryExecutorFake(started: started)
        let adapter = HealthStoreAdapter(anchoredQueryExecutor: executor)
        let type = try XCTUnwrap(HKObjectType.categoryType(forIdentifier: .sleepAnalysis))
        let cutoff = instant - 14 * 86_400
        let task = Task { try await adapter.anchoredChanges(for: type, anchor: nil, limit: 100, sampleStartDate: cutoff) }
        await fulfillment(of: [started], timeout: 1)
        XCTAssertEqual(executor.requestedStartDates, [cutoff])
        executor.finish(newAnchor: HKQueryAnchor(fromValue: 1))
        _ = try await task.value
    }

    func testRelayDrainsToPageBoundAndStopsAtShortPage() async throws {
        for (sizes, bound, expected) in [([100, 100, 100, 100], 3, 3), ([100, 1, 100], 10, 2), ([0, 100], 10, 1)] {
            let pages = RelaySequenceFake(record: makeSleepRecord(), sizes: sizes)
            let state = ReaderStateStoreFake()
            let outbox = ReaderOutboxFake()
            let reader = HealthKitReader(healthStore: pages, outboxStore: outbox, stateStore: state, groups: [.sleep],
                relayBatchPreflight: { _ in }, sampleStartDate: instant, maxRelayPagesPerType: bound)
            try await reader.collectIncremental(deviceID: "device-1", now: instant)
            XCTAssertEqual(pages.anchors.count, expected)
            XCTAssertEqual(pages.startDates, Array(repeating: instant, count: expected))
            XCTAssertNil(pages.anchors.first!)
            for index in 1..<expected { XCTAssertEqual(pages.anchors[index], HKQueryAnchor(fromValue: index)) }
            let batches = await outbox.enqueuedBatches
            XCTAssertEqual(batches.count, sizes.prefix(expected).filter { $0 > 0 }.count)
        }
    }

    func testRelayOutcomeDistinguishesPageBoundFromExhaustedTypes() async throws {
        for (sizes, bound, expectedMore) in [([100, 100, 1], 2, true), ([100, 1], 2, false), ([0], 1, false)] {
            let pages = RelaySequenceFake(record: makeSleepRecord(), sizes: sizes)
            let reader = HealthKitReader(healthStore: pages, outboxStore: ReaderOutboxFake(),
                stateStore: ReaderStateStoreFake(), groups: [.sleep], relayBatchPreflight: { _ in }, maxRelayPagesPerType: bound)
            let outcome = try await reader.collectRelayIncremental(deviceID: "device-1", now: instant)
            XCTAssertEqual(outcome.result, .queriedSelectedTypes(hasNewData: sizes.contains { $0 > 0 }))
            XCTAssertEqual(outcome.hasMorePages, expectedMore)
        }
        let pages = RelaySequenceFake(record: makeSleepRecord(), sizes: [0], deletionOnFirstPage: true)
        let reader = HealthKitReader(healthStore: pages, outboxStore: ReaderOutboxFake(),
            stateStore: ReaderStateStoreFake(), groups: [.sleep], relayBatchPreflight: { _ in }, maxRelayPagesPerType: 1)
        let outcome = try await reader.collectRelayIncremental(deviceID: "device-1", now: instant)
        XCTAssertEqual(outcome.result, .queriedSelectedTypes(hasNewData: false))
        XCTAssertTrue(outcome.hasMorePages)
    }

    func testRelayRecoveryOutcomeLeavesFurtherCollectionToNextPass() async throws {
        let outbox = ReaderOutboxFake()
        let state = ReaderStateStoreFake()
        await state.failNextCheckpointCommit(with: ReaderTestError.stateCommitFailed)
        let reader = HealthKitReader(healthStore: RelaySizedPagesFake(oversizeSourceLength: 0), outboxStore: outbox,
            stateStore: state, groups: [.sleep], relayBatchPreflight: { _ in })
        do { _ = try await reader.collectRelayIncremental(deviceID: "device-1", now: instant); XCTFail("commit must fail") }
        catch { XCTAssertEqual((error as? RelayTypeCollectionFailure)?.underlying as? ReaderTestError, .stateCommitFailed) }
        let recovered = try await reader.collectRelayIncremental(deviceID: "device-1", now: instant)
        XCTAssertEqual(recovered, RelayCollectionOutcome(result: .recoveredCheckpoints, hasMorePages: false))
    }

    func testRelayDeletionOnlyPageContinuesEvenWhenNoSnapshotIsVisible() async throws {
        let pages = RelaySequenceFake(record: makeSleepRecord(), sizes: [0, 1], deletionOnFirstPage: true)
        let state = ReaderStateStoreFake()
        let outbox = ReaderOutboxFake()
        let reader = HealthKitReader(healthStore: pages, outboxStore: outbox, stateStore: state, groups: [.sleep],
                                    relayBatchPreflight: { _ in }, maxRelayPagesPerType: 10)
        try await reader.collectIncremental(deviceID: "device-1", now: instant)
        XCTAssertEqual(pages.anchors.count, 2)
        XCTAssertEqual(pages.anchors[1], HKQueryAnchor(fromValue: 1))
        let batches = await outbox.enqueuedBatches
        XCTAssertEqual(batches.count, 1)
    }

    func testRelaySecondPageCapacityOversizeAndCancellationKeepFirstCheckpoint() async throws {
        for failure in 0..<3 {
            let pages = RelaySequenceFake(record: makeSleepRecord(), sizes: [100, 100, 100], cancelOnPage: failure == 2 ? 2 : nil)
            let state = ReaderStateStoreFake()
            let outbox = ReaderOutboxFake()
            if failure == 0 { await outbox.setCapacity(after: 1) }
            var preflightCount = 0
            let reader = HealthKitReader(healthStore: pages, outboxStore: outbox, stateStore: state, groups: [.sleep],
                relayBatchPreflight: { _ in
                    preflightCount += 1
                    if failure == 1 && preflightCount > 1 { throw PhoneOutboxError.batchTooLarge }
                }, maxRelayPagesPerType: 10)
            let task = Task { try await reader.collectIncremental(deviceID: "device-1", now: instant) }
            do { _ = try await task.value; XCTFail("must stop failed page") } catch {}
            let anchor = try await state.anchor(for: HKCategoryTypeIdentifier.sleepAnalysis.rawValue)
            let batches = await outbox.enqueuedBatches
            XCTAssertEqual(anchor, HKQueryAnchor(fromValue: 1))
            XCTAssertEqual(batches.count, 1)
            XCTAssertEqual(pages.anchors.count, failure == 1 ? 8 : 2)
            XCTAssertTrue(pages.anchors.dropFirst().allSatisfy { $0 == HKQueryAnchor(fromValue: 1) })
        }
    }

    func testPersonalRelayShrinksOversizeSecondPageFromSameAnchorAndContinues() async throws {
        let pages = RelaySizedPagesFake(oversizeSourceLength: 20_000)
        let state = ReaderStateStoreFake()
        let outbox = ReaderOutboxFake()
        let reader = HealthKitReader(healthStore: pages, outboxStore: outbox, stateStore: state, groups: [.sleep],
            relayBatchPreflight: { batch in
                if try JSONEncoder().encode(batch).count > 512 * 1024 { throw PhoneOutboxError.batchTooLarge }
            }, maxRelayPagesPerType: 10)
        try await reader.collectIncremental(deviceID: "device-1", now: instant)
        XCTAssertEqual(pages.sleepLimits, [100, 100, 50, 25, 100])
        XCTAssertEqual(pages.sleepAnchors, [nil, HKQueryAnchor(fromValue: 1), HKQueryAnchor(fromValue: 1),
                                           HKQueryAnchor(fromValue: 1), HKQueryAnchor(fromValue: 2)])
        let batches = await outbox.enqueuedBatches
        XCTAssertEqual(batches.map { $0.sleepSegments.count }, [100, 25, 1])
        let anchor = try await state.anchor(for: HKCategoryTypeIdentifier.sleepAnalysis.rawValue)
        XCTAssertEqual(anchor, HKQueryAnchor(fromValue: 3))
    }

    func testPersonalRelaySingleOversizeRetainsPreviousPageAndContinuesOtherTypes() async throws {
        let pages = RelaySizedPagesFake(oversizeSourceLength: 600_000, secondPageCount: 1)
        let state = ReaderStateStoreFake()
        let outbox = ReaderOutboxFake()
        let reader = HealthKitReader(healthStore: pages, outboxStore: outbox, stateStore: state, groups: [.sleep, .body],
            relayBatchPreflight: { batch in
                if try JSONEncoder().encode(batch).count > 512 * 1024 { throw PhoneOutboxError.batchTooLarge }
            }, maxRelayPagesPerType: 10)
        do { try await reader.collectIncremental(deviceID: "device-1", now: instant); XCTFail("oversize record must fail") }
        catch {
            let failure = try XCTUnwrap(error as? RelayTypeCollectionFailure)
            XCTAssertEqual(failure.typeIdentifier, HKCategoryTypeIdentifier.sleepAnalysis.rawValue)
            XCTAssertEqual(failure.underlying as? PhoneOutboxError, .batchTooLarge)
        }
        XCTAssertEqual(pages.sleepLimits, [100, 100, 50, 25, 12, 6, 3, 1])
        XCTAssertTrue(pages.sleepAnchors.dropFirst().allSatisfy { $0 == HKQueryAnchor(fromValue: 1) })
        let sleepAnchor = try await state.anchor(for: HKCategoryTypeIdentifier.sleepAnalysis.rawValue)
        let bodyAnchor = try await state.anchor(for: HKQuantityTypeIdentifier.bodyMass.rawValue)
        XCTAssertEqual(sleepAnchor, HKQueryAnchor(fromValue: 1))
        XCTAssertEqual(bodyAnchor, HKQueryAnchor(fromValue: 1))
        let batches = await outbox.enqueuedBatches
        XCTAssertEqual(batches.count, 2)
        XCTAssertEqual(batches.flatMap(\.sleepSegments).count, 100)
        XCTAssertEqual(batches.flatMap(\.samples).map(\.metricType), ["body_mass_kg"])
    }

    func testRelayCancellationDuringDeletionSnapshotNeverEnqueuesOrCommits() async throws {
        for hasSnapshot in [false, true] {
            let uuid = UUID()
            let pages = RelaySequenceFake(record: makeSleepRecord(), sizes: [0], deletionOnFirstPage: true, deletedUUID: uuid)
            let state = ReaderStateStoreFake()
            if hasSnapshot {
                guard case .sleep(let record) = makeSleepRecord() else { return XCTFail("sleep fixture") }
                await state.seed(snapshot: .init(uuid: uuid, typeIdentifier: HKCategoryTypeIdentifier.sleepAnalysis.rawValue,
                                                 payload: .sleepSegment(HealthPayloadMapper().mapSleep(record))))
            }
            await state.cancelNextSnapshot()
            let outbox = ReaderOutboxFake()
            let reader = HealthKitReader(healthStore: pages, outboxStore: outbox, stateStore: state, groups: [.sleep],
                                        relayBatchPreflight: { _ in }, maxRelayPagesPerType: 10)
            let task = Task { try await reader.collectIncremental(deviceID: "device-1", now: instant) }
            do { _ = try await task.value; XCTFail("must cancel after snapshot") } catch is CancellationError {}
            let batches = await outbox.enqueuedBatches
            let commits = await state.batchCommitCount
            let anchor = try await state.anchor(for: HKCategoryTypeIdentifier.sleepAnalysis.rawValue)
            XCTAssertTrue(batches.isEmpty)
            XCTAssertEqual(commits, 0)
            XCTAssertNil(anchor)
        }
    }

    func testRelayCancellationImmediatelyBeforeEmptyCommitOrEnqueueNeverWrites() async throws {
        for emptyPage in [false, true] {
            let pages = RelaySequenceFake(record: makeSleepRecord(), sizes: [emptyPage ? 0 : 1],
                                          deletionOnFirstPage: emptyPage)
            let state = ReaderStateStoreFake()
            let outbox = ReaderOutboxFake()
            let warnings = ReaderWarningsFake(cancelOnRecord: emptyPage)
            let reader = HealthKitReader(healthStore: pages, outboxStore: outbox, stateStore: state, groups: [.sleep],
                warningReporter: warnings, relayBatchPreflight: { _ in withUnsafeCurrentTask { $0?.cancel() } },
                maxRelayPagesPerType: 10)
            let task = Task { try await reader.collectIncremental(deviceID: "device-1", now: instant) }
            do { _ = try await task.value; XCTFail("must cancel before write") } catch is CancellationError {}
            let batches = await outbox.enqueuedBatches
            let commits = await state.batchCommitCount
            XCTAssertTrue(batches.isEmpty)
            XCTAssertEqual(commits, 0)
        }
    }

    func testProductionAdapterRequestsExactlyOneHundredObjectsPerPage() async throws {
        let started = expectation(description: "anchored query started")
        let executor = AnchoredQueryExecutorFake(started: started)
        let adapter = HealthStoreAdapter(anchoredQueryExecutor: executor)
        let sleepType = try XCTUnwrap(HKObjectType.categoryType(forIdentifier: .sleepAnalysis))
        let anchor = HKQueryAnchor(fromValue: 9)
        let resultAnchor = HKQueryAnchor(fromValue: 10)

        let task = Task {
            try await adapter.anchoredChanges(for: sleepType, anchor: anchor)
        }
        await fulfillment(of: [started], timeout: 1)

        XCTAssertEqual(executor.requestedLimits, [100])
        XCTAssertTrue(executor.requestedAnchors[0] === anchor)
        executor.finish(newAnchor: resultAnchor)
        let result = try await task.value
        XCTAssertTrue(result.newAnchor === resultAnchor)
    }

    func testAdapterCancellationStopsInFlightQueryAndIgnoresLateCallback() async throws {
        let started = expectation(description: "anchored query started")
        let executor = AnchoredQueryExecutorFake(started: started)
        let adapter = HealthStoreAdapter(anchoredQueryExecutor: executor)
        let sleepType = try XCTUnwrap(HKObjectType.categoryType(forIdentifier: .sleepAnalysis))

        let task = Task {
            try await adapter.anchoredChanges(for: sleepType, anchor: nil)
        }
        await fulfillment(of: [started], timeout: 1)
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(executor.cancelCount, 1)

        executor.finish(newAnchor: HKQueryAnchor(fromValue: 1))
        await Task.yield()
        XCTAssertEqual(executor.cancelCount, 1)
    }

    func testAdapterCallbackWinningRaceDoesNotStopOrResumeAgainOnLateCancellation() async throws {
        let started = expectation(description: "anchored query started")
        let executor = AnchoredQueryExecutorFake(started: started)
        let adapter = HealthStoreAdapter(anchoredQueryExecutor: executor)
        let sleepType = try XCTUnwrap(HKObjectType.categoryType(forIdentifier: .sleepAnalysis))
        let resultAnchor = HKQueryAnchor(fromValue: 1)

        let task = Task {
            try await adapter.anchoredChanges(for: sleepType, anchor: nil)
        }
        await fulfillment(of: [started], timeout: 1)
        executor.finish(newAnchor: resultAnchor)
        let result = try await task.value
        task.cancel()
        await Task.yield()

        XCTAssertTrue(result.newAnchor === resultAnchor)
        XCTAssertEqual(executor.cancelCount, 0)
    }

    func testCommitsAllSelectedTypeMutationsInOneAtomicStateCall() async throws {
        let recorder = ReaderEventRecorder()
        let healthStore = ReaderHealthStoreFake()
        let state = ReaderStateStoreFake(recorder: recorder)
        let outbox = ReaderOutboxFake(recorder: recorder)
        let reader = makeReader(
            healthStore: healthStore,
            outbox: outbox,
            state: state,
            groups: [.activity]
        )

        try await reader.collectIncremental(deviceID: "device-1", now: instant)

        let commits = recorder.events.filter { $0.hasPrefix("commit") }
        XCTAssertEqual(commits, ["commitBatch:6"])
    }

    func testConcurrentCollectCoalescesWhileFirstQueryIsBlocked() async throws {
        let started = expectation(description: "first query started")
        let secondFinished = expectation(description: "coalesced collect returned")
        let gate = ReaderAsyncGate()
        let healthStore = BlockingReaderHealthStoreFake(
            gate: gate,
            started: started,
            changes: AnchoredChanges(
                records: [makeSleepRecord()],
                deletedUUIDs: [],
                newAnchor: HKQueryAnchor(fromValue: 1)
            )
        )
        let state = ReaderStateStoreFake()
        let outbox = ReaderOutboxFake()
        let reader = makeReader(
            healthStore: healthStore,
            outbox: outbox,
            state: state,
            groups: [.sleep]
        )

        let first = Task {
            try await reader.collectIncremental(deviceID: "device-1", now: instant)
        }
        await fulfillment(of: [started], timeout: 1)
        let second = Task {
            try await reader.collectIncremental(deviceID: "device-1", now: instant)
            secondFinished.fulfill()
        }

        await fulfillment(of: [secondFinished], timeout: 0.2)
        await gate.open()
        _ = try await first.value
        _ = try await second.value

        XCTAssertEqual(healthStore.queryCount, 1)
        let batches = await outbox.enqueuedBatches
        let commitCount = await state.batchCommitCount
        XCTAssertEqual(batches.count, 1)
        XCTAssertEqual(commitCount, 1)
    }

    func testTwoCollectionsReadOneBoundedPageEachAndContinueFromPageAnchor() async throws {
        let healthStore = ReaderHealthStoreFake()
        let state = ReaderStateStoreFake()
        let outbox = ReaderOutboxFake()
        let identifier = HKCategoryTypeIdentifier.sleepAnalysis.rawValue
        let firstAnchor = HKQueryAnchor(fromValue: 100)
        let secondAnchor = HKQueryAnchor(fromValue: 101)
        healthStore.pages[identifier] = [
            AnchoredChanges(
                records: (0..<100).map { _ in makeSleepRecord() },
                deletedUUIDs: [],
                newAnchor: firstAnchor
            ),
            AnchoredChanges(
                records: [makeSleepRecord()],
                deletedUUIDs: [],
                newAnchor: secondAnchor
            ),
        ]
        let reader = makeReader(
            healthStore: healthStore,
            outbox: outbox,
            state: state,
            groups: [.sleep]
        )

        try await reader.collectIncremental(deviceID: "device-1", now: instant)
        try await reader.collectIncremental(deviceID: "device-1", now: instant)

        let batches = await outbox.enqueuedBatches
        XCTAssertEqual(batches.map { $0.sleepSegments.count }, [100, 1])
        XCTAssertEqual(healthStore.queriedIdentifiers, [identifier, identifier])
        let anchors = healthStore.anchors(for: identifier)
        let storedAnchor = try await state.anchor(for: identifier)
        XCTAssertNil(anchors[0])
        XCTAssertEqual(anchors[1], firstAnchor)
        XCTAssertEqual(storedAnchor, secondAnchor)
    }

    func testInitialEmptyPageRetainsNilAnchorSoLaterVisibleHistoryIsEnqueued() async throws {
        let healthStore = ReaderHealthStoreFake()
        let state = ReaderStateStoreFake()
        let outbox = ReaderOutboxFake()
        let identifier = HKCategoryTypeIdentifier.sleepAnalysis.rawValue
        let invisibleAnchor = HKQueryAnchor(fromValue: 20)
        let visibleAnchor = HKQueryAnchor(fromValue: 21)
        healthStore.pages[identifier] = [
            AnchoredChanges(
                records: [],
                deletedUUIDs: [],
                newAnchor: invisibleAnchor
            ),
            AnchoredChanges(
                records: [makeSleepRecord()],
                deletedUUIDs: [],
                newAnchor: visibleAnchor
            ),
        ]
        let reader = makeReader(
            healthStore: healthStore,
            outbox: outbox,
            state: state,
            groups: [.sleep]
        )

        try await reader.collectIncremental(deviceID: "device-1", now: instant)
        let anchorAfterEmptyPage = try await state.anchor(for: identifier)
        XCTAssertNil(anchorAfterEmptyPage)

        try await reader.collectIncremental(deviceID: "device-1", now: instant)

        let queriedAnchors = healthStore.anchors(for: identifier)
        let batches = await outbox.enqueuedBatches
        let storedAnchor = try await state.anchor(for: identifier)
        XCTAssertEqual(queriedAnchors.count, 2)
        XCTAssertNil(queriedAnchors[0])
        XCTAssertNil(queriedAnchors[1])
        XCTAssertEqual(batches.map { $0.sleepSegments.count }, [1])
        XCTAssertEqual(storedAnchor, visibleAnchor)
    }

    func testEmptyPageRetainsExistingAnchorUntilVisibleChangeReturns() async throws {
        let healthStore = ReaderHealthStoreFake()
        let state = ReaderStateStoreFake()
        let outbox = ReaderOutboxFake()
        let identifier = HKCategoryTypeIdentifier.sleepAnalysis.rawValue
        let oldAnchor = HKQueryAnchor(fromValue: 30)
        let invisibleAnchor = HKQueryAnchor(fromValue: 31)
        let visibleAnchor = HKQueryAnchor(fromValue: 32)
        await state.seed(anchor: oldAnchor, for: identifier)
        healthStore.pages[identifier] = [
            AnchoredChanges(
                records: [],
                deletedUUIDs: [],
                newAnchor: invisibleAnchor
            ),
            AnchoredChanges(
                records: [makeSleepRecord()],
                deletedUUIDs: [],
                newAnchor: visibleAnchor
            ),
        ]
        let reader = makeReader(
            healthStore: healthStore,
            outbox: outbox,
            state: state,
            groups: [.sleep]
        )

        try await reader.collectIncremental(deviceID: "device-1", now: instant)
        let anchorAfterEmptyPage = try await state.anchor(for: identifier)
        XCTAssertEqual(anchorAfterEmptyPage, oldAnchor)

        try await reader.collectIncremental(deviceID: "device-1", now: instant)

        let queriedAnchors = healthStore.anchors(for: identifier)
        let storedAnchor = try await state.anchor(for: identifier)
        XCTAssertEqual(queriedAnchors, [oldAnchor, oldAnchor])
        XCTAssertEqual(storedAnchor, visibleAnchor)
    }

    func testEmptyTypeRetainsOldAnchorWhenAnotherTypeCreatesCheckpoint() async throws {
        let healthStore = ReaderHealthStoreFake()
        let state = ReaderStateStoreFake()
        let outbox = ReaderOutboxFake()
        let emptyIdentifier = HKQuantityTypeIdentifier.distanceWalkingRunning.rawValue
        let visibleIdentifier = HKQuantityTypeIdentifier.stepCount.rawValue
        let oldAnchor = HKQueryAnchor(fromValue: 40)
        let invisibleAnchor = HKQueryAnchor(fromValue: 41)
        await state.seed(anchor: oldAnchor, for: emptyIdentifier)
        healthStore.changes[emptyIdentifier] = AnchoredChanges(
            records: [],
            deletedUUIDs: [],
            newAnchor: invisibleAnchor
        )
        healthStore.changes[visibleIdentifier] = AnchoredChanges(
            records: [
                .quantity(
                    QuantityRecord(
                        uuid: UUID(),
                        originalType: visibleIdentifier,
                        value: 123,
                        unit: "count",
                        start: try RFC3339Timestamp("2026-07-12T07:00:00+08:00"),
                        end: try RFC3339Timestamp("2026-07-12T08:00:00+08:00"),
                        sourceName: "Apple Watch",
                        sourceDevice: "Watch"
                    )
                ),
            ],
            deletedUUIDs: [],
            newAnchor: HKQueryAnchor(fromValue: 42)
        )
        let reader = makeReader(
            healthStore: healthStore,
            outbox: outbox,
            state: state,
            groups: [.activity]
        )

        try await reader.collectIncremental(deviceID: "device-1", now: instant)

        let batches = await outbox.enqueuedBatches
        let storedEmptyAnchor = try await state.anchor(for: emptyIdentifier)
        XCTAssertEqual(batches.map { $0.samples.count }, [1])
        XCTAssertEqual(storedEmptyAnchor, oldAnchor)
    }

    func testCancellationAfterBlockedQueryDoesNotMutateAndReleasesSingleFlightForRetry() async throws {
        let started = expectation(description: "query started")
        let gate = ReaderAsyncGate()
        let healthStore = BlockingReaderHealthStoreFake(
            gate: gate,
            started: started,
            changes: AnchoredChanges(
                records: [makeSleepRecord()],
                deletedUUIDs: [],
                newAnchor: HKQueryAnchor(fromValue: 1)
            )
        )
        let state = ReaderStateStoreFake()
        let outbox = ReaderOutboxFake()
        let reader = makeReader(
            healthStore: healthStore,
            outbox: outbox,
            state: state,
            groups: [.sleep]
        )

        let cancelled = Task {
            try await reader.collectIncremental(deviceID: "device-1", now: instant)
        }
        await fulfillment(of: [started], timeout: 1)
        let overlapping = try await reader.collectIncremental(deviceID: "device-1", now: instant)
        XCTAssertEqual(overlapping, .noQuery)
        cancelled.cancel()
        await gate.open()
        do {
            _ = try await cancelled.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let batchesAfterCancellation = await outbox.enqueuedBatches
        let commitsAfterCancellation = await state.batchCommitCount
        XCTAssertTrue(batchesAfterCancellation.isEmpty)
        XCTAssertEqual(commitsAfterCancellation, 0)

        try await reader.collectIncremental(deviceID: "device-1", now: instant)
        let batchesAfterRetry = await outbox.enqueuedBatches
        let commitsAfterRetry = await state.batchCommitCount
        XCTAssertEqual(healthStore.queryCount, 2)
        XCTAssertEqual(batchesAfterRetry.count, 1)
        XCTAssertEqual(commitsAfterRetry, 1)
    }

    func testQueriesEverySelectedAllowlistedTypeUsingStoredAnchor() async throws {
        let healthStore = ReaderHealthStoreFake()
        let state = ReaderStateStoreFake()
        let outbox = ReaderOutboxFake()
        let oldAnchor = HKQueryAnchor(fromValue: 7)
        let stepIdentifier = HKQuantityTypeIdentifier.stepCount.rawValue
        await state.seed(anchor: oldAnchor, for: stepIdentifier)
        let reader = makeReader(
            healthStore: healthStore,
            outbox: outbox,
            state: state,
            groups: HealthDataGroup.coreGroups
        )

        try await reader.collectIncremental(deviceID: "device-1", now: instant)

        let expected = Set(
            HealthDataGroup.coreGroups
                .flatMap { HealthDataCatalog.readTypes(for: $0) }
                .map(\.identifier)
        )
        XCTAssertEqual(Set(healthStore.queriedIdentifiers), expected)
        XCTAssertEqual(healthStore.queriedIdentifiers.count, expected.count)
        XCTAssertTrue(healthStore.anchor(for: stepIdentifier) === oldAnchor)
        let batches = await outbox.enqueuedBatches
        XCTAssertTrue(batches.isEmpty)
    }

    func testEnqueuesMappedBatchBeforeCommittingAnchorAndSnapshot() async throws {
        let recorder = ReaderEventRecorder()
        let healthStore = ReaderHealthStoreFake()
        let state = ReaderStateStoreFake(recorder: recorder)
        let outbox = ReaderOutboxFake(recorder: recorder)
        let uuid = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let identifier = HKQuantityTypeIdentifier.stepCount.rawValue
        healthStore.changes[identifier] = AnchoredChanges(
            records: [
                .quantity(
                    QuantityRecord(
                        uuid: uuid,
                        originalType: identifier,
                        value: 321,
                        unit: "count",
                        start: try RFC3339Timestamp("2026-07-12T07:00:00+08:00"),
                        end: try RFC3339Timestamp("2026-07-12T08:00:00+08:00"),
                        sourceName: "Apple Watch",
                        sourceDevice: "Watch",
                        operation: .upsert
                    )
                ),
            ],
            deletedUUIDs: [],
            newAnchor: HKQueryAnchor(fromValue: 8)
        )
        let reader = makeReader(
            healthStore: healthStore,
            outbox: outbox,
            state: state,
            groups: [.activity]
        )

        try await reader.collectIncremental(deviceID: "device-1", now: instant)

        XCTAssertEqual(recorder.events.first, "enqueue")
        let batches = await outbox.enqueuedBatches
        let batch = try XCTUnwrap(batches.first)
        XCTAssertEqual(batch.deviceID, "device-1")
        XCTAssertEqual(batch.batchID, batchUUID.uuidString)
        XCTAssertEqual(batch.sentAt.rawValue, "2026-07-12T08:00:00+08:00")
        XCTAssertEqual(batch.source, .healthkit)
        XCTAssertEqual(batch.samples.count, 1)
        XCTAssertEqual(batch.samples.first?.value, 321)
        XCTAssertEqual(batch.samples.first?.unit, "count")
        let storedPayload = try await state.snapshot(for: uuid)?.payload
        XCTAssertEqual(storedPayload, batch.samples.first.map(HealthObjectPayload.sample))
    }

    func testKnownDeletionCreatesTombstoneAndRemovesSnapshotAfterEnqueue() async throws {
        let recorder = ReaderEventRecorder()
        let healthStore = ReaderHealthStoreFake()
        let state = ReaderStateStoreFake(recorder: recorder)
        let outbox = ReaderOutboxFake(recorder: recorder)
        let uuid = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let identifier = HKQuantityTypeIdentifier.bodyMass.rawValue
        let existing = HealthSamplePayload(
            externalUUID: uuid.uuidString,
            metricType: "body_mass_kg",
            originalType: identifier,
            operation: .upsert,
            value: 72.4,
            unit: "kg",
            startTime: try RFC3339Timestamp("2026-07-11T08:00:00+08:00"),
            endTime: try RFC3339Timestamp("2026-07-11T08:00:00+08:00"),
            sourceName: "iPhone",
            sourceDevice: "Phone",
            metadata: nil
        )
        await state.seed(
            snapshot: HealthObjectSnapshot(
                uuid: uuid,
                typeIdentifier: identifier,
                payload: .sample(existing)
            )
        )
        healthStore.changes[identifier] = AnchoredChanges(
            records: [],
            deletedUUIDs: [uuid],
            newAnchor: HKQueryAnchor(fromValue: 2)
        )
        let reader = makeReader(
            healthStore: healthStore,
            outbox: outbox,
            state: state,
            groups: [.body]
        )

        try await reader.collectIncremental(deviceID: "device-1", now: instant)

        let batches = await outbox.enqueuedBatches
        let tombstone = try XCTUnwrap(batches.first?.samples.first)
        XCTAssertEqual(tombstone.externalUUID, uuid.uuidString)
        XCTAssertEqual(tombstone.operation, .delete)
        XCTAssertNil(tombstone.value)
        XCTAssertNil(tombstone.unit)
        let storedSnapshot = try await state.snapshot(for: uuid)
        XCTAssertNil(storedSnapshot)
        XCTAssertEqual(recorder.events.first, "enqueue")
    }

    func testUnknownDeletionWarnsWithoutForgingPayloadAndAdvancesAnchor() async throws {
        let healthStore = ReaderHealthStoreFake()
        let state = ReaderStateStoreFake()
        let outbox = ReaderOutboxFake()
        let warnings = ReaderWarningsFake()
        let uuid = UUID(uuidString: "99999999-8888-7777-6666-555555555555")!
        let identifier = HKCategoryTypeIdentifier.sleepAnalysis.rawValue
        let newAnchor = HKQueryAnchor(fromValue: 4)
        healthStore.changes[identifier] = AnchoredChanges(
            records: [],
            deletedUUIDs: [uuid],
            newAnchor: newAnchor
        )
        let reader = makeReader(
            healthStore: healthStore,
            outbox: outbox,
            state: state,
            groups: [.sleep],
            warnings: warnings
        )

        try await reader.collectIncremental(deviceID: "device-1", now: instant)

        let batches = await outbox.enqueuedBatches
        let storedAnchor = try await state.anchor(for: identifier)
        let messages = await warnings.messages
        XCTAssertTrue(batches.isEmpty)
        XCTAssertTrue(storedAnchor === newAnchor)
        let warning = try XCTUnwrap(messages.first)
        XCTAssertTrue(warning.contains(identifier))
        XCTAssertTrue(warning.localizedCaseInsensitiveContains("partial"))
        XCTAssertFalse(warning.contains(uuid.uuidString))
    }

    func testEnqueueFailureLeavesOldAnchorAndSnapshotUnchanged() async throws {
        let recorder = ReaderEventRecorder()
        let healthStore = ReaderHealthStoreFake()
        let state = ReaderStateStoreFake(recorder: recorder)
        let outbox = ReaderOutboxFake(recorder: recorder)
        await outbox.setFailure(ReaderTestError.enqueueFailed)
        let uuid = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
        let identifier = HKQuantityTypeIdentifier.bodyMass.rawValue
        let oldAnchor = HKQueryAnchor(fromValue: 11)
        let oldPayload = HealthSamplePayload(
            externalUUID: uuid.uuidString,
            metricType: "body_mass_kg",
            originalType: identifier,
            operation: .upsert,
            value: 70,
            unit: "kg",
            startTime: try RFC3339Timestamp("2026-07-10T08:00:00+08:00"),
            endTime: try RFC3339Timestamp("2026-07-10T08:00:00+08:00"),
            sourceName: nil,
            sourceDevice: nil,
            metadata: nil
        )
        let oldSnapshot = HealthObjectSnapshot(
            uuid: uuid,
            typeIdentifier: identifier,
            payload: .sample(oldPayload)
        )
        await state.seed(anchor: oldAnchor, for: identifier)
        await state.seed(snapshot: oldSnapshot)
        healthStore.changes[identifier] = AnchoredChanges(
            records: [
                .quantity(
                    QuantityRecord(
                        uuid: uuid,
                        originalType: identifier,
                        value: 69,
                        unit: "kg",
                        start: oldPayload.startTime,
                        end: oldPayload.endTime,
                        sourceName: nil,
                        sourceDevice: nil
                    )
                ),
            ],
            deletedUUIDs: [],
            newAnchor: HKQueryAnchor(fromValue: 12)
        )
        let reader = makeReader(
            healthStore: healthStore,
            outbox: outbox,
            state: state,
            groups: [.body]
        )

        do {
            try await reader.collectIncremental(deviceID: "device-1", now: instant)
            XCTFail("Expected enqueue failure")
        } catch {
            XCTAssertEqual(error as? ReaderTestError, .enqueueFailed)
        }

        let storedAnchor = try await state.anchor(for: identifier)
        let storedSnapshot = try await state.snapshot(for: uuid)
        XCTAssertTrue(storedAnchor === oldAnchor)
        XCTAssertEqual(storedSnapshot, oldSnapshot)
        XCTAssertEqual(recorder.events, ["enqueue"])
    }

    func testCancellationAfterEnqueueStillCommitsStateAndClearsCheckpoint() async throws {
        let healthStore = ReaderHealthStoreFake()
        let state = ReaderStateStoreFake()
        let outbox = ReaderOutboxFake()
        await outbox.setCancelCurrentTaskOnEnqueue()
        let identifier = HKCategoryTypeIdentifier.sleepAnalysis.rawValue
        let anchor = HKQueryAnchor(fromValue: 31)
        healthStore.changes[identifier] = AnchoredChanges(
            records: [makeSleepRecord()],
            deletedUUIDs: [],
            newAnchor: anchor
        )
        let reader = makeReader(
            healthStore: healthStore,
            outbox: outbox,
            state: state,
            groups: [.sleep]
        )

        let task = Task {
            try await reader.collectIncremental(deviceID: "device-1", now: instant)
        }
        _ = try await task.value

        let commitCount = await state.batchCommitCount
        let batches = await outbox.enqueuedBatches
        let checkpointIDs = await outbox.checkpointedItemIDs()
        let storedAnchor = try await state.anchor(for: identifier)
        XCTAssertTrue(task.isCancelled)
        XCTAssertEqual(commitCount, 1)
        XCTAssertEqual(batches.count, 1)
        XCTAssertTrue(checkpointIDs.isEmpty)
        XCTAssertEqual(storedAnchor, anchor)
    }

    func testStateCommitFailureRecoversSameCheckpointBeforeQueryingOrEnqueueingAgain() async throws {
        let firstHealthStore = ReaderHealthStoreFake()
        let state = ReaderStateStoreFake()
        let outbox = ReaderOutboxFake()
        await state.failNextCheckpointCommit(with: ReaderTestError.stateCommitFailed)
        let identifier = HKCategoryTypeIdentifier.sleepAnalysis.rawValue
        let anchor = HKQueryAnchor(fromValue: 32)
        firstHealthStore.changes[identifier] = AnchoredChanges(
            records: [makeSleepRecord()],
            deletedUUIDs: [],
            newAnchor: anchor
        )
        let firstReader = makeReader(
            healthStore: firstHealthStore,
            outbox: outbox,
            state: state,
            groups: [.sleep]
        )

        do {
            try await firstReader.collectIncremental(deviceID: "device-1", now: instant)
            XCTFail("Expected state commit failure")
        } catch {
            XCTAssertEqual(error as? ReaderTestError, .stateCommitFailed)
        }
        let firstBatches = await outbox.enqueuedBatches
        let originalBatchID = try XCTUnwrap(firstBatches.first?.batchID)
        let firstCheckpointIDs = await outbox.checkpointedItemIDs()
        XCTAssertEqual(firstCheckpointIDs.count, 1)

        await state.failNextCheckpointCommit(with: ReaderTestError.stateCommitFailed)
        let blockedHealthStore = ReaderHealthStoreFake()
        let blockedRecoveryReader = makeReader(
            healthStore: blockedHealthStore,
            outbox: outbox,
            state: state,
            groups: [.sleep]
        )
        do {
            try await blockedRecoveryReader.collectIncremental(
                deviceID: "device-1",
                now: instant
            )
            XCTFail("Expected recovery commit failure")
        } catch {
            XCTAssertEqual(error as? ReaderTestError, .stateCommitFailed)
        }
        let blockedBatches = await outbox.enqueuedBatches
        let blockedCheckpointIDs = await outbox.checkpointedItemIDs()
        XCTAssertTrue(blockedHealthStore.queriedIdentifiers.isEmpty)
        XCTAssertEqual(blockedBatches.map(\.batchID), [originalBatchID])
        XCTAssertEqual(blockedCheckpointIDs.count, 1)

        let recoveryHealthStore = ReaderHealthStoreFake()
        let recoveryReader = makeReader(
            healthStore: recoveryHealthStore,
            outbox: outbox,
            state: state,
            groups: [.sleep]
        )
        let recovery = try await recoveryReader.collectIncremental(deviceID: "device-1", now: instant)
        XCTAssertEqual(recovery, .recoveredCheckpoints)

        let recoveredBatches = await outbox.enqueuedBatches
        let recoveredCheckpointIDs = await outbox.checkpointedItemIDs()
        let recoveredAnchor = try await state.anchor(for: identifier)
        XCTAssertTrue(recoveryHealthStore.queriedIdentifiers.isEmpty)
        XCTAssertEqual(recoveredBatches.map(\.batchID), [originalBatchID])
        XCTAssertTrue(recoveredCheckpointIDs.isEmpty)
        XCTAssertEqual(recoveredAnchor, anchor)
    }

    func testRecoveryAfterCommitBeforeCheckpointClearIsIdempotent() async throws {
        let firstHealthStore = ReaderHealthStoreFake()
        let state = ReaderStateStoreFake()
        let outbox = ReaderOutboxFake()
        await outbox.failNextCheckpointClear(with: ReaderTestError.checkpointClearFailed)
        let identifier = HKCategoryTypeIdentifier.sleepAnalysis.rawValue
        let anchor = HKQueryAnchor(fromValue: 33)
        firstHealthStore.changes[identifier] = AnchoredChanges(
            records: [makeSleepRecord()],
            deletedUUIDs: [],
            newAnchor: anchor
        )
        let firstReader = makeReader(
            healthStore: firstHealthStore,
            outbox: outbox,
            state: state,
            groups: [.sleep]
        )

        do {
            try await firstReader.collectIncremental(deviceID: "device-1", now: instant)
            XCTFail("Expected checkpoint clear failure")
        } catch {
            XCTAssertEqual(error as? ReaderTestError, .checkpointClearFailed)
        }
        let initialCommitCount = await state.batchCommitCount
        let initialCheckpointIDs = await outbox.checkpointedItemIDs()
        XCTAssertEqual(initialCommitCount, 1)
        XCTAssertEqual(initialCheckpointIDs.count, 1)

        let recoveryHealthStore = ReaderHealthStoreFake()
        let recoveryReader = makeReader(
            healthStore: recoveryHealthStore,
            outbox: outbox,
            state: state,
            groups: [.sleep]
        )
        let recovery = try await recoveryReader.collectIncremental(deviceID: "device-1", now: instant)
        XCTAssertEqual(recovery, .recoveredCheckpoints)

        let recoveredCommitCount = await state.batchCommitCount
        let recoveredBatches = await outbox.enqueuedBatches
        let recoveredCheckpointIDs = await outbox.checkpointedItemIDs()
        let recoveredAnchor = try await state.anchor(for: identifier)
        XCTAssertTrue(recoveryHealthStore.queriedIdentifiers.isEmpty)
        XCTAssertEqual(recoveredCommitCount, 2)
        XCTAssertEqual(recoveredBatches.count, 1)
        XCTAssertTrue(recoveredCheckpointIDs.isEmpty)
        XCTAssertEqual(recoveredAnchor, anchor)
    }

    func testProductionAdapterUsesCanonicalUnitAndRealOffsetsAcrossDST() throws {
        let timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let adapter = HealthStoreAdapter(timeZone: timeZone)
        let type = try XCTUnwrap(HKObjectType.quantityType(forIdentifier: .stepCount))
        let sample = HKQuantitySample(
            type: type,
            quantity: HKQuantity(unit: .count(), doubleValue: 42),
            start: date("2026-03-08T07:30:00Z"),
            end: date("2026-03-08T10:30:00Z")
        )

        guard case let .quantity(record) = try adapter.record(for: sample) else {
            return XCTFail("Expected quantity record")
        }

        XCTAssertEqual(record.value, 42)
        XCTAssertEqual(record.unit, "count")
        XCTAssertEqual(record.start.rawValue, "2026-03-07T23:30:00-08:00")
        XCTAssertEqual(record.end.rawValue, "2026-03-08T03:30:00-07:00")
    }

    func testProductionAdapterConvertsBodyFatFractionToServerPercentage() throws {
        let adapter = HealthStoreAdapter(timeZone: TimeZone(secondsFromGMT: 0)!)
        let type = try XCTUnwrap(
            HKObjectType.quantityType(forIdentifier: .bodyFatPercentage)
        )
        let sample = HKQuantitySample(
            type: type,
            quantity: HKQuantity(unit: .percent(), doubleValue: 0.18),
            start: date("2026-07-12T00:00:00Z"),
            end: date("2026-07-12T00:00:00Z")
        )

        guard case let .quantity(record) = try adapter.record(for: sample) else {
            return XCTFail("Expected quantity record")
        }

        let payload = try XCTUnwrap(HealthPayloadMapper().mapQuantity(record))
        XCTAssertEqual(record.value, 18)
        XCTAssertEqual(record.unit, "%")
        XCTAssertEqual(payload.metricType, "body_fat_percentage")
    }

    func testProductionAdapterMapsWorkoutAndSleepContractFields() throws {
        let adapter = HealthStoreAdapter(timeZone: try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai")))
        let start = date("2026-07-12T00:00:00Z")
        let end = date("2026-07-12T00:30:00Z")
        let workout = HKWorkout(
            activityType: .running,
            start: start,
            end: end,
            duration: 1_800,
            totalEnergyBurned: HKQuantity(unit: .kilocalorie(), doubleValue: 120),
            totalDistance: HKQuantity(unit: .meter(), doubleValue: 5_000),
            device: HKDevice(name: "Apple Watch", manufacturer: nil, model: nil, hardwareVersion: nil,
                             firmwareVersion: nil, softwareVersion: nil, localIdentifier: nil, udiDeviceIdentifier: nil),
            metadata: nil
        )
        let sleepType = try XCTUnwrap(HKObjectType.categoryType(forIdentifier: .sleepAnalysis))
        let sleep = HKCategorySample(
            type: sleepType,
            value: HKCategoryValueSleepAnalysis.asleepREM.rawValue,
            start: start,
            end: end
        )

        guard case let .workout(workoutRecord) = try adapter.record(for: workout) else {
            return XCTFail("Expected workout record")
        }
        guard case let .sleep(sleepRecord) = try adapter.record(for: sleep) else {
            return XCTFail("Expected sleep record")
        }

        let mappedWorkout = HealthPayloadMapper().mapWorkout(workoutRecord)
        let mappedSleep = HealthPayloadMapper().mapSleep(sleepRecord)
        XCTAssertEqual(mappedWorkout.workoutType, "running")
        XCTAssertEqual(mappedWorkout.durationSec, 1_800)
        XCTAssertEqual(mappedWorkout.totalEnergyKcal, 120)
        XCTAssertEqual(mappedWorkout.distanceM, 5_000)
        XCTAssertEqual(mappedWorkout.startTime.rawValue, "2026-07-12T08:00:00+08:00")
        XCTAssertEqual(workoutRecord.sourceName, workout.sourceRevision.source.name)
        XCTAssertEqual(workoutRecord.sourceDevice, "Apple Watch")
        XCTAssertEqual(workoutRecord.sourceBundleID, workout.sourceRevision.source.bundleIdentifier)
        XCTAssertEqual(mappedWorkout.sourceName, workout.sourceRevision.source.name)
        XCTAssertEqual(mappedWorkout.sourceDevice, "Apple Watch")
        XCTAssertEqual(mappedWorkout.sourceBundleID, workout.sourceRevision.source.bundleIdentifier)
        XCTAssertEqual(mappedSleep.stage, .rem)
        XCTAssertEqual(mappedSleep.startTime.rawValue, "2026-07-12T08:00:00+08:00")
    }

    func testRelayRequeriesOversizePageFromSameAnchorBeforeCommitting() async throws {
        let page = RelayPageFake(record: makeSleepRecord())
        let state = ReaderStateStoreFake()
        let outbox = ReaderOutboxFake()
        let old = HKQueryAnchor(fromValue: 8)
        let identifier = HKCategoryTypeIdentifier.sleepAnalysis.rawValue
        await state.seed(anchor: old, for: identifier)
        let reader = HealthKitReader(healthStore: page, outboxStore: outbox, stateStore: state, groups: [.sleep],
            batchIDGenerator: { self.batchUUID }, relayBatchPreflight: { batch in
                if batch.sleepSegments.count > 25 { throw PhoneOutboxError.batchTooLarge }
            })
        try await reader.collectIncremental(deviceID: UUID().uuidString.lowercased(), now: instant)
        XCTAssertEqual(page.limits, [100, 50, 25])
        XCTAssertTrue(page.anchors.allSatisfy { $0 === old })
        let batches = await outbox.enqueuedBatches
        XCTAssertEqual(batches.count, 1)
        XCTAssertEqual(batches[0].sleepSegments.count, 25)
        XCTAssertEqual(batches[0].batchID, batchUUID.uuidString.lowercased())
        let committed = try await state.anchor(for: identifier)
        XCTAssertEqual(committed, HKQueryAnchor(fromValue: 25))
    }

    func testRelaySingleOversizeOrCapacityFailureKeepsOldCheckpoint() async throws {
        for capacityFailure in [false, true] {
            let page = RelayPageFake(record: makeSleepRecord())
            let state = ReaderStateStoreFake()
            let outbox = ReaderOutboxFake()
            let old = HKQueryAnchor(fromValue: 9)
            let identifier = HKCategoryTypeIdentifier.sleepAnalysis.rawValue
            await state.seed(anchor: old, for: identifier)
            if capacityFailure { await outbox.setFailure(RelayPageFailure.capacity) }
            let reader = HealthKitReader(healthStore: page, outboxStore: outbox, stateStore: state,
                groups: [.sleep], relayBatchPreflight: { _ in
                    if !capacityFailure { throw PhoneOutboxError.batchTooLarge }
                })
            do { try await reader.collectIncremental(deviceID: UUID().uuidString.lowercased(), now: instant); XCTFail("must pause") }
            catch {
                let failure = try XCTUnwrap(error as? RelayTypeCollectionFailure)
                if capacityFailure { XCTAssertEqual(failure.underlying as? RelayPageFailure, .capacity) }
                else { XCTAssertEqual(failure.underlying as? PhoneOutboxError, .batchTooLarge) }
            }
            let committed = try await state.anchor(for: identifier)
            let batches = await outbox.enqueuedBatches
            XCTAssertEqual(committed, old)
            XCTAssertTrue(batches.isEmpty)
            if !capacityFailure { XCTAssertEqual(page.limits.last, 1) }
        }
    }

    func testRelayCommitsTypesIndividuallyInsteadOfOldCombinedCheckpoint() async throws {
        let recorder = ReaderEventRecorder()
        let page = RelayPageFake(record: makeSleepRecord())
        let state = ReaderStateStoreFake(recorder: recorder)
        let outbox = ReaderOutboxFake(recorder: recorder)
        let reader = HealthKitReader(healthStore: page, outboxStore: outbox, stateStore: state,
            groups: [.sleep, .body], relayBatchPreflight: { _ in })
        try await reader.collectIncremental(deviceID: UUID().uuidString.lowercased(), now: instant)
        let commits = recorder.events.filter { $0.hasPrefix("commit") }
        XCTAssertGreaterThan(commits.count, 1)
        XCTAssertTrue(commits.allSatisfy { $0 == "commitBatch:1" })
    }

    private func makeReader(
        healthStore: any HealthStoreReading,
        outbox: ReaderOutboxFake,
        state: ReaderStateStoreFake,
        groups: Set<HealthDataGroup>,
        warnings: ReaderWarningsFake = ReaderWarningsFake()
    ) -> HealthKitReader {
        HealthKitReader(
            healthStore: healthStore,
            outboxStore: outbox,
            stateStore: state,
            groups: groups,
            timeZone: TimeZone(secondsFromGMT: 8 * 60 * 60)!,
            batchIDGenerator: { self.batchUUID },
            warningReporter: warnings
        )
    }

    private var batchUUID: UUID {
        UUID(uuidString: "12345678-1234-1234-1234-1234567890AB")!
    }

    private var instant: Date {
        date("2026-07-12T00:00:00Z")
    }

    private func date(_ value: String) -> Date {
        ISO8601DateFormatter().date(from: value)!
    }

    private func makeSleepRecord() -> HealthStoreRecord {
        .sleep(
            SleepRecord(
                uuid: UUID(),
                value: HKCategoryValueSleepAnalysis.asleepREM.rawValue,
                start: try! RFC3339Timestamp("2026-07-12T00:00:00+08:00"),
                end: try! RFC3339Timestamp("2026-07-12T01:00:00+08:00"),
                sourceName: "Watch"
            )
        )
    }
}

private final class ReaderHealthStoreFake: HealthStorePageReading {
    var isHealthDataAvailable = true
    var changes: [String: AnchoredChanges] = [:]
    var pages: [String: [AnchoredChanges]] = [:]
    var deniedIdentifier: String?
    var inaccessibleIdentifier: String?
    private(set) var queriedIdentifiers: [String] = []
    private var queriedAnchors: [String: [HKQueryAnchor?]] = [:]

    func requestReadAuthorization(
        readTypes: Set<HKObjectType>
    ) async throws {}

    func anchoredChanges(
        for type: HKSampleType,
        anchor: HKQueryAnchor?
    ) async throws -> AnchoredChanges {
        queriedIdentifiers.append(type.identifier)
        queriedAnchors[type.identifier, default: []].append(anchor)
        if type.identifier == inaccessibleIdentifier {
            throw NSError(domain: HKErrorDomain, code: HKError.Code.errorDatabaseInaccessible.rawValue)
        }
        if type.identifier == deniedIdentifier {
            throw NSError(domain: HKErrorDomain, code: HKError.Code.errorAuthorizationDenied.rawValue)
        }
        if var configuredPages = pages[type.identifier], !configuredPages.isEmpty {
            let page = configuredPages.removeFirst()
            pages[type.identifier] = configuredPages
            return page
        }
        return changes[type.identifier] ?? AnchoredChanges(
            records: [],
            deletedUUIDs: [],
            newAnchor: HKQueryAnchor(fromValue: 1)
        )
    }

    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?, limit: Int) async throws -> AnchoredChanges {
        try await anchoredChanges(for: type, anchor: anchor)
    }

    func anchor(for identifier: String) -> HKQueryAnchor? {
        queriedAnchors[identifier]?.first ?? nil
    }

    func anchors(for identifier: String) -> [HKQueryAnchor?] {
        queriedAnchors[identifier] ?? []
    }
}

private final class ReaderObservingHealthStoreFake: HKHealthStore, @unchecked Sendable {
    private let lock = NSLock()
    private var executed: [HKQuery] = []
    private var stopped: [HKQuery] = []
    var executedQueries: [HKQuery] { lock.withLock { executed } }
    var stoppedQueries: [HKQuery] { lock.withLock { stopped } }

    override func execute(_ query: HKQuery) { lock.withLock { executed.append(query) } }
    override func stop(_ query: HKQuery) { lock.withLock { stopped.append(query) } }
}

private final class ReaderPhoneKeys: PhoneKeyAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]

    func saveNew(_ data: Data, warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws {
        lock.withLock { values[warehouseID + purpose.rawValue + keyID] = data }
    }
    func load(warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws -> Data {
        try lock.withLock {
            guard let value = values[warehouseID + purpose.rawValue + keyID] else {
                throw RelayError.unavailableKeychain(errSecItemNotFound)
            }
            return value
        }
    }
    func delete(warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws {
        _ = lock.withLock { values.removeValue(forKey: warehouseID + purpose.rawValue + keyID) }
    }
}

private final class BlockingReaderHealthStoreFake: HealthStoreReading, @unchecked Sendable {
    let isHealthDataAvailable = true
    private let gate: ReaderAsyncGate
    private let started: XCTestExpectation
    private let changes: AnchoredChanges
    private let lock = NSLock()
    private var queryCountStorage = 0

    var queryCount: Int {
        lock.withLock { queryCountStorage }
    }

    init(gate: ReaderAsyncGate, started: XCTestExpectation, changes: AnchoredChanges) {
        self.gate = gate
        self.started = started
        self.changes = changes
    }

    func requestReadAuthorization(
        readTypes: Set<HKObjectType>
    ) async throws {}

    func anchoredChanges(
        for type: HKSampleType,
        anchor: HKQueryAnchor?
    ) async throws -> AnchoredChanges {
        let queryNumber = lock.withLock {
            queryCountStorage += 1
            return queryCountStorage
        }
        if queryNumber == 1 {
            started.fulfill()
        }
        await gate.wait()
        return changes
    }
}

private actor ReaderAsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen {
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

private final class AnchoredQueryExecutorFake: HealthAnchoredQueryExecuting, @unchecked Sendable {
    private final class Token: HealthAnchoredQueryCancelling, @unchecked Sendable {
        private let onCancel: @Sendable () -> Void

        init(onCancel: @escaping @Sendable () -> Void) {
            self.onCancel = onCancel
        }

        func cancel() {
            onCancel()
        }
    }

    private let lock = NSLock()
    private let started: XCTestExpectation
    private var completion: HealthAnchoredQueryCompletion?
    private var limitsStorage: [Int] = []
    private var anchorsStorage: [HKQueryAnchor?] = []
    private var cancelCountStorage = 0
    private var startDatesStorage: [Date?] = []
    var requestedStartDates: [Date?] { lock.withLock { startDatesStorage } }

    var requestedLimits: [Int] {
        lock.withLock { limitsStorage }
    }

    var requestedAnchors: [HKQueryAnchor?] {
        lock.withLock { anchorsStorage }
    }

    var cancelCount: Int {
        lock.withLock { cancelCountStorage }
    }

    init(started: XCTestExpectation) {
        self.started = started
    }

    func execute(type: HKSampleType, anchor: HKQueryAnchor?, limit: Int, sampleStartDate: Date?,
                 completion: @escaping HealthAnchoredQueryCompletion) -> any HealthAnchoredQueryCancelling {
        lock.withLock { startDatesStorage.append(sampleStartDate) }
        return execute(type: type, anchor: anchor, limit: limit, completion: completion)
    }

    func execute(
        type: HKSampleType,
        anchor: HKQueryAnchor?,
        limit: Int,
        completion: @escaping HealthAnchoredQueryCompletion
    ) -> any HealthAnchoredQueryCancelling {
        lock.withLock {
            limitsStorage.append(limit)
            anchorsStorage.append(anchor)
            self.completion = completion
        }
        started.fulfill()
        return Token { [weak self] in
            self?.lock.withLock {
                self?.cancelCountStorage += 1
            }
        }
    }

    func finish(newAnchor: HKQueryAnchor) {
        let completion = lock.withLock { self.completion }
        completion?([], [], newAnchor, nil)
    }
}

private actor ReaderOutboxFake: HealthBatchEnqueuing {
    private struct Entry {
        let id: UUID
        let batch: IngestBatch
        let now: Date
        var checkpoint: HealthStateCheckpoint?
    }

    private var entries: [Entry] = []
    private let recorder: ReaderEventRecorder?
    private var failure: Error?
    private var checkpointClearFailure: Error?
    private var cancelCurrentTaskOnEnqueue = false
    private var cancelOnCheckpointClear = false
    private var capacityAfter: Int?

    func setCapacity(after count: Int) { capacityAfter = count }

    var enqueuedBatches: [IngestBatch] {
        entries.map(\.batch)
    }
    var enqueuedDates: [Date] { entries.map(\.now) }

    init(recorder: ReaderEventRecorder? = nil) {
        self.recorder = recorder
    }

    func setFailure(_ error: Error) {
        failure = error
    }

    func setCancelCurrentTaskOnEnqueue() {
        cancelCurrentTaskOnEnqueue = true
    }
    func cancelTaskOnCheckpointClear() { cancelOnCheckpointClear = true }

    func failNextCheckpointClear(with error: Error) {
        checkpointClearFailure = error
    }

    func enqueue(
        batch: IngestBatch,
        checkpoint: HealthStateCheckpoint,
        now: Date
    ) throws -> UUID {
        recorder?.append("enqueue")
        if let capacityAfter, entries.count >= capacityAfter { throw RelayPageFailure.capacity }
        if let failure {
            throw failure
        }
        let id = UUID()
        entries.append(Entry(id: id, batch: batch, now: now, checkpoint: checkpoint))
        if cancelCurrentTaskOnEnqueue {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        return id
    }

    func checkpointedItemIDs() -> [UUID] {
        entries.compactMap { $0.checkpoint == nil ? nil : $0.id }
    }

    func checkpoint(for id: UUID) throws -> HealthStateCheckpoint? {
        entries.first { $0.id == id }?.checkpoint
    }

    func markCheckpointCommitted(_ id: UUID) throws {
        if let checkpointClearFailure {
            self.checkpointClearFailure = nil
            throw checkpointClearFailure
        }
        guard let index = entries.firstIndex(where: { $0.id == id }) else {
            return
        }
        entries[index].checkpoint = nil
        if cancelOnCheckpointClear {
            cancelOnCheckpointClear = false
            withUnsafeCurrentTask { $0?.cancel() }
        }
    }
}

private actor ReaderStateStoreFake: HealthStatePersisting {
    private var anchors: [String: HKQueryAnchor] = [:]
    private var snapshots: [UUID: HealthObjectSnapshot] = [:]
    private let recorder: ReaderEventRecorder?
    private(set) var batchCommitCount = 0
    private var checkpointCommitFailure: Error?
    private var cancelOnSnapshot = false

    func cancelNextSnapshot() { cancelOnSnapshot = true }

    init(recorder: ReaderEventRecorder? = nil) {
        self.recorder = recorder
    }

    func seed(anchor: HKQueryAnchor, for identifier: String) {
        anchors[identifier] = anchor
    }

    func seed(snapshot: HealthObjectSnapshot) {
        snapshots[snapshot.uuid] = snapshot
    }

    func failNextCheckpointCommit(with error: Error) {
        checkpointCommitFailure = error
    }

    func anchor(for typeIdentifier: String) throws -> HKQueryAnchor? {
        anchors[typeIdentifier]
    }

    func snapshot(for uuid: UUID) throws -> HealthObjectSnapshot? {
        if cancelOnSnapshot { cancelOnSnapshot = false; withUnsafeCurrentTask { $0?.cancel() } }
        return snapshots[uuid]
    }

    func commit(changes: [HealthStateChange]) throws {
        try apply(changes)
    }

    func commit(checkpoint: HealthStateCheckpoint) throws {
        if let checkpointCommitFailure {
            self.checkpointCommitFailure = nil
            throw checkpointCommitFailure
        }
        try apply(checkpoint.stateChanges())
    }

    private func apply(_ changes: [HealthStateChange]) throws {
        batchCommitCount += 1
        recorder?.append("commitBatch:\(changes.count)")
        for change in changes {
            anchors[change.typeIdentifier] = change.anchor
            for snapshot in change.snapshots {
                snapshots[snapshot.uuid] = snapshot
            }
            for uuid in change.removedUUIDs {
                snapshots.removeValue(forKey: uuid)
            }
        }
    }
}

private actor ReaderWarningsFake: HealthReaderWarningReporting {
    private(set) var messages: [String] = []
    private let cancelOnRecord: Bool

    init(cancelOnRecord: Bool = false) { self.cancelOnRecord = cancelOnRecord }

    func recordPartialSync(typeIdentifier: String) {
        messages.append("Partial HealthKit sync for \(typeIdentifier)")
        if cancelOnRecord { withUnsafeCurrentTask { $0?.cancel() } }
    }
}

private final class CollectionProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [RelayCollectionProgress] = []
    var events: [RelayCollectionProgress] { lock.withLock { storage } }
    func append(_ progress: RelayCollectionProgress) { lock.withLock { storage.append(progress) } }
}

private final class ReaderEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    var events: [String] {
        lock.withLock { storage }
    }

    func append(_ event: String) {
        lock.withLock {
            storage.append(event)
        }
    }
}

private enum ReaderTestError: Error, Equatable {
    case queryFailed
    case enqueueFailed
    case stateCommitFailed
    case checkpointClearFailed
}

// Shared by reader and real PhoneOutbox tests. The second page deletes an object from page one.
final class RelayOrderedPagesFake: HealthStorePageReading {
    static let batchIDs = [UUID(uuidString: "ffffffff-ffff-4fff-afff-ffffffffffff")!,
                           UUID(uuidString: "00000000-0000-4000-8000-000000000000")!]
    let deletedUUID = UUID()
    var isHealthDataAvailable = true
    func requestReadAuthorization(readTypes: Set<HKObjectType>) async throws {}
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?) async throws -> AnchoredChanges {
        try await anchoredChanges(for: type, anchor: anchor, limit: 100)
    }
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?, limit: Int) async throws -> AnchoredChanges {
        guard type.identifier == HKCategoryTypeIdentifier.sleepAnalysis.rawValue else {
            return AnchoredChanges(records: [], deletedUUIDs: [], newAnchor: anchor)
        }
        if anchor == nil {
            let start = try RFC3339Timestamp("2026-11-24T08:00:00Z")
            let end = try RFC3339Timestamp("2026-11-24T09:00:00Z")
            let records: [HealthStoreRecord] = (0..<limit).map { index in
                .sleep(.init(uuid: index == 0 ? deletedUUID : UUID(), value: HKCategoryValueSleepAnalysis.asleepCore.rawValue,
                             start: start, end: end, sourceName: "ORDER_TEST_SOURCE"))
            }
            return AnchoredChanges(records: records, deletedUUIDs: [], newAnchor: HKQueryAnchor(fromValue: 1))
        }
        if anchor == HKQueryAnchor(fromValue: 1) {
            return AnchoredChanges(records: [], deletedUUIDs: [deletedUUID], newAnchor: HKQueryAnchor(fromValue: 2))
        }
        return AnchoredChanges(records: [], deletedUUIDs: [], newAnchor: anchor)
    }
}

private final class RelaySequenceFake: HealthStorePageReading {
    var isHealthDataAvailable = true
    let record: HealthStoreRecord
    let sizes: [Int]
    let deletionOnFirstPage: Bool
    let cancelOnPage: Int?
    let deletedUUID: UUID
    var anchors: [HKQueryAnchor?] = []
    var startDates: [Date?] = []

    init(record: HealthStoreRecord, sizes: [Int], deletionOnFirstPage: Bool = false, cancelOnPage: Int? = nil,
         deletedUUID: UUID = UUID()) {
        self.record = record; self.sizes = sizes
        self.deletionOnFirstPage = deletionOnFirstPage; self.cancelOnPage = cancelOnPage
        self.deletedUUID = deletedUUID
    }
    func requestReadAuthorization(readTypes: Set<HKObjectType>) async throws {}
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?) async throws -> AnchoredChanges {
        try await anchoredChanges(for: type, anchor: anchor, limit: 100)
    }
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?, limit: Int) async throws -> AnchoredChanges {
        try await anchoredChanges(for: type, anchor: anchor, limit: limit, sampleStartDate: nil)
    }
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?, limit: Int, sampleStartDate: Date?) async throws -> AnchoredChanges {
        anchors.append(anchor); startDates.append(sampleStartDate)
        let page = anchors.count
        if page == cancelOnPage { withUnsafeCurrentTask { $0?.cancel() } }
        // Distinct pages represent distinct immutable objects; replay is tested separately.
        let records: [HealthStoreRecord] = (0..<min(limit, sizes[min(page - 1, sizes.count - 1)])).map { index in
            if page == 1 && index == 0 { return record }
            if case .sleep(let sleep) = record {
                return .sleep(SleepRecord(uuid: UUID(), value: sleep.value, start: sleep.start, end: sleep.end,
                                          sourceName: sleep.sourceName))
            }
            return record
        }
        return AnchoredChanges(records: records,
            deletedUUIDs: deletionOnFirstPage && page == 1 ? [deletedUUID] : [], newAnchor: HKQueryAnchor(fromValue: page))
    }
}

private final class RelayOversizeBudgetPagesFake: HealthStorePageReading {
    let isHealthDataAvailable = true
    let records: [HealthStoreRecord]
    var limits: [Int] = []
    var anchors: [HKQueryAnchor?] = []
    private var offsets: [HKQueryAnchor: Int] = [:]

    init(records: [HealthStoreRecord]) { self.records = records }
    func requestReadAuthorization(readTypes: Set<HKObjectType>) async throws {}
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?) async throws -> AnchoredChanges {
        try await anchoredChanges(for: type, anchor: anchor, limit: 100)
    }
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?, limit: Int) async throws -> AnchoredChanges {
        limits.append(limit)
        anchors.append(anchor)
        let offset = anchor.flatMap { offsets[$0] } ?? 0
        let page = Array(records.dropFirst(offset).prefix(limit))
        let next = HKQueryAnchor(fromValue: offset + page.count)
        offsets[next] = offset + page.count
        return AnchoredChanges(records: page, deletedUUIDs: [], newAnchor: next)
    }
}

private final class RelaySizedPagesFake: HealthStorePageReading {
    var isHealthDataAvailable = true
    var failSleepQuery = false
    let oversizeSourceLength: Int
    let secondPageCount: Int
    var sleepLimits: [Int] = []
    var sleepAnchors: [HKQueryAnchor?] = []
    private let start = try! RFC3339Timestamp("2026-11-24T08:00:00Z")
    private let end = try! RFC3339Timestamp("2026-11-24T09:00:00Z")

    init(oversizeSourceLength: Int, secondPageCount: Int = 100) {
        self.oversizeSourceLength = oversizeSourceLength; self.secondPageCount = secondPageCount
    }
    func requestReadAuthorization(readTypes: Set<HKObjectType>) async throws {}
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?) async throws -> AnchoredChanges {
        try await anchoredChanges(for: type, anchor: anchor, limit: 100)
    }
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?, limit: Int) async throws -> AnchoredChanges {
        if type.identifier == HKCategoryTypeIdentifier.sleepAnalysis.rawValue {
            sleepLimits.append(limit); sleepAnchors.append(anchor)
            if failSleepQuery { throw ReaderTestError.queryFailed }
            let page = anchor == nil ? 0 : (anchor == HKQueryAnchor(fromValue: 1) ? 1 : 2)
            let size = page == 0 ? 100 : (page == 1 ? secondPageCount : 1)
            let record = HealthStoreRecord.sleep(.init(uuid: UUID(), value: HKCategoryValueSleepAnalysis.asleepCore.rawValue,
                start: start, end: end, sourceName: page == 1 ? String(repeating: "x", count: oversizeSourceLength) : "TEST"))
            return AnchoredChanges(records: Array(repeating: record, count: min(limit, size)), deletedUUIDs: [],
                                   newAnchor: HKQueryAnchor(fromValue: page + 1))
        }
        if type.identifier == HKQuantityTypeIdentifier.bodyMass.rawValue && anchor == nil {
            return AnchoredChanges(records: [.quantity(.init(uuid: UUID(), originalType: type.identifier, value: 70,
                unit: "kg", start: start, end: end, sourceName: "TEST", sourceDevice: nil))],
                deletedUUIDs: [], newAnchor: HKQueryAnchor(fromValue: 1))
        }
        return AnchoredChanges(records: [], deletedUUIDs: [], newAnchor: anchor)
    }
}

private enum RelayPageFailure: Error, Equatable { case capacity }
private final class RelayPageFake: HealthStorePageReading {
    var isHealthDataAvailable = true
    let record: HealthStoreRecord
    var limits: [Int] = []
    var anchors: [HKQueryAnchor?] = []
    init(record: HealthStoreRecord) { self.record = record }
    func requestReadAuthorization(readTypes: Set<HKObjectType>) async throws {}
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?) async throws -> AnchoredChanges {
        try await anchoredChanges(for: type, anchor: anchor, limit: 100)
    }
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?, limit: Int) async throws -> AnchoredChanges {
        limits.append(limit); anchors.append(anchor)
        let records: [HealthStoreRecord] = type.identifier == HKCategoryTypeIdentifier.sleepAnalysis.rawValue
            ? Array(repeating: record, count: limit) : []
        return AnchoredChanges(records: records, deletedUUIDs: [], newAnchor: HKQueryAnchor(fromValue: limit))
    }
}
