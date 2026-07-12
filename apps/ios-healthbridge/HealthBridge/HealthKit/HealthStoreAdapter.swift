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
    let newAnchor: HKQueryAnchor?
}

enum HealthStoreAdapterError: Error, Equatable {
    case unsupportedSampleType(String)
}

protocol HealthStoreReading {
    var isHealthDataAvailable: Bool { get }

    func requestAuthorization(
        toShare shareTypes: Set<HKSampleType>,
        read readTypes: Set<HKObjectType>
    ) async throws

    func anchoredChanges(
        for type: HKSampleType,
        anchor: HKQueryAnchor?
    ) async throws -> AnchoredChanges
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

final class HealthStoreAdapter: HealthStoreReading, @unchecked Sendable {
    private let healthStore: HKHealthStore
    private let timestampFormatter: RFC3339TimestampFormatter

    var isHealthDataAvailable: Bool {
        HKHealthStore.isHealthDataAvailable()
    }

    init(
        healthStore: HKHealthStore = HKHealthStore(),
        timeZone: TimeZone = .current
    ) {
        self.healthStore = healthStore
        timestampFormatter = RFC3339TimestampFormatter(timeZone: timeZone)
    }

    func requestAuthorization(
        toShare shareTypes: Set<HKSampleType>,
        read readTypes: Set<HKObjectType>
    ) async throws {
        try await healthStore.requestAuthorization(toShare: shareTypes, read: readTypes)
    }

    func anchoredChanges(
        for type: HKSampleType,
        anchor: HKQueryAnchor?
    ) async throws -> AnchoredChanges {
        try await withCheckedThrowingContinuation { continuation in
            let query = HKAnchoredObjectQuery(
                type: type,
                predicate: nil,
                anchor: anchor,
                limit: HKObjectQueryNoLimit
            ) { [weak self] _, samples, deletedObjects, newAnchor, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let self else {
                    continuation.resume(throwing: CancellationError())
                    return
                }

                do {
                    let records = try (samples ?? []).map(self.record(for:))
                    continuation.resume(
                        returning: AnchoredChanges(
                            records: records,
                            deletedUUIDs: (deletedObjects ?? []).map(\.uuid),
                            newAnchor: newAnchor
                        )
                    )
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            healthStore.execute(query)
        }
    }

    func record(for sample: HKSample) throws -> HealthStoreRecord {
        if let quantitySample = sample as? HKQuantitySample {
            let identifier = HKQuantityTypeIdentifier(rawValue: quantitySample.quantityType.identifier)
            guard let definition = HealthDataCatalog.quantityMetrics[identifier] else {
                throw HealthStoreAdapterError.unsupportedSampleType(sample.sampleType.identifier)
            }
            return .quantity(
                QuantityRecord(
                    uuid: sample.uuid,
                    originalType: quantitySample.quantityType.identifier,
                    value: quantitySample.quantity.doubleValue(for: definition.healthKitUnit),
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
                    maxHeartRate: heartRateStatistics?.maximumQuantity()?.doubleValue(for: heartRateUnit)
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
