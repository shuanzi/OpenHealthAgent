import Foundation
import HealthKit

enum HealthStoreRecord: Equatable {
    case quantity(QuantityRecord)
    case workout(WorkoutRecord)
    case sleep(SleepRecord)
}

struct AnchoredChanges {
    let records: [HealthStoreRecord]
    let deletedUUIDs: [UUID]
    let pageAnchor: HKQueryAnchor?

    init(
        records: [HealthStoreRecord],
        deletedUUIDs: [UUID],
        newAnchor: HKQueryAnchor?
    ) {
        self.records = records
        self.deletedUUIDs = deletedUUIDs
        pageAnchor = newAnchor
    }

    var newAnchor: HKQueryAnchor? {
        pageAnchor
    }
}

enum HealthStoreAdapterError: Error, Equatable {
    case unsupportedSampleType(String)
}

protocol HealthStoreReading {
    var isHealthDataAvailable: Bool { get }

    func earliestAuthorizedSampleDates(for types: Set<HKObjectType>) async -> [HKObjectType: Date]

    func requestReadAuthorization(
        readTypes: Set<HKObjectType>
    ) async throws

    func anchoredChanges(
        for type: HKSampleType,
        anchor: HKQueryAnchor?
    ) async throws -> AnchoredChanges
}

extension HealthStoreReading {
    func earliestAuthorizedSampleDates(for types: Set<HKObjectType>) async -> [HKObjectType: Date] { [:] }
}

protocol HealthStorePageReading: HealthStoreReading {
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?, limit: Int) async throws -> AnchoredChanges
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?, limit: Int,
                         sampleStartDate: Date?) async throws -> AnchoredChanges
}

extension HealthStorePageReading {
    // Existing synthetic readers and mocks retain their original paging implementation.
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?, limit: Int,
                         sampleStartDate: Date? = nil) async throws -> AnchoredChanges {
        try await anchoredChanges(for: type, anchor: anchor, limit: limit)
    }
}

typealias HealthAnchoredQueryCompletion = @Sendable (
    [HKSample]?,
    [HKDeletedObject]?,
    HKQueryAnchor?,
    (any Error)?
) -> Void

protocol HealthAnchoredQueryCancelling: Sendable {
    func cancel()
}

protocol HealthObserverQueryCancelling: Sendable {
    func cancel()
}

protocol HealthBackgroundDelivering: Sendable {
    func executeObserver(
        for sampleType: HKSampleType,
        updateHandler: @escaping @Sendable (@escaping @Sendable () -> Void, (any Error)?) -> Void
    ) -> any HealthObserverQueryCancelling
    func enableBackgroundDelivery(for sampleType: HKSampleType, frequency: HKUpdateFrequency) async throws
    func disableBackgroundDelivery(for sampleType: HKSampleType) async throws
    func disableAllBackgroundDelivery() async throws
}

protocol HealthAnchoredQueryExecuting: Sendable {
    func execute(
        type: HKSampleType,
        anchor: HKQueryAnchor?,
        limit: Int,
        completion: @escaping HealthAnchoredQueryCompletion
    ) -> any HealthAnchoredQueryCancelling
    func execute(type: HKSampleType, anchor: HKQueryAnchor?, limit: Int, sampleStartDate: Date?,
                 completion: @escaping HealthAnchoredQueryCompletion) -> any HealthAnchoredQueryCancelling
}

extension HealthAnchoredQueryExecuting {
    func execute(type: HKSampleType, anchor: HKQueryAnchor?, limit: Int, sampleStartDate: Date? = nil,
                 completion: @escaping HealthAnchoredQueryCompletion) -> any HealthAnchoredQueryCancelling {
        execute(type: type, anchor: anchor, limit: limit, completion: completion)
    }
}

struct RFC3339TimestampFormatter {
    private let formatter: DateFormatter

    init(timeZone: TimeZone) {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssXXX"
        self.formatter = formatter
    }

    func timestamp(for date: Date) throws -> RFC3339Timestamp {
        try RFC3339Timestamp(formatter.string(from: date))
    }
}

final class HealthStoreAdapter: HealthStorePageReading, HealthBackgroundDelivering, @unchecked Sendable {
    static let pageLimit = 100

    private let healthStore: HKHealthStore
    private let anchoredQueryExecutor: any HealthAnchoredQueryExecuting
    private let timestampFormatter: RFC3339TimestampFormatter
    private let healthDataAvailability: @Sendable () -> Bool
    private let earliestAuthorizedSampleDatesProvider: (@Sendable (Set<HKObjectType>) async throws -> [HKObjectType: Date])?

    var isHealthDataAvailable: Bool {
        healthDataAvailability()
    }

    init(
        healthStore: HKHealthStore = HKHealthStore(),
        timeZone: TimeZone = .current,
        anchoredQueryExecutor: (any HealthAnchoredQueryExecuting)? = nil,
        healthDataAvailability: @escaping @Sendable () -> Bool = { HKHealthStore.isHealthDataAvailable() },
        earliestAuthorizedSampleDatesProvider: (@Sendable (Set<HKObjectType>) async throws -> [HKObjectType: Date])? = nil
    ) {
        self.healthStore = healthStore
        self.anchoredQueryExecutor = anchoredQueryExecutor
            ?? HealthKitAnchoredQueryExecutor(healthStore: healthStore)
        timestampFormatter = RFC3339TimestampFormatter(timeZone: timeZone)
        self.healthDataAvailability = healthDataAvailability
        self.earliestAuthorizedSampleDatesProvider = earliestAuthorizedSampleDatesProvider
    }

    func earliestAuthorizedSampleDates(for types: Set<HKObjectType>) async -> [HKObjectType: Date] {
        guard !Task.isCancelled, isHealthDataAvailable, !types.isEmpty else { return [:] }
        do {
            if let earliestAuthorizedSampleDatesProvider {
                let dates = try await earliestAuthorizedSampleDatesProvider(types)
                return Task.isCancelled ? [:] : dates
            }
            // Xcode 27's SDK ships with Swift 6.4; older SDK builds keep the no-op path.
            #if compiler(>=6.4)
            if #available(iOS 27.0, *) {
                let dates = try await healthStore.earliestAuthorizedSampleDate(for: types)
                return Task.isCancelled ? [:] : dates
            }
            #endif
        } catch {
            // Permission metadata is advisory and must never turn a sync into a failure.
        }
        return [:]
    }

    func requestReadAuthorization(
        readTypes: Set<HKObjectType>
    ) async throws {
        try await healthStore.requestAuthorization(toShare: [], read: readTypes)
    }

    func executeObserver(
        for sampleType: HKSampleType,
        updateHandler: @escaping @Sendable (@escaping @Sendable () -> Void, (any Error)?) -> Void
    ) -> any HealthObserverQueryCancelling {
        let query = HKObserverQuery(sampleType: sampleType, predicate: nil) { _, completion, error in
            // HealthKit's completion is intended to be called after asynchronous processing.
            nonisolated(unsafe) let completion = completion
            updateHandler({ completion() }, error)
        }
        healthStore.execute(query)
        return HealthKitQueryCancellation(healthStore: healthStore, query: query)
    }

    func enableBackgroundDelivery(for sampleType: HKSampleType, frequency: HKUpdateFrequency) async throws {
        try await healthStore.enableBackgroundDelivery(for: sampleType, frequency: frequency)
    }

    func disableBackgroundDelivery(for sampleType: HKSampleType) async throws {
        try await healthStore.disableBackgroundDelivery(for: sampleType)
    }

    func disableAllBackgroundDelivery() async throws {
        try await healthStore.disableAllBackgroundDelivery()
    }

    func anchoredChanges(
        for type: HKSampleType,
        anchor: HKQueryAnchor?
    ) async throws -> AnchoredChanges {
        try await anchoredChanges(for: type, anchor: anchor, limit: Self.pageLimit)
    }

    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?, limit: Int) async throws -> AnchoredChanges {
        try await anchoredChanges(for: type, anchor: anchor, limit: limit, sampleStartDate: nil)
    }

    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?, limit: Int,
                         sampleStartDate: Date?) async throws -> AnchoredChanges {
        guard (1...Self.pageLimit).contains(limit) else { throw CancellationError() }
        let operation = HealthAnchoredQueryOperation()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                guard operation.prepare(continuation) else {
                    return
                }

                let cancellation = anchoredQueryExecutor.execute(
                    type: type,
                    anchor: anchor,
                    limit: limit,
                    sampleStartDate: sampleStartDate
                ) { [weak self] samples, deletedObjects, pageAnchor, error in
                    guard let self else {
                        operation.finish(.failure(CancellationError()))
                        return
                    }
                    if let error {
                        operation.finish(.failure(error))
                        return
                    }

                    do {
                        operation.finish(
                            .success(
                                AnchoredChanges(
                                    records: try (samples ?? []).map(self.record(for:)),
                                    deletedUUIDs: (deletedObjects ?? []).map(\.uuid),
                                    newAnchor: pageAnchor
                                )
                            )
                        )
                    } catch {
                        operation.finish(.failure(error))
                    }
                }
                operation.install(cancellation)
            }
        } onCancel: {
            operation.cancel()
        }
    }

    func record(for sample: HKSample) throws -> HealthStoreRecord {
        if let quantitySample = sample as? HKQuantitySample {
            guard let definition = HealthDataCatalog.quantityMetric(
                forRawIdentifier: quantitySample.quantityType.identifier
            ) else {
                throw HealthStoreAdapterError.unsupportedSampleType(sample.sampleType.identifier)
            }
            return .quantity(
                QuantityRecord(
                    uuid: sample.uuid,
                    originalType: quantitySample.quantityType.identifier,
                    value: quantitySample.quantity.doubleValue(for: definition.healthKitUnit)
                        * definition.healthKitToServerMultiplier,
                    unit: definition.serverUnit,
                    start: try timestampFormatter.timestamp(for: sample.startDate),
                    end: try timestampFormatter.timestamp(for: sample.endDate),
                    sourceName: sample.sourceRevision.source.name,
                    sourceDevice: sample.device?.name
                )
            )
        }

        if let workout = sample as? HKWorkout {
            let heartRateType = HKObjectType.quantityType(forIdentifier: .heartRate)
            let heartRateUnit = HKUnit.count().unitDivided(by: .minute())
            let heartRateStatistics = heartRateType.flatMap(workout.statistics(for:))
            return .workout(
                WorkoutRecord(
                    uuid: workout.uuid,
                    workoutType: Self.workoutType(for: workout.workoutActivityType),
                    start: try timestampFormatter.timestamp(for: workout.startDate),
                    end: try timestampFormatter.timestamp(for: workout.endDate),
                    durationSec: Int(workout.duration.rounded()),
                    totalEnergyKcal: workout.totalEnergyBurned?.doubleValue(for: .kilocalorie()),
                    distanceM: workout.totalDistance?.doubleValue(for: .meter()),
                    averageHeartRate: heartRateStatistics?.averageQuantity()?.doubleValue(for: heartRateUnit),
                    maxHeartRate: heartRateStatistics?.maximumQuantity()?.doubleValue(for: heartRateUnit),
                    sourceName: workout.sourceRevision.source.name,
                    sourceDevice: workout.device?.name,
                    sourceBundleID: workout.sourceRevision.source.bundleIdentifier
                )
            )
        }

        if let categorySample = sample as? HKCategorySample,
           categorySample.categoryType.identifier == HKCategoryTypeIdentifier.sleepAnalysis.rawValue {
            return .sleep(
                SleepRecord(
                    uuid: categorySample.uuid,
                    value: categorySample.value,
                    start: try timestampFormatter.timestamp(for: categorySample.startDate),
                    end: try timestampFormatter.timestamp(for: categorySample.endDate),
                    sourceName: categorySample.sourceRevision.source.name
                )
            )
        }

        if let categorySample = sample as? HKCategorySample,
           categorySample.categoryType.identifier == HKCategoryTypeIdentifier.mindfulSession.rawValue {
            let duration = HKQuantity(unit: .second(), doubleValue: sample.endDate.timeIntervalSince(sample.startDate))
            let metric = HealthDataCatalog.mindfulSessionMetric
            return .quantity(
                QuantityRecord(
                    uuid: sample.uuid,
                    originalType: categorySample.categoryType.identifier,
                    value: duration.doubleValue(for: metric.healthKitUnit),
                    unit: metric.serverUnit,
                    start: try timestampFormatter.timestamp(for: sample.startDate),
                    end: try timestampFormatter.timestamp(for: sample.endDate),
                    sourceName: sample.sourceRevision.source.name,
                    sourceDevice: sample.device?.name
                )
            )
        }

        throw HealthStoreAdapterError.unsupportedSampleType(sample.sampleType.identifier)
    }

    private static func workoutType(for type: HKWorkoutActivityType) -> String {
        switch type {
        case .running: "running"
        case .walking: "walking"
        case .cycling: "cycling"
        case .swimming: "swimming"
        case .hiking: "hiking"
        case .yoga: "yoga"
        case .traditionalStrengthTraining: "traditional_strength_training"
        case .functionalStrengthTraining: "functional_strength_training"
        case .highIntensityIntervalTraining: "high_intensity_interval_training"
        case .elliptical: "elliptical"
        case .rowing: "rowing"
        case .stairClimbing: "stair_climbing"
        default: "healthkit_activity_\(type.rawValue)"
        }
    }
}

private final class HealthKitAnchoredQueryExecutor: HealthAnchoredQueryExecuting, @unchecked Sendable {
    private let healthStore: HKHealthStore

    init(healthStore: HKHealthStore) {
        self.healthStore = healthStore
    }

    func execute(
        type: HKSampleType,
        anchor: HKQueryAnchor?,
        limit: Int,
        completion: @escaping HealthAnchoredQueryCompletion
    ) -> any HealthAnchoredQueryCancelling {
        execute(type: type, anchor: anchor, limit: limit, sampleStartDate: nil, completion: completion)
    }

    func execute(type: HKSampleType, anchor: HKQueryAnchor?, limit: Int, sampleStartDate: Date?,
                 completion: @escaping HealthAnchoredQueryCompletion) -> any HealthAnchoredQueryCancelling {
        let query = HKAnchoredObjectQuery(
            type: type,
            predicate: sampleStartDate.map { HKQuery.predicateForSamples(withStart: $0, end: nil, options: []) },
            anchor: anchor,
            limit: limit
        ) { _, samples, deletedObjects, pageAnchor, error in
            completion(samples, deletedObjects, pageAnchor, error)
        }
        healthStore.execute(query)
        return HealthKitQueryCancellation(
            healthStore: healthStore,
            query: query
        )
    }
}

private final class HealthKitQueryCancellation: HealthAnchoredQueryCancelling, HealthObserverQueryCancelling, @unchecked Sendable {
    private let healthStore: HKHealthStore
    private let query: HKQuery
    private let lock = NSLock()
    private var didCancel = false

    init(healthStore: HKHealthStore, query: HKQuery) {
        self.healthStore = healthStore
        self.query = query
    }

    func cancel() {
        let shouldStop = lock.withLock {
            guard !didCancel else {
                return false
            }
            didCancel = true
            return true
        }
        if shouldStop {
            healthStore.stop(query)
        }
    }
}

private final class HealthAnchoredQueryOperation: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<AnchoredChanges, any Error>?
    private var cancellation: (any HealthAnchoredQueryCancelling)?
    private var cancellationRequested = false
    private var completed = false

    func prepare(
        _ continuation: CheckedContinuation<AnchoredChanges, any Error>
    ) -> Bool {
        let shouldStart = lock.withLock {
            guard !cancellationRequested, !completed else {
                completed = true
                return false
            }
            self.continuation = continuation
            return true
        }
        if !shouldStart {
            continuation.resume(throwing: CancellationError())
        }
        return shouldStart
    }

    func install(_ cancellation: any HealthAnchoredQueryCancelling) {
        let shouldCancel = lock.withLock {
            if cancellationRequested {
                return true
            }
            if !completed {
                self.cancellation = cancellation
            }
            return false
        }
        if shouldCancel {
            cancellation.cancel()
        }
    }

    func finish(_ result: Result<AnchoredChanges, any Error>) {
        let continuation = lock.withLock {
            guard !completed, !cancellationRequested else {
                return nil as CheckedContinuation<AnchoredChanges, any Error>?
            }
            completed = true
            let continuation = self.continuation
            self.continuation = nil
            cancellation = nil
            return continuation
        }
        continuation?.resume(with: result)
    }

    func cancel() {
        let pending = lock.withLock { () -> (
            CheckedContinuation<AnchoredChanges, any Error>?,
            (any HealthAnchoredQueryCancelling)?
        ) in
            guard !completed else {
                return (nil, nil)
            }
            cancellationRequested = true
            guard let continuation else {
                return (nil, nil)
            }
            completed = true
            self.continuation = nil
            let cancellation = self.cancellation
            self.cancellation = nil
            return (continuation, cancellation)
        }
        pending.1?.cancel()
        pending.0?.resume(throwing: CancellationError())
    }
}
