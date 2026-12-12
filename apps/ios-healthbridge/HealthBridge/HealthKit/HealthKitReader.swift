import Foundation
import HealthKit
import OSLog
import RelayPhone
import RelaySecurity

protocol HealthBatchEnqueuing: Actor {
    func enqueue(
        batch: IngestBatch,
        checkpoint: HealthStateCheckpoint,
        now: Date
    ) async throws -> UUID
    func checkpointedItemIDs() async throws -> [UUID]
    func checkpoint(for id: UUID) async throws -> HealthStateCheckpoint?
    func markCheckpointCommitted(_ id: UUID) async throws
}

extension FileOutboxStore: HealthBatchEnqueuing {}

protocol HealthStatePersisting: Actor {
    func anchor(for typeIdentifier: String) throws -> HKQueryAnchor?
    func snapshot(for uuid: UUID) throws -> HealthObjectSnapshot?
    func commit(changes: [HealthStateChange]) throws
    func commit(checkpoint: HealthStateCheckpoint) throws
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

enum HealthCollectionResult: Equatable, Sendable {
    // Selected types were queried and checkpoints committed where access was available.
    case queriedSelectedTypes(hasNewData: Bool)
    case recoveredCheckpoints
    case noQuery
}

struct RelayCollectionOutcome: Equatable, Sendable {
    let result: HealthCollectionResult
    let hasMorePages: Bool
}

struct RelayCollectionProgress: Equatable, Sendable {
    var completedTypes: Int
    let totalTypes: Int
    var currentTypeIdentifier: String?
    var enqueuedBatches: Int
    var enqueuedBatchIDs: Set<String> = []
}

struct RelayTypeCollectionFailure: Error {
    let typeIdentifier: String
    let underlying: Error
    let hasMorePages: Bool

    var summary: RelayCollectionFailureSummary {
        RelayCollectionFailureSummary(typeIdentifier: typeIdentifier, category: .init(underlying))
    }
}

enum RelayCollectionFailureCategory: String, Codable {
    case encoding, size, capacity, healthData, storage

    init(_ error: Error) {
        switch error {
        case PhoneOutboxError.invalidBatch, RelayError.invalidProtocol, is EncodingError, is RFC3339TimestampError: self = .encoding
        case PhoneOutboxError.batchTooLarge: self = .size
        case PhoneOutboxError.capacity: self = .capacity
        case is HKError: self = .healthData
        default: self = .storage
        }
    }

    var text: String {
        switch self {
        case .encoding: "数据编码校验失败"
        case .size: "批次体积超限"
        case .capacity: "本机队列容量已满"
        case .healthData: "健康数据读取失败"
        case .storage: "读取或受保护存储不可用"
        }
    }
}

struct RelayCollectionFailureSummary: Codable, Equatable {
    let typeIdentifier: String
    let category: RelayCollectionFailureCategory

    var message: String {
        "\(HealthDataCatalog.displayName(for: typeIdentifier))（\(category.text)），原读取位置与队列保留。"
    }
}

actor HealthKitReader {
    private let healthStore: any HealthStoreReading
    private let outboxStore: any HealthBatchEnqueuing
    private let stateStore: any HealthStatePersisting
    private let groups: Set<HealthDataGroup>
    private let timestampFormatter: RFC3339TimestampFormatter
    private let batchIDGenerator: () -> UUID
    private let warningReporter: any HealthReaderWarningReporting
    private let mapper = HealthPayloadMapper()
    private var isCollecting = false
    private let relayBatchPreflight: ((IngestBatch) throws -> Void)?
    private let sampleStartDate: Date?
    private let maxRelayPagesPerType: Int

    init(
        healthStore: any HealthStoreReading,
        outboxStore: any HealthBatchEnqueuing,
        stateStore: any HealthStatePersisting,
        groups: Set<HealthDataGroup> = HealthDataGroup.coreGroups,
        timeZone: TimeZone = .current,
        batchIDGenerator: @escaping () -> UUID = UUID.init,
        warningReporter: any HealthReaderWarningReporting = HealthReaderLogger(),
        relayBatchPreflight: ((IngestBatch) throws -> Void)? = nil,
        sampleStartDate: Date? = nil,
        maxRelayPagesPerType: Int = 1
    ) {
        self.healthStore = healthStore
        self.outboxStore = outboxStore
        self.stateStore = stateStore
        self.groups = groups
        timestampFormatter = RFC3339TimestampFormatter(timeZone: timeZone)
        self.batchIDGenerator = batchIDGenerator
        self.warningReporter = warningReporter
        self.relayBatchPreflight = relayBatchPreflight
        self.sampleStartDate = sampleStartDate
        self.maxRelayPagesPerType = max(1, maxRelayPagesPerType)
    }

    @discardableResult
    func collectIncremental(deviceID: String, now: Date = Date()) async throws -> HealthCollectionResult {
        try await collectRelayIncremental(deviceID: deviceID, now: now).result
    }

    func collectRelayIncremental(deviceID: String, now: Date = Date(),
                                 onProgress: (@Sendable (RelayCollectionProgress) -> Void)? = nil,
                                 shouldContinue: @Sendable () -> Bool = { true }) async throws -> RelayCollectionOutcome {
        guard !isCollecting else {
            return RelayCollectionOutcome(result: .noQuery, hasMorePages: false)
        }
        isCollecting = true
        defer { isCollecting = false }
        try Task.checkCancellation()
        guard shouldContinue() else { throw CancellationError() }
        if try await recoverExistingCheckpoints() {
            try Task.checkCancellation()
            return RelayCollectionOutcome(result: .recoveredCheckpoints, hasMorePages: false)
        }

        let coreTypes = Set(groups.intersection(HealthDataGroup.coreGroups).flatMap(HealthDataCatalog.readTypes(for:)))
            .sorted { $0.identifier < $1.identifier }
        let enhancedTypes = groups.contains(.optionalEnhanced)
            ? HealthDataCatalog.optionalEnhancedReadTypes.sorted { $0.identifier < $1.identifier } : []
        guard !coreTypes.isEmpty || !enhancedTypes.isEmpty else {
            return RelayCollectionOutcome(result: .noQuery, hasMorePages: false)
        }

        if let preflight = relayBatchPreflight {
            return try await collectRelayPages(
                types: coreTypes + enhancedTypes, deviceID: deviceID, now: now, preflight: preflight,
                onProgress: onProgress, shouldContinue: shouldContinue
            )
        }

        // Keep batches for the frozen ingest contract independent from enhanced batches.
        let hasCoreData = try await collectBatch(types: coreTypes, deviceID: deviceID, now: now)
        let hasEnhancedData = try await collectBatch(types: enhancedTypes, deviceID: deviceID, now: now)
        return RelayCollectionOutcome(result: .queriedSelectedTypes(hasNewData: hasCoreData || hasEnhancedData), hasMorePages: false)
    }

    private func collectBatch(types: [HKSampleType], deviceID: String, now: Date) async throws -> Bool {
        guard !types.isEmpty else { return false }
        var samples: [HealthSamplePayload] = []
        var workouts: [WorkoutPayload] = []
        var sleepSegments: [SleepSegmentPayload] = []
        var pendingChanges: [HealthStateChange] = []

        for type in types {
            try Task.checkCancellation()
            let typeIdentifier = type.identifier
            let oldAnchor = try await stateStore.anchor(for: typeIdentifier)
            let changes = try await queryChanges(for: type) {
                try await healthStore.anchoredChanges(for: type, anchor: oldAnchor)
            }
            try Task.checkCancellation()
            guard let changes else { continue }
            let hasVisibleChanges = !changes.records.isEmpty || !changes.deletedUUIDs.isEmpty
            var newSnapshots: [HealthObjectSnapshot] = []
            var removedUUIDs: Set<UUID> = []

            for record in changes.records {
                guard let payload = try map(record) else { continue }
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

                let tombstone = try Self.tombstone(from: snapshot.payload)
                append(tombstone, samples: &samples, workouts: &workouts, sleepSegments: &sleepSegments)
                removedUUIDs.insert(uuid)
            }

            pendingChanges.append(
                HealthStateChange(
                    typeIdentifier: typeIdentifier,
                    anchor: hasVisibleChanges ? changes.pageAnchor : oldAnchor,
                    snapshots: newSnapshots,
                    removedUUIDs: removedUUIDs
                )
            )
        }

        try Task.checkCancellation()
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
            let checkpoint = try HealthStateCheckpoint(changes: pendingChanges)
            let itemID = try await outboxStore.enqueue(
                batch: batch,
                checkpoint: checkpoint,
                now: now
            )
            try await stateStore.commit(checkpoint: checkpoint)
            try await outboxStore.markCheckpointCommitted(itemID)
            return true
        }

        try Task.checkCancellation()
        try await stateStore.commit(changes: pendingChanges)
        return false
    }

    // Each relay page owns its checkpoint. A failed page never advances that type's anchor.
    // Requery from the old anchor with a smaller limit; never truncate a page and keep its anchor.
    private func collectRelayPages(types: [HKSampleType], deviceID: String, now: Date,
                                   preflight: (IngestBatch) throws -> Void,
                                   onProgress: (@Sendable (RelayCollectionProgress) -> Void)? = nil,
                                   shouldContinue: @Sendable () -> Bool = { true }) async throws -> RelayCollectionOutcome {
        guard let paged = healthStore as? any HealthStorePageReading else { throw CancellationError() }
        var firstFailure: (typeIdentifier: String, error: Error)?
        var hasNewData = false
        var hasMorePages = false
        var progress = RelayCollectionProgress(completedTypes: 0, totalTypes: types.count,
                                               currentTypeIdentifier: nil, enqueuedBatches: 0)
        for type in types {
            try Task.checkCancellation()
            guard shouldContinue() else { throw CancellationError() }
            progress.currentTypeIdentifier = type.identifier
            onProgress?(progress)
            do {
                var oldAnchor = try await stateStore.anchor(for: type.identifier)
                var limit = HealthStoreAdapter.pageLimit
                var committedPages = 0
                while committedPages < maxRelayPagesPerType {
                    try Task.checkCancellation()
                    guard shouldContinue() else { throw CancellationError() }
                    let changes = try await queryChanges(for: type) {
                        try await paged.anchoredChanges(for: type, anchor: oldAnchor, limit: limit,
                                                        sampleStartDate: sampleStartDate)
                    }
                    try Task.checkCancellation()
                    guard shouldContinue() else { throw CancellationError() }
                    guard let changes else { break }
                    var samples: [HealthSamplePayload] = []
                    var workouts: [WorkoutPayload] = []
                    var sleep: [SleepSegmentPayload] = []
                    var snapshots: [HealthObjectSnapshot] = []
                    var removed: Set<UUID> = []
                    for record in changes.records {
                        // HealthKit objects are immutable. Keep the first durable payload's date semantics.
                        if let existing = try await stateStore.snapshot(for: record.uuid),
                           existing.typeIdentifier == type.identifier { continue }
                        guard let payload = try map(record) else { continue }
                        append(payload, samples: &samples, workouts: &workouts, sleepSegments: &sleep)
                        snapshots.append(HealthObjectSnapshot(uuid: record.uuid, typeIdentifier: type.identifier, payload: payload))
                    }
                    for uuid in changes.deletedUUIDs {
                        let snapshot = try await stateStore.snapshot(for: uuid)
                        try Task.checkCancellation()
                        guard let snapshot, snapshot.typeIdentifier == type.identifier else {
                            await warningReporter.recordPartialSync(typeIdentifier: type.identifier)
                            continue
                        }
                        append(try Self.tombstone(from: snapshot.payload), samples: &samples, workouts: &workouts, sleepSegments: &sleep)
                        removed.insert(uuid)
                    }
                    let visible = !changes.records.isEmpty || !changes.deletedUUIDs.isEmpty
                    let checkpoint = try HealthStateCheckpoint(changes: [HealthStateChange(
                        typeIdentifier: type.identifier, anchor: visible ? changes.pageAnchor : oldAnchor,
                        snapshots: snapshots, removedUUIDs: removed)])
                    if samples.isEmpty && workouts.isEmpty && sleep.isEmpty {
                        try Task.checkCancellation()
                        try await stateStore.commit(checkpoint: checkpoint)
                    } else {
                        let batch = IngestBatch(deviceID: deviceID, batchID: batchIDGenerator().uuidString.lowercased(),
                        sentAt: try timestampFormatter.timestamp(for: now), source: .healthkit,
                        samples: samples, workouts: workouts, sleepSegments: sleep)
                        do { try preflight(batch) }
                        catch {
                            guard error as? PhoneOutboxError == .batchTooLarge, limit > 1 else { throw error }
                            limit = max(1, limit / 2)
                            continue
                        }
                        try Task.checkCancellation()
                        guard shouldContinue() else { throw CancellationError() }
                        let id = try await outboxStore.enqueue(batch: batch, checkpoint: checkpoint, now: now)
                        progress.enqueuedBatches += 1
                        progress.enqueuedBatchIDs.insert(batch.batchID)
                        onProgress?(progress)
                        try await stateStore.commit(checkpoint: checkpoint)
                        try await outboxStore.markCheckpointCommitted(id)
                        hasNewData = true
                    }
                    committedPages += 1
                    guard changes.records.count == limit || !changes.deletedUUIDs.isEmpty else { break }
                    if committedPages == maxRelayPagesPerType { hasMorePages = true }
                    oldAnchor = visible ? changes.pageAnchor : oldAnchor
                    limit = HealthStoreAdapter.pageLimit
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                if firstFailure == nil { firstFailure = (type.identifier, error) }
            }
            progress.completedTypes += 1
            progress.currentTypeIdentifier = nil
            onProgress?(progress)
        }
        if let firstFailure {
            throw RelayTypeCollectionFailure(typeIdentifier: firstFailure.typeIdentifier,
                underlying: firstFailure.error, hasMorePages: hasMorePages)
        }
        try Task.checkCancellation()
        return RelayCollectionOutcome(result: .queriedSelectedTypes(hasNewData: hasNewData), hasMorePages: hasMorePages)
    }

    private func queryChanges(
        for type: HKSampleType, run: () async throws -> AnchoredChanges
    ) async throws -> AnchoredChanges? {
        do {
            return try await run()
        } catch let error as HKError where error.code == .errorDatabaseInaccessible {
            throw CancellationError()
        } catch let error as HKError where HealthDataCatalog.optionalEnhancedReadTypes.contains(type) {
            switch error.code {
            case .errorAuthorizationDenied, .errorAuthorizationNotDetermined, .errorNoData:
                return nil
            default:
                throw error
            }
        }
    }

    private func recoverExistingCheckpoints() async throws -> Bool {
        let itemIDs = try await outboxStore.checkpointedItemIDs()
        guard !itemIDs.isEmpty else {
            return false
        }

        for itemID in itemIDs {
            guard let checkpoint = try await outboxStore.checkpoint(for: itemID) else {
                continue
            }
            try await stateStore.commit(checkpoint: checkpoint)
            try await outboxStore.markCheckpointCommitted(itemID)
        }
        return true
    }

    private func map(_ record: HealthStoreRecord) throws -> HealthObjectPayload? {
        switch record {
        case let .quantity(quantity): try mapper.mapQuantity(quantity).map(HealthObjectPayload.sample)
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

    private static func tombstone(from payload: HealthObjectPayload) throws -> HealthObjectPayload {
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
                    startTime: try sample.startTime.normalizedStrict(),
                    endTime: try sample.endTime.normalizedStrict(),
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
                    startTime: try workout.startTime.normalizedStrict(),
                    endTime: try workout.endTime.normalizedStrict(),
                    durationSec: nil,
                    totalEnergyKcal: nil,
                    distanceM: nil,
                    averageHeartRate: nil,
                    maxHeartRate: nil,
                    sourceName: workout.sourceName,
                    sourceDevice: workout.sourceDevice,
                    sourceBundleID: workout.sourceBundleID
                )
            )
        case let .sleepSegment(sleep):
            .sleepSegment(
                SleepSegmentPayload(
                    externalUUID: sleep.externalUUID,
                    stage: sleep.stage,
                    operation: .delete,
                    startTime: try sleep.startTime.normalizedStrict(),
                    endTime: try sleep.endTime.normalizedStrict(),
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
