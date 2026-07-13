import HealthKit

enum HealthDataGroup: String, CaseIterable, Sendable {
    case activity
    case heart
    case body
    case sleep
}

struct MetricDefinition {
    let metricType: String
    let healthKitUnit: HKUnit
    let serverUnit: String
    let healthKitToServerMultiplier: Double

    init(
        metricType: String,
        healthKitUnit: HKUnit,
        serverUnit: String,
        healthKitToServerMultiplier: Double = 1
    ) {
        self.metricType = metricType
        self.healthKitUnit = healthKitUnit
        self.serverUnit = serverUnit
        self.healthKitToServerMultiplier = healthKitToServerMultiplier
    }
}

enum HealthDataCatalog {
    static let quantityMetrics: [HKQuantityTypeIdentifier: MetricDefinition] = [
        .stepCount: .init(metricType: "steps", healthKitUnit: .count(), serverUnit: "count"),
        .distanceWalkingRunning: .init(metricType: "walking_running_distance_m", healthKitUnit: .meter(), serverUnit: "m"),
        .activeEnergyBurned: .init(metricType: "active_energy_kcal", healthKitUnit: .kilocalorie(), serverUnit: "kcal"),
        .appleExerciseTime: .init(metricType: "exercise_minutes", healthKitUnit: .minute(), serverUnit: "min"),
        .appleStandTime: .init(metricType: "stand_hours", healthKitUnit: .minute(), serverUnit: "min"),
        .heartRate: .init(metricType: "heart_rate_bpm", healthKitUnit: HKUnit.count().unitDivided(by: .minute()), serverUnit: "count/min"),
        .restingHeartRate: .init(metricType: "resting_heart_rate_bpm", healthKitUnit: HKUnit.count().unitDivided(by: .minute()), serverUnit: "count/min"),
        .heartRateVariabilitySDNN: .init(metricType: "hrv_ms", healthKitUnit: .secondUnit(with: .milli), serverUnit: "ms"),
        .vo2Max: .init(metricType: "vo2_max_ml_kg_min", healthKitUnit: HKUnit(from: "ml/kg*min"), serverUnit: "ml/kg/min"),
        .walkingHeartRateAverage: .init(metricType: "walking_heart_rate_avg_bpm", healthKitUnit: HKUnit.count().unitDivided(by: .minute()), serverUnit: "count/min"),
        .bodyMass: .init(metricType: "body_mass_kg", healthKitUnit: .gramUnit(with: .kilo), serverUnit: "kg"),
        .bodyMassIndex: .init(metricType: "bmi", healthKitUnit: .count(), serverUnit: "count"),
        .bodyFatPercentage: .init(
            metricType: "body_fat_percentage",
            healthKitUnit: .percent(),
            serverUnit: "%",
            healthKitToServerMultiplier: 100
        ),
    ]

    static func readTypes(for group: HealthDataGroup) -> Set<HKSampleType> {
        switch group {
        case .activity:
            return quantityTypes(for: [
                .stepCount,
                .distanceWalkingRunning,
                .activeEnergyBurned,
                .appleExerciseTime,
                .appleStandTime,
            ]).union([HKObjectType.workoutType()])
        case .heart:
            return quantityTypes(for: [
                .heartRate,
                .restingHeartRate,
                .heartRateVariabilitySDNN,
                .vo2Max,
                .walkingHeartRateAverage,
            ])
        case .body:
            return quantityTypes(for: [
                .bodyMass,
                .bodyMassIndex,
                .bodyFatPercentage,
            ])
        case .sleep:
            return [HKObjectType.categoryType(forIdentifier: .sleepAnalysis)!]
        }
    }

    static func quantityMetric(forRawIdentifier identifier: String) -> MetricDefinition? {
        quantityMetrics.first { $0.key.rawValue == identifier }?.value
    }

    private static func quantityTypes(
        for identifiers: [HKQuantityTypeIdentifier]
    ) -> Set<HKSampleType> {
        Set(identifiers.compactMap(HKObjectType.quantityType(forIdentifier:)))
    }
}
