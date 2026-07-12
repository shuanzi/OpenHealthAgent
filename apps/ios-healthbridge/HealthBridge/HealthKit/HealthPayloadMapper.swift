import HealthKit

enum HealthPayloadMappingError: Error, Equatable {
    case unsupportedQuantityType(String)
}

struct HealthPayloadMapper {
    func mapQuantity(_ record: QuantityRecord) throws -> HealthSamplePayload {
        let identifier = HKQuantityTypeIdentifier(rawValue: record.originalType)
        guard let definition = HealthDataCatalog.quantityMetrics[identifier] else {
            throw HealthPayloadMappingError.unsupportedQuantityType(record.originalType)
        }

        return HealthSamplePayload(
            externalUUID: record.uuid.uuidString,
            metricType: definition.metricType,
            originalType: record.originalType,
            operation: record.operation,
            value: record.value,
            unit: definition.serverUnit,
            startTime: record.start,
            endTime: record.end,
            sourceName: record.sourceName,
            sourceDevice: record.sourceDevice,
            metadata: nil
        )
    }

    func mapWorkout(_ record: WorkoutRecord) -> WorkoutPayload {
        WorkoutPayload(
            externalUUID: record.uuid.uuidString,
            workoutType: record.workoutType,
            operation: record.operation,
            startTime: record.start,
            endTime: record.end,
            durationSec: record.durationSec,
            totalEnergyKcal: record.totalEnergyKcal,
            distanceM: record.distanceM,
            averageHeartRate: record.averageHeartRate,
            maxHeartRate: record.maxHeartRate
        )
    }

    func mapSleep(_ record: SleepRecord) -> SleepSegmentPayload {
        SleepSegmentPayload(
            externalUUID: record.uuid.uuidString,
            stage: Self.sleepStage(for: record.value),
            operation: record.operation,
            startTime: record.start,
            endTime: record.end,
            sourceName: record.sourceName
        )
    }

    static func sleepStage(for value: Int) -> SleepStage {
        switch value {
        case HKCategoryValueSleepAnalysis.inBed.rawValue: .inBed
        case HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue: .asleep
        case HKCategoryValueSleepAnalysis.awake.rawValue: .awake
        case HKCategoryValueSleepAnalysis.asleepREM.rawValue: .rem
        case HKCategoryValueSleepAnalysis.asleepCore.rawValue: .core
        case HKCategoryValueSleepAnalysis.asleepDeep.rawValue: .deep
        default: .unknown
        }
    }
}
