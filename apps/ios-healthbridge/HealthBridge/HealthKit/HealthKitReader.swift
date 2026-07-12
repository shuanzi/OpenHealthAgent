import Foundation
import HealthKit
import OSLog

protocol HealthBatchEnqueuing: Actor {
    func enqueue(_ batch: IngestBatch, now: Date) throws -> UUID
}

extension FileOutboxStore: HealthBatchEnqueuing {}

protocol HealthStatePersisting: Actor {
    func anchor(for typeIdentifier: String) throws -> HKQueryAnchor?
    func snapshot(for uuid: UUID) throws -> HealthObjectSnapshot?
    func commit(
        typeIdentifier: String,
        anchor: HKQueryAnchor?,
        snapshots: [HealthObjectSnapshot],
        removedUUIDs: Set<UUID>
    ) throws
}

extension HealthStateStore: HealthStatePersisting {}

protocol HealthReaderWarningReporting: Actor {
    func recordPartialSync(typeIdentifier: String)
}

actor HealthReaderLogger: HealthReaderWarningReporting {
    private let logger = Logger(
        subsystem: "local.openhealthagent.HealthBridge",
        category: "HealthKitReader"
    )

    func recordPartialSync(typeIdentifier: String) {
        logger.warning(
            "Partial HealthKit sync: skipped deletion without snapshot for type \(typeIdentifier, privacy: .public)"
        )
    }
}

actor HealthKitReader {
    private struct PendingCommit {
        let typeIdentifier: String
        let anchor: HKQueryAnchor?
        let snapshots: [HealthObjectSnapshot]
        let removedUUIDs: Set<UUID>
    }

    private let healthStore: any HealthStoreReading
    private let outboxStore: any HealthBatchEnqueuing
    private let stateStore: any HealthStatePersisting
    private let groups: Set<HealthDataGroup>
    private let timestampFormatter: RFC3339TimestampFormatter
    private let batchIDGenerator: () -> UUID
    private let warningReporter: any HealthReaderWarningReporting
    private let mapper = HealthPayloadMapper()

    init(
        healthStore: any HealthStoreReading,
        outboxStore: any HealthBatchEnqueuing,
        stateStore: any HealthStatePersisting,
        groups: Set<HealthDataGroup> = Set(HealthDataGroup.allCases),
        timeZone: TimeZone = .current,
        batchIDGenerator: @escaping () -> UUID = UUID.init,
        warningReporter: any HealthReaderWarningReporting = HealthReaderLogger()
    ) {
        self.healthStore = healthStore
        self.outboxStore = outboxStore
        self.stateStore = stateStore
        self.groups = groups
        timestampFormatter = RFC3339TimestampFormatter(timeZone: timeZone)
        self.batchIDGenerator = batchIDGenerator
        self.warningReporter = warningReporter
    }

    func collectIncremental(deviceID: String, now: Date = Date()) async throws {
        var samples: [HealthSamplePayload] = []
        var workouts: [WorkoutPayload] = []
        var sleepSegments: [SleepSegmentPayload] = []
        var pendingCommits: [PendingCommit] = []

        let selectedTypes = Set(groups.flatMap { HealthDataCatalog.readTypes(for: $0) })
            .sorted { $0.identifier < $1.identifier }

        for type in selectedTypes {
            let typeIdentifier = type.identifier
            let oldAnchor = try await stateStore.anchor(for: typeIdentifier)
            let changes = try await healthStore.anchoredChanges(for: type, anchor: oldAnchor)
            var newSnapshots: [HealthObjectSnapshot] = []
            var removedUUIDs: Set<UUID> = []

            for record in changes.records {
                let payload = try map(record)
                append(payload, samples: &samples, workouts: &workouts, sleepSegments: &sleepSegments)
                newSnapshots.append(
                    HealthObjectSnapshot(
                        uuid: record.uuid,
                        typeIdentifier: typeIdentifier,
                        payload: payload
                    )
                )
            }

            for uuid in changes.deletedUUIDs {
                guard let snapshot = try await stateStore.snapshot(for: uuid),
                      snapshot.typeIdentifier == typeIdentifier else {
                    await warningReporter.recordPartialSync(typeIdentifier: typeIdentifier)
                    continue
                }

                let tombstone = Self.tombstone(from: snapshot.payload)
                append(tombstone, samples: &samples, workouts: &workouts, sleepSegments: &sleepSegments)
                removedUUIDs.insert(uuid)
            }

            pendingCommits.append(
                PendingCommit(
                    typeIdentifier: typeIdentifier,
                    anchor: changes.newAnchor,
                    snapshots: newSnapshots,
                    removedUUIDs: removedUUIDs
                )
            )
        }

        if !samples.isEmpty || !workouts.isEmpty || !sleepSegments.isEmpty {
            let batch = IngestBatch(
                deviceID: deviceID,
                batchID: batchIDGenerator().uuidString,
                sentAt: try timestampFormatter.timestamp(for: now),
                source: .healthkit,
                samples: samples,
                workouts: workouts,
                sleepSegments: sleepSegments
            )
            _ = try await outboxStore.enqueue(batch, now: now)
        }

        for pending in pendingCommits {
            try await stateStore.commit(
                typeIdentifier: pending.typeIdentifier,
                anchor: pending.anchor,
                snapshots: pending.snapshots,
                removedUUIDs: pending.removedUUIDs
            )
        }
    }

    private func map(_ record: HealthStoreRecord) throws -> HealthObjectPayload {
        switch record {
        case let .quantity(quantity): .sample(try mapper.mapQuantity(quantity))
        case let .workout(workout): .workout(mapper.mapWorkout(workout))
        case let .sleep(sleep): .sleepSegment(mapper.mapSleep(sleep))
        }
    }

    private func append(
        _ payload: HealthObjectPayload,
        samples: inout [HealthSamplePayload],
        workouts: inout [WorkoutPayload],
        sleepSegments: inout [SleepSegmentPayload]
    ) {
        switch payload {
        case let .sample(sample): samples.append(sample)
        case let .workout(workout): workouts.append(workout)
        case let .sleepSegment(sleep): sleepSegments.append(sleep)
        }
    }

    private static func tombstone(from payload: HealthObjectPayload) -> HealthObjectPayload {
        switch payload {
        case let .sample(sample):
            .sample(
                HealthSamplePayload(
                    externalUUID: sample.externalUUID,
                    metricType: sample.metricType,
                    originalType: sample.originalType,
                    operation: .delete,
                    value: nil,
                    unit: nil,
                    startTime: sample.startTime,
                    endTime: sample.endTime,
                    sourceName: sample.sourceName,
                    sourceDevice: sample.sourceDevice,
                    metadata: sample.metadata
                )
            )
        case let .workout(workout):
            .workout(
                WorkoutPayload(
                    externalUUID: workout.externalUUID,
                    workoutType: workout.workoutType,
                    operation: .delete,
                    startTime: workout.startTime,
                    endTime: workout.endTime,
                    durationSec: nil,
                    totalEnergyKcal: nil,
                    distanceM: nil,
                    averageHeartRate: nil,
                    maxHeartRate: nil
                )
            )
        case let .sleepSegment(sleep):
            .sleepSegment(
                SleepSegmentPayload(
                    externalUUID: sleep.externalUUID,
                    stage: sleep.stage,
                    operation: .delete,
                    startTime: sleep.startTime,
                    endTime: sleep.endTime,
                    sourceName: sleep.sourceName
                )
            )
        }
    }
}

private extension HealthStoreRecord {
    var uuid: UUID {
        switch self {
        case let .quantity(record): record.uuid
        case let .workout(record): record.uuid
        case let .sleep(record): record.uuid
        }
    }
}
