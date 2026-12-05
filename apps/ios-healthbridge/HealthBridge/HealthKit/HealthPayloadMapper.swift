import HealthKit

enum HealthPayloadMappingError: Error, Equatable, LocalizedError {
    case unsupportedQuantityType(String)
    case unitMismatch(metricType: String, expected: String, actual: String?)

    var errorDescription: String? {
        switch self {
        case let .unsupportedQuantityType(identifier):
            "Unsupported HealthKit quantity type: \(identifier)"
        case let .unitMismatch(metricType, expected, actual):
            "Quantity \(metricType) requires canonical unit \(expected), got \(actual ?? "nil")"
        }
    }
}

struct HealthPayloadMapper {
    func mapQuantity(_ record: QuantityRecord) throws -> HealthSamplePayload? {
        guard let definition = HealthDataCatalog.metric(
            forRawIdentifier: record.originalType
        ) else {
            throw HealthPayloadMappingError.unsupportedQuantityType(record.originalType)
        }
        guard record.unit == definition.serverUnit else {
            throw HealthPayloadMappingError.unitMismatch(
                metricType: definition.metricType,
                expected: definition.serverUnit,
                actual: record.unit
            )
        }
        if record.operation == .upsert, definition.metricType == "wrist_temperature_delta_c" {
            guard let value = record.value, value.isFinite, value >= 25.0, value <= 45.0 else {
                return nil
            }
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
            maxHeartRate: record.maxHeartRate,
            sourceName: record.sourceName,
            sourceDevice: record.sourceDevice,
            sourceBundleID: record.sourceBundleID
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
