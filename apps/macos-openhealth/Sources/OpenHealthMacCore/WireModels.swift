import Foundation

/// Wire numbers stay optional until explicitly classified. Missing never becomes zero.
public enum TriStateMetricValue<Value: Equatable & Sendable>: Equatable, Sendable {
    case positive(Value)
    case naturalZero(Value)
    case missing

    public var value: Value? {
        switch self { case .positive(let v), .naturalZero(let v): v; case .missing: nil }
    }
    public var isMissing: Bool { if case .missing = self { true } else { false } }
    public var isZero: Bool { if case .naturalZero = self { true } else { false } }
}

extension TriStateMetricValue where Value: Comparable & AdditiveArithmetic {
    public init(_ value: Value?) {
        guard let value else { self = .missing; return }
        self = value == .zero ? .naturalZero(value) : .positive(value)
    }
}

public enum MetricState: String, Codable, Sendable {
    case positive, naturalZero = "natural_zero", missing
    public func classify(_ value: Double?) -> TriStateMetricValue<Double> {
        guard self != .missing, let value else { return .missing }
        return TriStateMetricValue(value)
    }
}

public enum HealthMetricType: String, CaseIterable, Codable, Identifiable, Sendable {
    case steps, walkingRunningDistanceM = "walking_running_distance_m"
    case activeEnergyKcal = "active_energy_kcal", exerciseMinutes = "exercise_minutes"
    case standHours = "stand_hours", heartRateBpm = "heart_rate_bpm"
    case restingHeartRateBpm = "resting_heart_rate_bpm", hrvMs = "hrv_ms"
    case vo2MaxMlKgMin = "vo2_max_ml_kg_min", walkingHeartRateAvgBpm = "walking_heart_rate_avg_bpm"
    case bodyMassKg = "body_mass_kg", bmi, bodyFatPercentage = "body_fat_percentage"
    case respiratoryRateBpm = "respiratory_rate_bpm", wristTemperatureDeltaC = "wrist_temperature_delta_c"
    case oxygenSaturationPct = "oxygen_saturation_pct", walkingSteadinessPct = "walking_steadiness_pct"
    case walkingSpeedMps = "walking_speed_mps", workoutEffortScore = "workout_effort_score"
    case mindfulMinutes = "mindful_minutes", dietaryCaffeineMg = "dietary_caffeine_mg", dietaryWaterMl = "dietary_water_ml"
    case nightHrvMs = "night_hrv_ms"

    public var id: String { rawValue }
    public var isOptional: Bool {
        switch self {
        case .respiratoryRateBpm, .wristTemperatureDeltaC, .oxygenSaturationPct, .walkingSteadinessPct, .walkingSpeedMps,
             .workoutEffortScore, .mindfulMinutes, .dietaryCaffeineMg, .dietaryWaterMl, .nightHrvMs: true
        default: false
        }
    }
}

public enum WorkerProcessorStatus: String, Codable, Sendable {
    case idle, ready, busy, pausedKey = "paused_key", stopped, unknown
    public var label: String {
        switch self {
        case .idle: "空闲"; case .ready: "就绪"; case .busy: "处理中"
        case .pausedKey: "密钥访问已暂停"; case .stopped: "已停止"; case .unknown: "状态未知"
        }
    }
}
public enum SigningSeverity: String, Codable, Sendable { case healthy, warning, expired, unknown }
public struct SigningProfileStatus: Decodable, Equatable, Identifiable, Sendable {
    public let id: String
    public let displayName: String
    public let expiresAt: String?
    public let daysRemaining: Int?
    public let severity: SigningSeverity
    public let observedAt: String?
    public var isExpired: Bool { severity == .expired || (daysRemaining ?? 0) < 0 }
    public var needsAttention: Bool { isExpired || severity == .warning || (daysRemaining.map { $0 <= 3 } ?? false) }
    public var remainingLabel: String {
        if isExpired { return "已过期" }
        guard let daysRemaining else { return "到期时间待核验" }
        if daysRemaining == 0 { return "不足 1 天" }
        return "剩余 \(daysRemaining) 天"
    }
}
public struct SystemStatusModel: Decodable, Equatable, Sendable {
    /// Older local runtimes omit this field. The setup wizard requires it.
    public let warehouseId: String?
    public let runtimeReachable: Bool
    public let processorStatus: WorkerProcessorStatus
    public let databaseReady: Bool
    public let hasIngestedData: Bool
    public let lastIngestedAt: String?
    public let signingProfiles: [SigningProfileStatus]
    public let cloudModelEnabled: Bool
    public let checkedAt: String
}

public struct DailyBriefModel: Decodable, Equatable, Sendable {
    public let localDate: String
    public let provenance: String
    public let headline: String
    public let summaryParagraphs: [String]
    public let generatedAt: String
    public let summaryVersion: String
    public let cloudAuditRef: String?
    public let modelLabel: String?
    public let nonMedicalDisclaimer: String
}
public struct SleepStagesSummary: Decodable, Equatable, Sendable {
    public let deepMin: Double?, coreMin: Double?, remMin: Double?, asleepMin: Double?
    public let awakeMin: Double?, inBedMin: Double?, unknownMin: Double?
}
public struct StepsKPI: Decodable, Equatable, Sendable {
    public let state: MetricState, value: Double?, unit: String, sevenDayAvg: Double?
    public var metric: TriStateMetricValue<Double> { state.classify(value) }
}
public struct SleepKPI: Decodable, Equatable, Sendable {
    public let state: MetricState, value: Double?, unit: String
    public let stages: SleepStagesSummary
    public var metric: TriStateMetricValue<Double> { state.classify(value) }
}
public struct HeartKPI: Decodable, Equatable, Sendable {
    public static let metricType = HealthMetricType.restingHeartRateBpm
    public let state: MetricState, restingBpm: Double?, minBpm: Double?, maxBpm: Double?, unit: String
    public var metric: TriStateMetricValue<Double> { state.classify(restingBpm) }
}
public struct WorkoutsKPI: Decodable, Equatable, Sendable {
    public let state: MetricState, count: Double?, totalDurationSec: Double?
    public var metric: TriStateMetricValue<Double> { state.classify(count) }
}
public struct OverviewKPIs: Decodable, Equatable, Sendable {
    public let steps: StepsKPI, sleepHours: SleepKPI, heartRate: HeartKPI, workouts: WorkoutsKPI
}
public struct RecentSync: Decodable, Equatable, Sendable {
    public let committedBatches: Int, lastCommittedAt: String?
    public let a2ReceiptsPosted: Int, a2ReceiptsPending: Int, jobsQueuedOrLeased: Int
}
public struct OverviewResponse: Decodable, Equatable, Sendable {
    public let localDate: String?, brief: DailyBriefModel?, kpis: OverviewKPIs, recentSync: RecentSync
    public let readiness: DailyReadinessPayload?, baselineSummary: BaselineSummary?, latestAgentBrief: LatestAgentBrief?
    public let longevityTeaser: LongevityTeaser?, memberPreferences: MemberPreferences?, acwr7D28D: ACWRPayload?
}

public struct KeysetPage<Item: Decodable & Equatable & Sendable>: Decodable, Equatable, Sendable {
    public let items: [Item]
    public let nextCursor: String?, prevCursor: String?
    public let limit: Int, hasMore: Bool
}
public struct DailySummaryRow: Decodable, Equatable, Identifiable, Sendable {
    public var id: String { localDate }
    public let localDate: String, timezone: String?
    public let steps: Double?, sleepHours: Double?, restingHeartRateBpm: Double?
    public let activeEnergyKcal: Double?, exerciseMinutes: Double?, workoutCount: Double?
    public let quality: String, qualityNotes: [String], sourceWindowSummary: String?
    public let generatedAt: String, version: String
    public func value(for metric: DailyChartMetric) -> TriStateMetricValue<Double> {
        switch metric {
        case .steps: TriStateMetricValue(steps)
        case .sleep: TriStateMetricValue(sleepHours)
        case .energy: TriStateMetricValue(activeEnergyKcal)
        case .heart: TriStateMetricValue(restingHeartRateBpm)
        }
    }
}
public enum DailyChartMetric: String, CaseIterable, Identifiable, Sendable {
    case steps = "步数", sleep = "睡眠时长", energy = "活动能量", heart = "静息心率"
    public var id: String { rawValue }
    public var unit: String { switch self { case .steps: "步"; case .sleep: "小时"; case .energy: "千卡"; case .heart: "次/分" } }
}
public struct MetricCatalogItem: Decodable, Equatable, Identifiable, Sendable {
    public var id: HealthMetricType { metricType }
    public let metricType: HealthMetricType, domain: String, displayName: String
    public let normalizedUnit: String, rawUnit: String?, rawUnitNote: String?
    public let aggregationLabel: String, latestState: MetricState, latestValue: Double?
    public let latestLocalDate: String?
    public internal(set) var hasAnySamples: Bool
    public var metric: TriStateMetricValue<Double> { latestState.classify(latestValue) }
    public var unitExplanation: String? {
        if metricType == .standHours {
            return "统一按小时展示，兼容以分钟或小时记录的数据。"
        }
        return rawUnitNote
    }
}
public struct MetricCatalogResponse: Decodable, Equatable, Sendable { public let items: [MetricCatalogItem] }
public enum ChartKind: String, Codable, Sendable { case bar, line, range }
public struct TrendPoint: Decodable, Equatable, Identifiable, Sendable {
    public var id: String { localDate }
    public let localDate: String, state: MetricState, value: Double?, minValue: Double?, maxValue: Double?, sampleCount: Int
    public let confidence: String?
    public var metric: TriStateMetricValue<Double> { state.classify(value) }
}
public struct MetricTrendResponse: Decodable, Equatable, Sendable {
    public let metricType: HealthMetricType, displayName: String, normalizedUnit: String
    public let rawUnitNote: String?, aggregationLabel: String, chartKind: ChartKind, points: [TrendPoint]
    public let baselineBand: BaselineBand?
}
public struct MetricSampleRow: Decodable, Equatable, Identifiable, Sendable {
    public var id: String { rowCursorId }
    public let rowCursorId: String, localStartTime: String, localDate: String, timezoneOffset: String?
    public let value: Double?, normalizedUnit: String, sourceName: String?, isDeleted: Bool
}
public struct MetricSamplesResponse: Decodable, Equatable, Sendable {
    public let metricType: HealthMetricType, rawUnitNote: String?, totalVisibleHint: Int
    public let items: [MetricSampleRow], nextCursor: String?, prevCursor: String?, limit: Int, hasMore: Bool
}

public enum SleepStage: String, CaseIterable, Codable, Identifiable, Sendable {
    case awake, rem, core, deep, asleep, inBed = "in_bed", unknown
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .awake: "清醒"; case .rem: "快速眼动"; case .core: "核心睡眠"; case .deep: "深睡"
        case .asleep: "睡眠中（未细分）"; case .inBed: "卧床"; case .unknown: "未知"
        }
    }
}
public struct StageMinutes: Decodable, Equatable, Sendable {
    public let awake: Double?, rem: Double?, core: Double?, deep: Double?, asleep: Double?, inBed: Double?, unknown: Double?
    public func value(_ stage: SleepStage) -> Double? {
        switch stage { case .awake: awake; case .rem: rem; case .core: core; case .deep: deep; case .asleep: asleep; case .inBed: inBed; case .unknown: unknown }
    }
}
public struct SleepSummary: Decodable, Equatable, Sendable {
    public let state: MetricState, asleepTotalMinutes: Double?, inBedMinutes: Double?, awakeMinutes: Double?
    public let stageMinutes: StageMinutes
}
public struct SleepSegmentRow: Decodable, Equatable, Identifiable, Sendable {
    public var id: String { rowCursorId }
    public let rowCursorId: String, stage: SleepStage, startTimeLocal: String, endTimeLocal: String
    public let startTimeUtc: String, endTimeUtc: String, durationMinutes: Double
    public let attributedLocalDate: String, sourceName: String?, isDeleted: Bool
}
public struct SleepResponse: Decodable, Equatable, Sendable {
    public let attributedLocalDate: String?, availableDates: [String], attributionRuleNote: String
    public let summary: SleepSummary, segments: [SleepSegmentRow]
    public let sleepDimensions: SleepDimensions?
    public let hideScoresMode: Bool?
}
public struct WorkoutRow: Decodable, Equatable, Identifiable, Sendable {
    public var id: String { rowCursorId }
    public let rowCursorId: String, workoutType: String, displayName: String, localDate: String
    public let startTimeLocal: String, endTimeLocal: String, timezoneOffset: String?
    public let durationSec: Double?, totalEnergyKcal: Double?, distanceM: Double?, avgHeartRateBpm: Double?, maxHeartRateBpm: Double?
    public let sourceName: String?, isDeleted: Bool
    public let hrZonesMinutes: [String: Double]?, trainingLoad: Double?, estimatedHrMax: Bool?, workoutEffortScore: Double?
    public let trainingStatus: String?, trainingCoverage: TrainingCoverage?, trainingLoadMethod: TrainingLoadMethod?
    public let hideScoresMode: Bool?
    public var hidesScores: Bool { hideScoresMode ?? (trainingLoad == nil && workoutEffortScore == nil) }

    public var displayType: String { WorkoutTypeLabel.text(for: workoutType) }
    public var distanceLabel: String? { distanceM.map { "\(DesktopDisplay.number($0 / 1000)) 公里" } }
}
public struct WorkoutsResponse: Decodable, Equatable, Sendable {
    public let availableTypes: [String], items: [WorkoutRow], nextCursor: String?, prevCursor: String?, limit: Int, hasMore: Bool
    public let acwr7D28D: ACWRPayload?
    public let hideScoresMode: Bool?
}
public struct SyncPipelineCounts: Decodable, Equatable, Sendable {
    public let committedBatches: Int, a2ReceiptsPosted: Int, a2ReceiptsPending: Int, jobsDone: Int
    public let jobsQueuedOrLeased: Int, encryptedResultsPublished: Int
}
public struct CloudModelState: Decodable, Equatable, Sendable {
    public let enabled: Bool, stageLabel: String, plannedPolicy: String
}
public struct SyncPipelineRow: Decodable, Equatable, Identifiable, Sendable {
    public var id: String { shortRef }
    public let shortRef: String, committedAt: String, sampleCount: Int, sleepSegmentCount: Int, workoutCount: Int
    public let a2ReceiptPosted: Bool, jobState: String?, resultPublished: Bool
    public var jobLabel: String {
        switch jobState { case "queued": "排队中"; case "leased": "处理中"; case "done": "已完成"; default: "—" }
    }
}
public struct SyncPipelineResponse: Decodable, Equatable, Sendable {
    public let counts: SyncPipelineCounts, a2Disclaimer: String, cloudModel: CloudModelState
    public let items: [SyncPipelineRow], nextCursor: String?, prevCursor: String?, limit: Int, hasMore: Bool
}
public struct AuditEventRow: Decodable, Equatable, Identifiable, Sendable {
    public var id: String { eventRef }
    public let eventRef: String, createdAt: String, actor: String, action: String, resourceType: String, summary: String
}

public enum WireJSON {
    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(type, from: data)
    }
}
