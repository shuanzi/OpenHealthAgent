import Foundation

// WireJSON capitalizes snake-case segments that start with a digit, e.g. 7d -> 7D.

public struct InsightWindow: Decodable, Equatable, Sendable {
    public let startDate: String?, endDate: String?, days: Int?
}

public enum BaselineTier: String, Decodable, Sendable {
    case favorable, typical, slightlyOff = "slightly_off", notablyOff = "notably_off"

    public var label: String {
        switch self {
        case .favorable: "高于基线"
        case .typical: "基线内"
        case .slightlyOff: "轻度偏离"
        case .notablyOff: "显著偏离"
        }
    }

    public var isOffBaseline: Bool { self == .slightlyOff || self == .notablyOff }
}

public struct ReadinessCoverage: Decodable, Equatable, Sendable {
    public let coreFactorsReady: Int?, coreFactorsObserved: Int?, coreFactorsTotal: Int?, minRequiredFactors: Int?
}

public struct ReadinessAdjustments: Decodable, Equatable, Sendable {
    public let debtBuffer: Double?, sleepDebt7DH: Double?, clusterPenalty: Double?
    public let vitalsClusterStatus: String?
}

public struct BaselineBand: Decodable, Equatable, Sendable {
    public struct Coverage: Decodable, Equatable, Sendable {
        public let observedDays: Int?, windowDays: Int?, minimumDays: Int?
    }

    public let metric: String?, status: String?, observedDays: Int?, coverage: Coverage?, window: InsightWindow?
    public let p50: Double?, p25: Double?, p75: Double?, iqr: Double?, robustSigma: Double?, sigmaFloor: Double?
    public let direction: String?
}

public struct ReadinessFactor: Decodable, Equatable, Sendable {
    public let factorKey: String?, displayName: String?, unit: String?, value: Double?
    public let sampleCount: Int?, confidence: String?, baselineStatus: String?, baselineTier: BaselineTier?
    public let baselineObservedDays: Int?, baselineP50: Double?, baselineP25: Double?, baselineP75: Double?
    public let robustSigma: Double?, baselineDelta: Double?, zScore: Double?, baseWeight: Double?, effectiveWeight: Double?
    public let efficiencyPct: Double?, durationZScore: Double?, efficiencyZScore: Double?
    public let efficiencyBaseline: [String: JSONValue]?
}

public struct VitalSnapshot: Decodable, Equatable, Sendable {
    public let metric: String?, status: String?, value: Double?, observedDays: Int?
    public let coverage: BaselineBand.Coverage?, window: InsightWindow?
    public let p50: Double?, p25: Double?, p75: Double?, iqr: Double?, robustSigma: Double?, sigmaFloor: Double?
    public let direction: String?, baselineStatus: String?, baselineTier: BaselineTier?, baselineObservedDays: Int?
    public let baselineP25: Double?, baselineP50: Double?, baselineP75: Double?, baselineDelta: Double?, zScore: Double?
}

public struct VitalsCluster: Decodable, Equatable, Sendable {
    public struct Coverage: Decodable, Equatable, Sendable {
        public let vitalsReady: Int?, vitalsTotal: Int?
    }

    public let status: String?, coverage: Coverage?, vitalsClusterStatus: String?, clusterPenalty: Double?
    public let offMetrics: [String]?, persistentMetrics: [String]?, message: String?

    public var isOffBaseline: Bool {
        vitalsClusterStatus == "moderate_cluster" || vitalsClusterStatus == "notable_cluster"
    }
}

public struct DerivedInsight: Decodable, Equatable, Sendable {
    public let insightKey: String?, factorKey: String?, tier: String?, value: Double?
    public let metricTypes: [String]?, message: String?
}

public struct DailyReadinessPayload: Decodable, Equatable, Sendable {
    public let localDate: String?, status: String?, readinessScore: Int?, readinessRaw: Double?
    public let actionTier: String?, actionLabel: String?, overallBaselineTier: BaselineTier?, hideScoresMode: Bool?
    public let baselineWindowDays: Int?, coverage: ReadinessCoverage?, adjustments: ReadinessAdjustments?
    public let factors: [ReadinessFactor]?, derivedInsights: [DerivedInsight]?

    public func visibleScore(hideScores: Bool) -> Int? {
        guard !hideScores, hideScoresMode != true, status == "ready" else { return nil }
        return readinessScore
    }

    public var calibrationNightsRemaining: Int? {
        guard status == "calibrating" else { return nil }
        let usable = (factors ?? []).filter { $0.value != nil }.compactMap(\.baselineObservedDays).sorted(by: >)
        let required = coverage?.minRequiredFactors ?? 2
        guard required > 0, usable.count >= required else { return nil }
        return max(0, 7 - usable[required - 1])
    }

    public var headline: String {
        if status == "calibrating" {
            if let nights = calibrationNightsRemaining, nights > 0 { return "基线校准中 · 还需 \(nights) 晚" }
            return "基线校准中"
        }
        return overallBaselineTier?.label ?? "昨夜数据不足"
    }
}

public struct BaselineSummary: Decodable, Equatable, Sendable {
    public let nightHrv: ReadinessFactor?, restingHr: ReadinessFactor?, sleep: ReadinessFactor?
    public let status: String?, coverage: ReadinessCoverage?, vitals: [String: VitalSnapshot]?
    public let vitalsCluster: VitalsCluster?, derivedInsights: [DerivedInsight]?
}

public struct AgentBriefPreview: Decodable, Equatable, Sendable {
    public let recordId: String?, recordKey: String?, title: String?, summaryMarkdown: String?
    public let modelLabel: String?, updatedAt: String?
}

public struct LatestAgentBrief: Decodable, Equatable, Sendable {
    public let localDate: String?, latest: AgentBriefPreview?, morningOutlook: AgentBriefPreview?, eveningReview: AgentBriefPreview?
}

public struct MemberPreferences: Decodable, Equatable, Sendable {
    public let sleepTargetMin: Int?, maxHrOverride: Int?, ageYears: Int?, stepTarget: Int?
    public let elderMobilityEnabled: Bool?, hideScoresMode: Bool?, healthAgeOptIn: Bool?

    public init(sleepTargetMin: Int? = nil, maxHrOverride: Int? = nil, ageYears: Int? = nil, stepTarget: Int? = nil,
                elderMobilityEnabled: Bool? = nil, hideScoresMode: Bool? = nil, healthAgeOptIn: Bool? = nil) {
        self.sleepTargetMin = sleepTargetMin
        self.maxHrOverride = maxHrOverride
        self.ageYears = ageYears
        self.stepTarget = stepTarget
        self.elderMobilityEnabled = elderMobilityEnabled
        self.hideScoresMode = hideScoresMode
        self.healthAgeOptIn = healthAgeOptIn
    }
}

public struct SleepDimensions: Decodable, Equatable, Sendable {
    public struct Coverage: Decodable, Equatable, Sendable {
        public let observedNights7D: Int?, observedNights14D: Int?, restorativeObservedNights28D: Int?
    }
    public struct DurationAdequacy: Decodable, Equatable, Sendable {
        public let sleepDurationH: Double?, targetH: Double?, targetBasis: String?, fractionOfTarget: Double?
    }
    public struct BedtimeWindow: Decodable, Equatable, Sendable {
        public let startLocal: String?, endLocal: String?, advanceMin: Double?
    }

    public let status: String?, coverage: Coverage?, durationAdequacy: DurationAdequacy?
    public let sleepDebt7DH: Double?, sleepDebtTier: String?, missingSleepNights7D: Int?, sleepDebtDailyCreditCapH: Double?
    public let consistencyStatus: String?, consistency14DMadMin: Double?, consistencyTier: String?
    public let onsetMadMin: Double?, wakeMadMin: Double?, efficiencyPct: Double?, efficiencyBasis: String?, efficiencyTier: String?
    public let fragmentationAwakeCount: Int?, fragmentationAwakeMin: Double?, restorativePct: Double?
    public let restorativeBaselinePct: Double?, restorativeDeltaPct: Double?, suggestedBedtimeWindow: BedtimeWindow?
    public let hideScoresMode: Bool?
    public var hidesScores: Bool {
        hideScoresMode ?? [sleepDebt7DH, consistency14DMadMin, onsetMadMin, wakeMadMin, efficiencyPct,
            restorativePct, restorativeBaselinePct, restorativeDeltaPct, durationAdequacy?.fractionOfTarget,
            suggestedBedtimeWindow?.advanceMin].allSatisfy { $0 == nil }
    }
}

public struct TrainingCoverage: Decodable, Equatable, Sendable {
    public let sampleCount: Int?, coveredMinutes: Double?
}

public struct TrainingLoadMethod: Decodable, Equatable, Sendable {
    public let zoneWeights: [Int]?, maxGapSeconds: Int?, trimpLogScale: Double?, trainingLoadCeiling: Double?
}

public struct ACWRPayload: Decodable, Equatable, Sendable {
    public struct Coverage: Decodable, Equatable, Sendable {
        public let observedDays: Int?, activeDays: Int?, activeWeeks: Int?
        public let priorActiveWeeks: Int?, minimumPriorActiveWeeks: Int?
    }

    public let status: String?, coverage: Coverage?, acwr: Double?, band: String?
    public let load7D: Double?, load28D: Double?, localDate: String?
    public let hideScoresMode: Bool?
    public var hidesScores: Bool { hideScoresMode ?? (acwr == nil && load7D == nil && load28D == nil) }

    public var bandLabel: String {
        switch band {
        case "reduced": "近期负荷偏低"
        case "in_range": "适宜带"
        case "elevated": "近期负荷偏高"
        default: "训练负荷校准中"
        }
    }
}

public struct LongevityCoverage: Decodable, Equatable, Sendable {
    public let slowObservedDays: Int?, dimensionsReady: Int?, slowWindowDays: Int?, recentObservedDays: Int?, partial: Bool?
}

public struct LongevityDimensionPreview: Decodable, Equatable, Sendable {
    public let dimensionKey: String?, displayName: String?, levelLabel: String?, levelTier: String?
    public let velocity: String?, velocityLabel: String?
}

public struct LongevityTeaser: Decodable, Equatable, Sendable {
    public let status: String?, coverage: LongevityCoverage?, recentWindow: InsightWindow?
    public let overallVelocity: String?, overallVelocityLabel: String?
    public let positivePillars: [LongevityDimensionPreview]?, improvementLevers: [LongevityDimensionPreview]?
    public let elderMobilityIncluded: Bool?

    public var elderMobilityCaption: String? {
        elderMobilityIncluded == true ? "含长辈步行稳定性与步速" : nil
    }
}

public struct LongevityDimension: Decodable, Equatable, Sendable {
    public struct Factor: Decodable, Equatable, Sendable {
        public let metric: String?, slow: Double?, recent: Double?, delta: Double?, relativeChangeFloor: Double?
        public let direction: Int?, slowObservedDays: Int?, recentObservedDays: Int?
        public let slowWeeklyMinutes: Double?, recentWeeklyMinutes: Double?, recentSlopePer30D: Double?, slowSlopePer30D: Double?
        public let stepTarget: Int?, slowTargetDays: Int?, recentTargetDays: Int?, scoredRelativeChange: Double?
    }

    public let dimensionKey: String?, displayName: String?, status: String?, levelLabel: String?, levelTier: String?
    public let velocity: String?, velocityLabel: String?
    public let relativeChange: Double?, coverage: LongevityCoverage?, factors: [Factor]?
    public let note: String?, referenceWeeklyMinutes: [Int]?, aerobicMinutesBasis: String?, compositionBasis: String?
}

public struct HealthAgeOffset: Decodable, Equatable, Sendable {
    public struct Factor: Decodable, Equatable, Sendable {
        public let dimensionKey: String?, baseWeight: Double?, effectiveWeight: Double?
        public let relativeChange: Double?, offsetYears: Double?
    }

    public let enabled: Bool?, status: String?, lockedReason: String?, offsetYears: Double?, ageYears: Int?
    public let factors: [Factor]?, disclaimer: String?
}

public struct LongevityResponse: Decodable, Equatable, Sendable {
    public let status: String?, localDate: String?, dimensions: [LongevityDimension]?
    public let slowWindow: InsightWindow?, recentWindow: InsightWindow?, coverage: LongevityCoverage?
    public let velocityThresholds: [String: Double]?, positivePillars: [String]?, improvementLevers: [String]?
    public let healthAge: HealthAgeOffset?
    public let hideScoresMode: Bool?
    public var hidesScores: Bool {
        hideScoresMode ?? (healthAge == nil && !(dimensions ?? []).contains { $0.relativeChange != nil })
    }
}

public enum ExperimentStatus: String, Decodable, Sendable {
    case active, paused, completed, archived

    public var label: String {
        switch self {
        case .active: "进行中"
        case .paused: "已暂停"
        case .completed: "已完成"
        case .archived: "已归档"
        }
    }
}

public struct ExperimentProgress: Decodable, Equatable, Sendable {
    public let yesCount: Int?, noCount: Int?, minimumPerGroup: Int?, window: InsightWindow?

    public var isUnlocked: Bool {
        guard let minimumPerGroup, minimumPerGroup > 0 else { return false }
        return (yesCount ?? 0) >= minimumPerGroup && (noCount ?? 0) >= minimumPerGroup
    }
}

public struct ExperimentImpact: Decodable, Equatable, Sendable {
    public struct Coverage: Decodable, Equatable, Sendable {
        public let pairedDays: Int?, minimumPerGroup: Int?
    }
    public struct Method: Decodable, Equatable, Sendable {
        public let test: String?, effect: String?, continuityCorrection: Double?, tieCorrection: Bool?
    }

    public let status: String?, targetMetric: String?, tagKey: String?, window: InsightWindow?
    public let yesCount: Int?, noCount: Int?, coverage: Coverage?
    public let difference: Double?, medianDiff: Double?, pValue: Double?, mannWhitneyU: Double?, associationDirection: String?
    public let disclaimer: String?, method: Method?
    public let hideScoresMode: Bool?
    public var hidesScores: Bool { hideScoresMode ?? (medianDiff == nil && difference == nil) }
}

public struct HabitExperiment: Decodable, Equatable, Identifiable, Sendable {
    public var id: String { experimentId }
    public let experimentId: String, tagKey: String?, title: String?, targetMetric: String?, status: ExperimentStatus?
    public let startedDate: String?, endedDate: String?, createdAt: String?, updatedAt: String?
    public let sampleProgress: ExperimentProgress?, impact: ExperimentImpact?
    public let activeExperimentCount: Int?, activeExperimentWarning: String?

    public var unlockedImpact: ExperimentImpact? {
        guard sampleProgress?.isUnlocked == true,
              impact?.status == "notable_association" || impact?.status == "no_clear_pattern" else { return nil }
        return impact
    }
}

public struct BehaviorLog: Decodable, Equatable, Identifiable, Sendable {
    public var id: String { logId }
    public let logId: String, localDate: String?, tagKey: String?, occurred: Bool?, valueText: String?
    public let loggedTimeLocal: String?, source: String?, createdAt: String?, updatedAt: String?
}

public struct ExperimentsResponse: Decodable, Equatable, Sendable {
    public let items: [HabitExperiment]?, recentLogs: [BehaviorLog]?, activeExperimentCount: Int?
    public let hideScoresMode: Bool?
}

public struct MemoryFrontmatter: Decodable, Equatable, Sendable {
    public let schemaVersion: String?, memberSlug: String?, docType: String?, revision: Int?
    public let updatedAt: String?, updatedBy: String?
}

public struct MemoryEntry: Decodable, Equatable, Identifiable, Sendable {
    public var id: String { entryId }
    public let entryId: String, docType: String?, section: String?, fact: String?
    public let validFrom: String?, expiresAt: String?, status: String?, source: String?
}

public struct MemoryDocument: Decodable, Equatable, Sendable {
    public let frontmatter: MemoryFrontmatter?, sections: [String: [MemoryEntry]]?
    public let unsectionedEntries: [MemoryEntry]?, rawUserBlocks: [String]?, readOnly: Bool?, rawText: String?

    public var entries: [MemoryEntry] { (sections ?? [:]).values.flatMap { $0 } + (unsectionedEntries ?? []) }
}

public struct PersonalMemoryResponse: Decodable, Equatable, Sendable {
    public let diskPath: String?, memberSlug: String?, etag: String?
    public let profile: MemoryDocument?, activeContext: MemoryDocument?
    public let expiredPendingCount: Int?, freeformNotesPresent: Bool?, byteSizes: [String: Int]?
    public let parseWarnings: [String]?, changelogPreview: [String]?

    public var proposalCount: Int { activeContext?.entries.count(where: { $0.status == "proposed" }) ?? 0 }
    public var canModify: Bool { profile?.readOnly == false && activeContext?.readOnly == false && etag?.isEmpty == false }
}

public enum MemoryProposalAction: String, Sendable {
    case accept, dismiss
}

public struct MemoryMutationResponse: Decodable, Equatable, Sendable {
    public let newEtag: String?, entry: MemoryEntry?, action: String?, revisions: [String: Int]?
    public let byteSizes: [String: Int]?, byteLimits: [String: Int]?
    public let archivedCount: Int?, remainingActiveCount: Int?, pendingProposalsCount: Int?
}

public struct BehaviorLogCorrection: Sendable {
    public let localDate: String
    public let occurred: Bool
    public let valueText: String?

    public init(localDate: String, occurred: Bool, valueText: String? = nil) {
        self.localDate = localDate
        self.occurred = occurred
        self.valueText = valueText
    }
}

public enum AgentRecordFilter: String, CaseIterable, Identifiable, Sendable {
    case morning = "晨间", evening = "晚间", weekly = "周复盘", monitoring = "监测"

    public var id: String { rawValue }
    public var recordKey: String? {
        switch self { case .morning: "morning_outlook"; case .evening: "evening_review"; default: nil }
    }
    public var recordKeyPrefix: String? { self == .weekly ? "weekly_review_" : nil }
    var recordType: AgentRecordType {
        switch self {
        case .morning, .evening: .dailyBrief
        case .weekly, .monitoring: .monitoringRecord
        }
    }

    public func matches(_ record: AgentRecord) -> Bool {
        guard record.recordType == recordType else { return false }
        switch self {
        case .morning: return record.recordKey == "morning_outlook"
        case .evening: return record.recordKey == "evening_review"
        case .weekly: return record.recordKey.hasPrefix("weekly_review_")
        case .monitoring: return !record.recordKey.hasPrefix("weekly_review_")
        }
    }
}
