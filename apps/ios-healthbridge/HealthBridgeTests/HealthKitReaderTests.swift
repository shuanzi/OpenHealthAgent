import HealthKit
import XCTest
@testable import HealthBridge

final class HealthKitReaderTests: XCTestCase {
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
            groups: Set(HealthDataGroup.allCases)
        )

        try await reader.collectIncremental(deviceID: "device-1", now: instant)

        let expected = Set(
            HealthDataGroup.allCases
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
        XCTAssertEqual(mappedSleep.stage, .rem)
        XCTAssertEqual(mappedSleep.startTime.rawValue, "2026-07-12T08:00:00+08:00")
    }

    private func makeReader(
        healthStore: ReaderHealthStoreFake,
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
}

private final class ReaderHealthStoreFake: HealthStoreReading {
    var isHealthDataAvailable = true
    var changes: [String: AnchoredChanges] = [:]
    private(set) var queriedIdentifiers: [String] = []
    private var queriedAnchors: [String: HKQueryAnchor?] = [:]

    func requestAuthorization(
        toShare shareTypes: Set<HKSampleType>,
        read readTypes: Set<HKObjectType>
    ) async throws {}

    func anchoredChanges(
        for type: HKSampleType,
        anchor: HKQueryAnchor?
    ) async throws -> AnchoredChanges {
        queriedIdentifiers.append(type.identifier)
        queriedAnchors[type.identifier] = anchor
        return changes[type.identifier] ?? AnchoredChanges(
            records: [],
            deletedUUIDs: [],
            newAnchor: HKQueryAnchor(fromValue: 1)
        )
    }

    func anchor(for identifier: String) -> HKQueryAnchor? {
        queriedAnchors[identifier] ?? nil
    }
}

private actor ReaderOutboxFake: HealthBatchEnqueuing {
    private(set) var enqueuedBatches: [IngestBatch] = []
    private let recorder: ReaderEventRecorder?
    private var failure: Error?

    init(recorder: ReaderEventRecorder? = nil) {
        self.recorder = recorder
    }

    func setFailure(_ error: Error) {
        failure = error
    }

    func enqueue(_ batch: IngestBatch, now: Date) throws -> UUID {
        recorder?.append("enqueue")
        if let failure {
            throw failure
        }
        enqueuedBatches.append(batch)
        return UUID()
    }
}

private actor ReaderStateStoreFake: HealthStatePersisting {
    private var anchors: [String: HKQueryAnchor] = [:]
    private var snapshots: [UUID: HealthObjectSnapshot] = [:]
    private let recorder: ReaderEventRecorder?

    init(recorder: ReaderEventRecorder? = nil) {
        self.recorder = recorder
    }

    func seed(anchor: HKQueryAnchor, for identifier: String) {
        anchors[identifier] = anchor
    }

    func seed(snapshot: HealthObjectSnapshot) {
        snapshots[snapshot.uuid] = snapshot
    }

    func anchor(for typeIdentifier: String) throws -> HKQueryAnchor? {
        anchors[typeIdentifier]
    }

    func snapshot(for uuid: UUID) throws -> HealthObjectSnapshot? {
        snapshots[uuid]
    }

    func commit(
        typeIdentifier: String,
        anchor: HKQueryAnchor?,
        snapshots newSnapshots: [HealthObjectSnapshot],
        removedUUIDs: Set<UUID>
    ) throws {
        recorder?.append("commit:\(typeIdentifier)")
        anchors[typeIdentifier] = anchor
        for snapshot in newSnapshots {
            snapshots[snapshot.uuid] = snapshot
        }
        for uuid in removedUUIDs {
            snapshots.removeValue(forKey: uuid)
        }
    }
}

private actor ReaderWarningsFake: HealthReaderWarningReporting {
    private(set) var messages: [String] = []

    func recordPartialSync(typeIdentifier: String) {
        messages.append("Partial HealthKit sync for \(typeIdentifier)")
    }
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
    case enqueueFailed
}
