import HealthKit

enum HealthDataGroup: String, CaseIterable, Sendable {
    case activity
    case heart
    case body
    case sleep
    case optionalEnhanced

    static let coreGroups: Set<Self> = [.activity, .heart, .body, .sleep]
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

    static let optionalEnhancedQuantityMetrics: [HKQuantityTypeIdentifier: MetricDefinition] = {
        var metrics: [HKQuantityTypeIdentifier: MetricDefinition] = [
            .respiratoryRate: .init(
                metricType: "respiratory_rate_bpm", healthKitUnit: HKUnit.count().unitDivided(by: .minute()),
                serverUnit: "count/min"
            ),
            // The wire field wrist_temperature_delta_c carries absolute Celsius from HealthKit.
            // The server computes the deviation from the personal baseline.
            .appleSleepingWristTemperature: .init(
                metricType: "wrist_temperature_delta_c", healthKitUnit: .degreeCelsius(), serverUnit: "degC"
            ),
            .oxygenSaturation: .init(
                metricType: "oxygen_saturation_pct", healthKitUnit: .percent(), serverUnit: "%",
                healthKitToServerMultiplier: 100
            ),
            .appleWalkingSteadiness: .init(
                metricType: "walking_steadiness_pct", healthKitUnit: .percent(), serverUnit: "%",
                healthKitToServerMultiplier: 100
            ),
            .walkingSpeed: .init(
                metricType: "walking_speed_mps", healthKitUnit: HKUnit.meter().unitDivided(by: .second()),
                serverUnit: "m/s"
            ),
            .dietaryCaffeine: .init(
                metricType: "dietary_caffeine_mg", healthKitUnit: .gramUnit(with: .milli), serverUnit: "mg"
            ),
            .dietaryWater: .init(
                metricType: "dietary_water_ml", healthKitUnit: .literUnit(with: .milli), serverUnit: "mL"
            ),
        ]
        if #available(iOS 18.0, *) {
            metrics[.workoutEffortScore] = .init(
                metricType: "workout_effort_score", healthKitUnit: .appleEffortScore(), serverUnit: "score"
            )
        }
        return metrics
    }()

    static let mindfulSessionMetric = MetricDefinition(
        metricType: "mindful_minutes", healthKitUnit: .minute(), serverUnit: "min"
    )

    static let optionalEnhancedReadTypes: Set<HKSampleType> = {
        var types = quantityTypes(for: Array(optionalEnhancedQuantityMetrics.keys))
        if let mindfulSession = HKObjectType.categoryType(forIdentifier: .mindfulSession) {
            types.insert(mindfulSession)
        }
        return types
    }()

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
        case .optionalEnhanced:
            return optionalEnhancedReadTypes
        }
    }

    static func quantityMetric(forRawIdentifier identifier: String) -> MetricDefinition? {
        quantityMetrics.first { $0.key.rawValue == identifier }?.value
            ?? optionalEnhancedQuantityMetrics.first { $0.key.rawValue == identifier }?.value
    }

    static func metric(forRawIdentifier identifier: String) -> MetricDefinition? {
        if identifier == HKCategoryTypeIdentifier.mindfulSession.rawValue {
            return mindfulSessionMetric
        }
        return quantityMetric(forRawIdentifier: identifier)
    }

    private static func quantityTypes(
        for identifiers: [HKQuantityTypeIdentifier]
    ) -> Set<HKSampleType> {
        Set(identifiers.compactMap(HKObjectType.quantityType(forIdentifier:)))
    }
}
