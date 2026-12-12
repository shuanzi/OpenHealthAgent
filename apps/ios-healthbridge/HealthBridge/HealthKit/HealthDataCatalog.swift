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

struct BackgroundSentinel: Hashable, Sendable {
    let sampleType: HKSampleType
    let frequency: HKUpdateFrequency
}

enum HealthDataCatalog {
    static func backgroundSentinels(for groups: Set<HealthDataGroup>) -> [BackgroundSentinel] {
        let sentinels = groups.flatMap { group -> [BackgroundSentinel] in
            switch group {
            case .sleep:
                return [.init(sampleType: HKObjectType.categoryType(forIdentifier: .sleepAnalysis)!, frequency: .immediate)]
            case .activity:
                return [.init(sampleType: HKObjectType.workoutType(), frequency: .immediate),
                        .init(sampleType: HKObjectType.quantityType(forIdentifier: .stepCount)!, frequency: .hourly)]
            case .heart:
                return [.init(sampleType: HKObjectType.quantityType(forIdentifier: .restingHeartRate)!, frequency: .hourly),
                        .init(sampleType: HKObjectType.quantityType(forIdentifier: .heartRateVariabilitySDNN)!, frequency: .hourly)]
            case .body:
                return [.init(sampleType: HKObjectType.quantityType(forIdentifier: .bodyMass)!, frequency: .hourly)]
            case .optionalEnhanced:
                return []
            }
        }
        return Set(sentinels).sorted { $0.sampleType.identifier < $1.sampleType.identifier }
    }

    static func displayName(for identifier: String) -> String {
        if identifier == HKObjectType.workoutType().identifier { return "体能训练" }
        if identifier == HKCategoryTypeIdentifier.sleepAnalysis.rawValue { return "睡眠" }
        if identifier == HKCategoryTypeIdentifier.mindfulSession.rawValue { return "正念" }
        let names = [
            "steps": "步数", "walking_running_distance_m": "步行与跑步距离", "active_energy_kcal": "活动能量",
            "exercise_minutes": "锻炼时间", "stand_hours": "站立时间", "heart_rate_bpm": "心率",
            "resting_heart_rate_bpm": "静息心率", "hrv_ms": "心率变异性", "vo2_max_ml_kg_min": "有氧适能",
            "walking_heart_rate_avg_bpm": "步行平均心率", "body_mass_kg": "体重", "bmi": "身体质量指数",
            "body_fat_percentage": "体脂率", "respiratory_rate_bpm": "呼吸频率", "wrist_temperature_delta_c": "手腕温度",
            "oxygen_saturation_pct": "血氧", "walking_steadiness_pct": "步行稳定性", "walking_speed_mps": "步行速度",
            "dietary_caffeine_mg": "咖啡因摄入", "dietary_water_ml": "饮水量", "workout_effort_score": "训练努力程度"
        ]
        return quantityMetric(forRawIdentifier: identifier).flatMap { names[$0.metricType] } ?? "健康数据"
    }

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
