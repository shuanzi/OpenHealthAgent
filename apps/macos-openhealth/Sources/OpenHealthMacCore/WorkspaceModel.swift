import Foundation
import Observation

public enum DesktopSection: String, CaseIterable, Identifiable, Sendable {
    case overview = "概览", longevity = "长寿与实验", daily = "每日趋势", metrics = "指标探索", sleep = "睡眠分期"
    case workouts = "体能训练", agentRecords = "Agent 协作", syncAudit = "同步与审计", familyControl = "家庭与管控"
    public var id: String { rawValue }
    public var shortcut: String { String((Self.allCases.firstIndex(of: self) ?? 0) + 1) }

    public var symbol: String {
        switch self { case .overview: "square.grid.2x2"; case .longevity: "chart.line.uptrend.xyaxis"; case .daily: "chart.bar.xaxis"; case .metrics: "waveform.path.ecg"; case .sleep: "moon.zzz"; case .workouts: "figure.run"; case .syncAudit: "arrow.triangle.2.circlepath"; case .agentRecords: "doc.text"; case .familyControl: "person.2" }
    }
}
public enum DesktopConnectionPhase: Equatable, Sendable {
    case connecting, unconfiguredFirstRun, ready(hasIngestedData: Bool), runtimeOffline, authInvalid, pausedKey, configurationInvalid, requestFailed
}
public enum RequestRecovery: String, Sendable {
    case latestSleep = "回到最新已入库睡眠日"
    case latestOverview = "回到最新概览"
    case clearFilters = "清除筛选并重试"
}
public enum TimeRange: String, CaseIterable, Identifiable, Sendable {
    case week = "7 天", fortnight = "14 天", month = "30 天", all = "全部已入库"
    public var id: String { rawValue }
    public var dayCount: Int? { switch self { case .week: 7; case .fortnight: 14; case .month: 30; case .all: nil } }
}
public enum PageKind: Hashable, Sendable { case days, samples, workouts, pipeline, audit, records }
public enum RefreshScope: Equatable, Sendable {
    case full, section, page(PageKind), metricSelection, agentSchedule
}
public struct PaginationState: Equatable, Sendable {
    public private(set) var cursor: String?
    public private(set) var nextCursor: String?
    public private(set) var previousCursors: [String?] = []
    public private(set) var hasMore = false
    public private(set) var isLoading = false
    public private(set) var itemCount = 0
    public var pageNumber: Int { previousCursors.count + 1 }
    public var canGoBack: Bool { !previousCursors.isEmpty && !isLoading }
    public var canGoNext: Bool { hasMore && nextCursor != nil && !isLoading }
    public init() {}
    public mutating func begin() { isLoading = true }
    public mutating func finish(next: String?, hasMore: Bool, itemCount: Int) {
        nextCursor = next; self.hasMore = hasMore; self.itemCount = itemCount; isLoading = false
    }
    public mutating func fail() { isLoading = false }
    @discardableResult public mutating func next() -> Bool {
        guard canGoNext else { return false }
        previousCursors.append(cursor); cursor = nextCursor; nextCursor = nil; hasMore = false
        return true
    }
    @discardableResult public mutating func previous() -> Bool {
        guard canGoBack else { return false }
        cursor = previousCursors.removeLast(); nextCursor = nil; hasMore = false
        return true
    }
    public mutating func reset() { self = PaginationState() }
}

private struct MetricsQueryKey: Equatable {
    let metric: HealthMetricType
    let trend: DesktopQuery
    let samples: DesktopQuery
}

@MainActor @Observable
public final class WorkspaceModel {
    public var section: DesktopSection = .overview {
        didSet {
            if section != oldValue {
                if oldValue == .agentRecords { cancelAgentScheduleOperations() }
                requestRefresh(scope: .section)
            }
        }
    }
    public var selectedDay: String?
    public var dailyMetric: DailyChartMetric = .steps {
        didSet { if dailyMetric != oldValue { prepareDailyChart() } }
    }
    public var selectedWorkout: String? {
        didSet { preparedSelectedWorkout = preparedWorkouts.first { $0.id == selectedWorkout } }
    }
    public var auditTab = false
    public private(set) var selectedMetric: HealthMetricType = .steps
    public private(set) var range: TimeRange = .week
    public private(set) var rangeEndDate: String
    public private(set) var followsToday = true
    public private(set) var overviewSelectedDate: String?
    public private(set) var selectedSleepDate: String?
    public private(set) var workoutType: String?
    public private(set) var deletedSamples = false
    public private(set) var deletedSleep = false
    public private(set) var deletedWorkouts = false
    public private(set) var revision = 0
    public private(set) var phase: DesktopConnectionPhase = .connecting
    public private(set) var error: DesktopError?
    public private(set) var isLoading = false
    public private(set) var status: SystemStatusModel?
    public private(set) var overview: OverviewResponse?
    public private(set) var days: [DailySummaryRow] = []
    public private(set) var catalog: [MetricCatalogItem] = []
    public private(set) var trend: MetricTrendResponse?
    public private(set) var samples: MetricSamplesResponse?
    public private(set) var sleep: SleepResponse?
    public private(set) var workouts: WorkoutsResponse?
    public private(set) var pipeline: SyncPipelineResponse?
    public private(set) var audit: KeysetPage<AuditEventRow>?
    public private(set) var familyDirectory: [FamilyMember] = []
    public var members: [FamilyMember] { familyDirectory.filter { !$0.deleting } }
    public private(set) var selectedMemberId: String?
    public private(set) var supportsFamily = false
    public private(set) var memberDetails: FamilyMemberDetails?
    public private(set) var memberDetailsUnavailable = false
    public private(set) var recordType: AgentRecordType?
    public private(set) var recordFilter: AgentRecordFilter?
    public private(set) var showsPersonalMemory = false
    public private(set) var memoryIncludesExpired = false
    public private(set) var personalMemory: PersonalMemoryResponse? {
        didSet { prepareMemory() }
    }
    public private(set) var memoryError: DesktopAdminError?
    public private(set) var showsExperiments = false
    public private(set) var longevity: LongevityResponse?
    public private(set) var experiments: ExperimentsResponse? {
        didSet {
            logsByTag = Dictionary(grouping: experiments?.recentLogs ?? [], by: { $0.tagKey ?? "" })
            let experimentTags = Set((experiments?.items ?? []).map { $0.tagKey ?? "" })
            otherBehaviorLogs = (experiments?.recentLogs ?? []).filter { !experimentTags.contains($0.tagKey ?? "") }
            otherLogPageNumber = 1
            experimentPageNumber = 1
            logPageNumbers = [:]
            prepareExperiments()
        }
    }
    public private(set) var experimentFilter: ExperimentListFilter = .all
    public private(set) var experimentPageNumber = 1
    public private(set) var experimentItems: [HabitExperiment] = []
    public private(set) var logsByTag: [String: [BehaviorLog]] = [:]
    public private(set) var logPageNumbers: [String: Int] = [:]
    public private(set) var otherBehaviorLogs: [BehaviorLog] = []
    public private(set) var otherLogPageNumber = 1
    public private(set) var sleepDetailPageNumber = 1
    public private(set) var sleepIntervals: [SleepTimelineInterval] = []
    public private(set) var sleepDateOptions: [String] = []
    public private(set) var sleepAccessibilitySummary = ""
    public private(set) var sleepTimelineWindow = 1
    public private(set) var sleepShowsAllIntervals = false
    public private(set) var displayedSleepIntervals: [SleepTimelineInterval] = []
    public private(set) var sleepHatchedIntervals: [SleepTimelineInterval] = []
    public private(set) var preparedDailyChart = ChartPresentation(points: [])
    public private(set) var preparedMetricChart = ChartPresentation(points: [])
    public private(set) var memoryPresentation: MemoryPresentation
    public private(set) var selectedRecordJSON: [RecordJSONField] = []
    public private(set) var selectedRecordMarkdownDocument = SafeMarkdownDocument()
    public private(set) var selectedWeeklyReviewAnchor: WeeklyReviewAnchor?
    public private(set) var selectedWeeklyTrendState: WeeklyTrendLoadState = .idle
    private struct MarkdownCacheKey: Equatable {
        let id: String
        let updatedAt: String
        let summaryMarkdown: String
    }
    private var selectedMarkdownKey: MarkdownCacheKey?
    private struct WeeklyTrendCacheKey: Hashable {
        let configurationEpoch: Int
        let memberId: String
        let weekId: String
    }
    private var weeklyReviewTrendsCache: [WeeklyTrendCacheKey: WeeklyTrendCardPresentation] = [:]
    private var weeklyReviewTrendsLRU: [WeeklyTrendCacheKey] = []
    @ObservationIgnored private var weeklyReviewTrendsTask: Task<Void, Never>?
    @ObservationIgnored private var weeklyReviewTrendsRequestID = 0
    private var weeklyReviewTrendsKey: WeeklyTrendCacheKey?
    private var preparedWorkouts: [WorkoutRow] = []
    private var preparedSelectedWorkout: WorkoutRow?
    private var preparedSleep: [SleepSegmentRow] = []
    public private(set) var experimentError: DesktopAdminError?
    public private(set) var memberPreferences: MemberPreferences?
    public private(set) var agentSchedule: AgentScheduleSnapshot?
    public var agentScheduleDraft: AgentScheduleConfig?
    public private(set) var agentSchedulePreview: AgentSchedulePreview?
    public private(set) var agentScheduleRunResponse: AgentScheduleRunResponse?
    public private(set) var agentScheduleSaveError: AgentScheduleSaveError?
    public private(set) var agentScheduleRunConflict: AgentScheduleRunConflict?
    public private(set) var agentScheduleError: String?
    public private(set) var agentScheduleUnavailable = false
    public private(set) var agentScheduleBusy = false
    public private(set) var agentScheduleLoading = false
    public private(set) var agentScheduleRecordNotice: String?
    @ObservationIgnored private var agentScheduleTask: Task<Void, Never>?
    @ObservationIgnored private var agentScheduleOperationID = 0
    @ObservationIgnored private var agentScheduleReadID = 0
    private var agentScheduleOwnsFamilyChange = false

    public var hideScoresMode: Bool { memberPreferences?.hideScoresMode == true }
    public var pendingMemoryProposalCount: Int { memoryPresentation.pendingCount }
    public private(set) var records: KeysetPage<AgentRecord>? {
        didSet { prepareSelectedRecord() }
    }
    public var selectedRecordId: String? {
        didSet { if selectedRecordId != oldValue { prepareSelectedRecord() } }
    }
    public private(set) var isSubmittingFamilyChange = false
    public private(set) var adminConfigurationError: DesktopAdminError?
    public var familyControlDestination: FamilyControlDestination?
    public private(set) var relayVerification: RelayConnectionVerification?
    public private(set) var relayVerificationError: DesktopAdminError?
    public private(set) var isVerifyingRelay = false
    private var presentedSetupMode: SetupWizardMode?
    private var adminClient: DesktopAdminClient?
    private var pages: [PageKind: PaginationState] = [:]
    private var daysQuery: DesktopQuery?
    private var loadedMetricsQuery: MetricsQueryKey?
    private var loadedWorkoutsQuery: DesktopQuery?
    private var loadedOverviewDate: String?
    private var loadedSleepDate: String?
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private let clientProvider: (@Sendable () throws -> DesktopClient)?
    @ObservationIgnored private let transportProvider: @Sendable () -> any DesktopTransport
    @ObservationIgnored private let adminClientProvider: (@Sendable () throws -> DesktopAdminClient)?
    @ObservationIgnored private let setupDefaults: UserDefaults
    @ObservationIgnored private let setupEnvironment: [String: String]
    @ObservationIgnored private let setupHome: URL
    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private var configurationEpoch = 0
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTaskID = 0
    @ObservationIgnored private var pendingRefresh: RefreshScope?
    @ObservationIgnored private var cachedClient: DesktopClient?
    @ObservationIgnored private var cachedClientConfig: DesktopConfig?
    private var memoryEndpointUnavailable = false
    private enum ScoreResource: Hashable { case sleep, workouts, longevity, experiments }
    private var pendingScorePreference: Bool?
    private var staleScoreResources: Set<ScoreResource> = []
    @ObservationIgnored private let pendingUpgradeProbe: (@MainActor () -> Bool)?
    public private(set) var hasPendingUpgrade = false
    private var catalogMemberId: String?
    private var catalogLoaded = false
    @ObservationIgnored private var firstDataPollDeadlines: [String: ContinuousClock.Instant] = [:]

    public init(
        now: @escaping @MainActor () -> Date = { Date() },
        clientProvider: (@Sendable () throws -> DesktopClient)? = nil,
        adminClientProvider: (@Sendable () throws -> DesktopAdminClient)? = nil,
        setupDefaults: UserDefaults = .standard,
        setupEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        setupHome: URL = FileManager.default.homeDirectoryForCurrentUser,
        pendingUpgradeProbe: (@MainActor () -> Bool)? = nil,
        transportProvider: @escaping @Sendable () -> any DesktopTransport = { URLSessionDesktopTransport() }
    ) {
        self.now = now
        self.clientProvider = clientProvider
        self.transportProvider = transportProvider
        self.adminClientProvider = adminClientProvider
        self.setupDefaults = setupDefaults
        self.setupEnvironment = setupEnvironment
        self.setupHome = setupHome
        rangeEndDate = LocalDay.string(now())
        memoryPresentation = MemoryPresentation(nil, day: LocalDay.string(now()))
        self.pendingUpgradeProbe = pendingUpgradeProbe
        updatePendingUpgrade()
    }
    deinit {
        refreshTask?.cancel()
        agentScheduleTask?.cancel()
        weeklyReviewTrendsTask?.cancel()
        cachedClient?.invalidate()
    }
    public var today: String { LocalDay.string(now()) }
    public var loadKey: String { "\(section.id):\(revision)" }
    public var isEmptyWarehouse: Bool { phase == .ready(hasIngestedData: false) }
    public var runtimeOnline: Bool {
        switch phase {
        case .ready, .authInvalid, .pausedKey: true
        case .requestFailed: status?.runtimeReachable == true
        default: false
        }
    }
    public var runtimeLabel: String {
        switch phase {
        case .connecting: "正在检测"
        case .runtimeOffline: "Runtime 离线"
        case .unconfiguredFirstRun: "待初始化"
        case .configurationInvalid: "Runtime 尚未检测"
        default: runtimeOnline ? "Runtime 在线" : "Runtime 状态未知"
        }
    }
    public var selectedMember: FamilyMember? { members.first { $0.id == selectedMemberId } }
    public var lastIngestedAt: String? {
        if let selectedMember { return selectedMember.lastIngestedAt }
        return supportsFamily ? nil : status?.lastIngestedAt
    }

    public var isPresentingSetupWizard: Bool { presentedSetupMode != nil }
    public var canUpgradeLegacyWarehouse: Bool {
        if case .ready = phase { return !supportsFamily }
        return false
    }
    public var canOpenSetupWizardFromRecovery: Bool {
        switch phase {
        case .runtimeOffline, .configurationInvalid, .authInvalid: true
        default: wizardBootstrapController.hasIncompleteSetup
        }
    }
    public var wizardInitialMode: SetupWizardMode {
        if let presentedSetupMode { return presentedSetupMode }
        let bootstrap = wizardBootstrapController
        if bootstrap.hasPendingUpgrade { return .upgrade }
        if bootstrap.hasBootstrapJournal { return .create }
        return bootstrap.ownerConfig != nil || phase != .unconfiguredFirstRun ? .upgrade : .create
    }

    public func bootstrapController(setupDirectory: URL? = nil) -> LocalBootstrapController {
        LocalBootstrapController(environment: setupEnvironment, home: setupHome,
                                 defaults: setupDefaults, setupDirectory: setupDirectory)
    }

    public var wizardBootstrapController: LocalBootstrapController {
        let active = bootstrapController()
        if active.hasPendingUpgrade { return active }
        guard let pending = DesktopLocalFile.setupDirectory(defaults: setupDefaults,
                                                             key: DesktopLocalFile.pendingSetupDirectoryKey)
        else { return active }
        return bootstrapController(setupDirectory: pending)
    }

    public func presentSetupWizard(mode: SetupWizardMode? = nil) {
        presentedSetupMode = mode ?? wizardInitialMode
    }

    public func dismissSetupWizard() {
        presentedSetupMode = nil
        requestRefresh()
    }

    public func rememberPendingSetupDirectory(_ directory: URL) {
        setupDefaults.set(directory.path, forKey: DesktopLocalFile.pendingSetupDirectoryKey)
    }

    public func finishSetup(_ result: LocalBootstrapResult, setupDirectory: URL) async -> WelcomeSetupProgress {
        guard result.serviceStarted else { return .failed(.serviceNotStarted) }
        section = .overview
        phase = .connecting
        await refresh(setupDirectory: setupDirectory)
        guard case .ready = phase else { return .failed(.desktopNotReady(error)) }
        guard supportsFamily else { return .failed(.familyUnavailable) }
        guard canManageFamily, let adminClient else { return .failed(.managementNotReady(adminConfigurationError)) }
        guard adminClient.origin.absoluteString == result.origin,
              status?.warehouseId == result.warehouseId else {
            return .failed(.warehouseMismatch)
        }
        let generation = loadGeneration
        do { try await adminClient.checkLocalAuthorization() }
        catch {
            let failure = error as? DesktopAdminError ?? .invalidResponse
            if generation == loadGeneration {
                self.adminClient = nil
                adminConfigurationError = failure
            }
            return .failed(.managementNotReady(failure))
        }
        guard generation == loadGeneration else { return .failed(.desktopNotReady(error)) }

        let controller = bootstrapController(setupDirectory: setupDirectory)
        if controller.preferredSetupDirectory.path == controller.setupDirectory.path {
            if controller.preferredSetupDirectory.path == controller.defaultSetupDirectory.standardizedFileURL.path {
                setupDefaults.removeObject(forKey: DesktopLocalFile.customSetupDirectoryKey)
            } else {
                setupDefaults.set(controller.preferredSetupDirectory.path, forKey: DesktopLocalFile.customSetupDirectoryKey)
            }
        }
        setupDefaults.removeObject(forKey: DesktopLocalFile.pendingSetupDirectoryKey)
        relayVerification = nil
        relayVerificationError = nil
        return .complete(result)
    }

    public var setupChecklist: SetupChecklistState {
        SetupChecklistState(runtimeAndAdminReady: runtimeOnline && canManageFamily && status?.processorStatus != .pausedKey,
                            relayVerified: relayVerification?.isReady == true, members: members,
                            selectedMemberId: selectedMemberId, hasLegacyIngestedData: status?.hasIngestedData == true)
    }

    public var firstDataPollMemberId: String? {
        guard isEmptyWarehouse, let member = selectedMember, member.deviceCount > 0 else { return nil }
        return member.id
    }

    public func pollForFirstData(memberId: String) async {
        await pollForFirstData(memberId: memberId, interval: .seconds(2), window: .seconds(300))
    }

    func pollForFirstData(memberId: String, interval: Duration, window: Duration) async {
        guard firstDataPollMemberId == memberId else { return }
        let clock = ContinuousClock()
        let deadline = firstDataPollDeadlines[memberId] ?? clock.now.advanced(by: window)
        firstDataPollDeadlines[memberId] = deadline
        while !Task.isCancelled, isEmptyWarehouse, firstDataPollMemberId == memberId,
              clock.now.advanced(by: interval) < deadline {
            do { try await clock.sleep(for: interval) }
            catch { return }
            guard !Task.isCancelled, isEmptyWarehouse, clock.now < deadline, firstDataPollMemberId == memberId else { return }
            if !isLoading && !isSubmittingFamilyChange {
                // The view stops polling when data arrives while this refresh finishes loading the selected page.
                await Task { await refresh() }.value
            }
        }
    }

    public func openFamilyControl(_ destination: FamilyControlDestination) {
        familyControlDestination = destination
        section = .familyControl
    }

    public func verifyRelayConnection(expectedWarehouseId: String? = nil) async {
        guard !isVerifyingRelay else { return }
        isVerifyingRelay = true
        relayVerification = nil
        relayVerificationError = nil
        defer { isVerifyingRelay = false }
        let epoch = configurationEpoch
        do {
            let client = try managementClient()
            let result = try await client.verifyRelayConnection()
            guard epoch == configurationEpoch else { return }
            if result.authenticated, let expectedWarehouseId, result.warehouseId != expectedWarehouseId {
                throw DesktopAdminError.invalidResponse
            }
            relayVerification = result
        } catch is CancellationError {
            return
        } catch {
            guard epoch == configurationEpoch else { return }
            relayVerificationError = error as? DesktopAdminError ?? .invalidResponse
        }
    }

    public var canManageFamily: Bool {
        adminClient != nil && selectedMember != nil && !hasPendingUpgrade
    }
    public var canNavigateWorkspace: Bool { !isSubmittingFamilyChange || agentScheduleOwnsFamilyChange }
    public func managementClient() throws -> DesktopAdminClient {
        updatePendingUpgrade()
        guard !hasPendingUpgrade else { throw DesktopAdminError.configurationMissing }
        guard let adminClient else { throw adminConfigurationError ?? DesktopAdminError.configurationMissing }
        return adminClient
    }

    public func beginFamilyChange() -> Bool {
        guard canManageFamily, !isSubmittingFamilyChange else { return false }
        isSubmittingFamilyChange = true
        return true
    }
    public func endFamilyChange() {
        isSubmittingFamilyChange = false
        updatePendingUpgrade()
    }

    private func updatePendingUpgrade() {
        hasPendingUpgrade = pendingUpgradeProbe?() ?? wizardBootstrapController.hasPendingUpgrade
    }

    public var selectedRecord: AgentRecord? { records?.items.first { $0.id == selectedRecordId } }
    public var processorRestrictionNotice: String? {
        guard case .ready = phase, status?.databaseReady == true, status?.processorStatus == .pausedKey else { return nil }
        return "后台处理暂受限（paused_key），当前仍可浏览已入库数据"
    }
    public var overviewForSelection: OverviewResponse? { loadedOverviewDate == overviewSelectedDate ? overview : nil }
    public var overviewHeading: String {
        let date = overviewSelectedDate ?? overviewForSelection?.localDate
        if date == today { return "今日概览" }
        return overviewSelectedDate == nil ? "最近概览" : "历史概览"
    }
    public var previousOverviewDate: String? {
        guard let day = overviewSelectedDate ?? overviewForSelection?.localDate,
              let previous = LocalDay.adding(-1, to: day),
              previous >= "0001-01-07" else { return nil }
        // Overview also queries a seven-day average ending on the selected day.
        return previous
    }
    public var sleepForSelection: SleepResponse? { loadedSleepDate == selectedSleepDate ? sleep : nil }
    public var displayedSleepDate: String? { sleepForSelection?.attributedLocalDate }
    public var daysForRange: [DailySummaryRow]? { daysQuery == dateRangeQuery ? days : nil }
    public var trendForQuery: MetricTrendResponse? {
        loadedMetricsQuery?.metric == selectedMetric && loadedMetricsQuery?.trend == trendQuery() ? trend : nil
    }
    public var samplesForQuery: MetricSamplesResponse? { loadedMetricsQuery == metricsQueryKey ? samples : nil }
    public var workoutsForQuery: WorkoutsResponse? { loadedWorkoutsQuery == query(for: .workouts) ? workouts : nil }
    public var workoutTypes: [String] {
        var types = (workouts?.availableTypes ?? []).filter(Self.validWorkoutFilter)
        if let workoutType, !types.contains(workoutType) { types.append(workoutType) }
        return types
    }
    public var currentCatalogItem: MetricCatalogItem? { catalog.first { $0.metricType == selectedMetric } }
    public var showsMetricNoSamplesNotice: Bool {
        currentCatalogItem?.hasAnySamples == false && !metricHasLoadedData
    }
    private var metricHasLoadedData: Bool {
        trendForQuery?.points.contains { $0.value != nil || $0.sampleCount > 0 } == true
            || displayedSamples?.items.isEmpty == false
    }
    private func updateCatalogSamplePresence() {
        if metricHasLoadedData, let index = catalog.firstIndex(where: { $0.metricType == selectedMetric }) {
            catalog[index].hasAnySamples = true
        }
    }
    public var sleepHidesScores: Bool {
        localScoreOverride(.sleep) ?? sleep?.hideScoresMode ?? sleep?.sleepDimensions?.hidesScores ?? true
    }
    public var longevityHidesScores: Bool {
        localScoreOverride(.longevity) ?? longevity?.hidesScores ?? true
    }
    public func workoutHidesScores(_ row: WorkoutRow) -> Bool {
        localScoreOverride(.workouts) ?? workouts?.hideScoresMode ?? row.hidesScores
    }
    public func acwrHidesScores(_ payload: ACWRPayload) -> Bool {
        localScoreOverride(.workouts) ?? workouts?.hideScoresMode ?? payload.hidesScores
    }
    public func experimentHidesScores(_ impact: ExperimentImpact) -> Bool {
        localScoreOverride(.experiments) ?? experiments?.hideScoresMode ?? impact.hidesScores
    }
    private func localScoreOverride(_ resource: ScoreResource) -> Bool? {
        staleScoreResources.contains(resource) ? pendingScorePreference : nil
    }
    public var visibleSamples: [MetricSampleRow] { (samplesForQuery?.items ?? []).filter { deletedSamples || !$0.isDeleted } }
    public var visibleSleep: [SleepSegmentRow] { sleepForSelection == nil ? [] : preparedSleep }
    public var visibleWorkouts: [WorkoutRow] { workoutsForQuery == nil ? [] : preparedWorkouts }
    public var selectedWorkoutRow: WorkoutRow? { workoutsForQuery == nil ? nil : preparedSelectedWorkout }

    // Keep the same native controls mounted during a cursor-only reload.
    public var displayedWorkouts: [WorkoutRow] { sameFilters(loadedWorkoutsQuery, query(for: .workouts)) ? preparedWorkouts : [] }
    public var displayedWorkout: WorkoutRow? { sameFilters(loadedWorkoutsQuery, query(for: .workouts)) ? preparedSelectedWorkout : nil }
    public var hasWorkoutsSnapshot: Bool { sameFilters(loadedWorkoutsQuery, query(for: .workouts)) }
    public var displayedSamples: MetricSamplesResponse? {
        guard let loaded = loadedMetricsQuery, loaded.metric == selectedMetric,
              sameFilters(loaded.samples, query(for: .samples)) else { return nil }
        return samples
    }
    private func sameFilters(_ loaded: DesktopQuery?, _ current: DesktopQuery) -> Bool {
        guard var loaded else { return false }
        var current = current
        loaded.cursor = nil
        current.cursor = nil
        return loaded == current
    }
    public var requestRecovery: RequestRecovery? {
        guard phase == .requestFailed else { return nil }
        let customRange = range != .week || !followsToday
        switch section {
        case .overview where overviewSelectedDate != nil: return .latestOverview
        case .sleep where selectedSleepDate != nil || deletedSleep: return .latestSleep
        case .daily where customRange || page(.days).cursor != nil: return .clearFilters
        case .metrics where customRange || selectedMetric != .steps || deletedSamples || page(.samples).cursor != nil: return .clearFilters
        case .workouts where customRange || workoutType != nil || deletedWorkouts || page(.workouts).cursor != nil: return .clearFilters
        case .agentRecords where recordType != nil || page(.records).cursor != nil: return .clearFilters
        default: return nil
        }
    }

    public func resetFailedRequest() {
        guard let recovery = requestRecovery else { return }
        switch recovery {
        case .latestOverview:
            overviewSelectedDate = nil
        case .latestSleep:
            selectedSleepDate = nil
            deletedSleep = false
        case .clearFilters:
            range = .week
            followsToday = true
            rangeEndDate = today
            resetRangePages()
            if section == .metrics {
                selectedMetric = .steps
                deletedSamples = false
            }
            if section == .agentRecords {
                recordType = nil
                recordFilter = nil
                resetRecords()
            }
            if section == .workouts {
                workoutType = nil
                deletedWorkouts = false
                selectedWorkout = nil
            }
        }
        requestRefresh()
    }

    public func page(_ kind: PageKind) -> PaginationState { pages[kind] ?? PaginationState() }
    public func requestRefresh(scope: RefreshScope = .full) {
        refreshTask?.cancel()
        loadGeneration += 1
        if pendingRefresh != .full { pendingRefresh = scope }
        revision += 1
    }
    public func selectMember(_ memberId: String) {
        guard !isSubmittingFamilyChange || agentScheduleOwnsFamilyChange else { return }
        guard selectedMemberId != memberId, members.contains(where: { $0.id == memberId }) else { return }
        loadGeneration += 1
        clearMemberSnapshots()
        selectedMemberId = memberId
        phase = .connecting
        error = nil
        isLoading = false
        requestRefresh()
    }

    public func setRecordType(_ value: AgentRecordType?) {
        guard recordType != value || recordFilter != nil else { return }
        recordFilter = nil
        recordType = value
        resetRecords()
        requestRefresh(scope: .section)
    }

    public func setRecordFilter(_ filter: AgentRecordFilter?) {
        guard recordFilter != filter || recordType != filter?.recordType else { return }
        recordFilter = filter
        recordType = filter?.recordType
        resetRecords()
        requestRefresh(scope: .page(.records))
    }

    public func showPersonalMemory(_ value: Bool) {
        guard showsPersonalMemory != value else { return }
        cancelAgentScheduleOperations()
        showsPersonalMemory = value
        requestRefresh(scope: .section)
    }

    public func setMemoryIncludesExpired(_ value: Bool) {
        guard memoryIncludesExpired != value else { return }
        memoryIncludesExpired = value
        requestRefresh(scope: .section)
    }

    public func showExperiments(_ value: Bool) {
        guard showsExperiments != value else { return }
        showsExperiments = value
        requestRefresh(scope: .section)
    }

    public func saveMemberPreferences(_ preferences: MemberPreferences) async throws {
        guard let memberId = selectedMemberId, beginFamilyChange() else { throw DesktopAdminError.forbidden }
        defer { endFamilyChange() }
        let epoch = configurationEpoch
        let saved = try await managementClient().send(MemberPreferences.self, .savePreferences(memberId: memberId, preferences: preferences))
        guard epoch == configurationEpoch else { return }
        if selectedMemberId == memberId {
            let scoresChanged = (memberPreferences?.hideScoresMode == true) != (saved.hideScoresMode == true)
            memberPreferences = saved
            pendingScorePreference = saved.hideScoresMode
            staleScoreResources = [.sleep, .workouts, .longevity, .experiments]
            if scoresChanged {
                clearWeeklyReviewTrends()
                loadSelectedWeeklyReviewTrends()
            }
        }
        requestRefresh(scope: .section)
    }

    public func resolveMemoryProposal(_ entry: MemoryEntry, action: MemoryProposalAction) async {
        guard let memberId = selectedMemberId, let etag = personalMemory?.etag,
              personalMemory?.activeContext?.entries.contains(entry) == true, entry.status == "proposed",
              entry.expiresAt.map({ $0 >= today }) ?? true else { return }
        await changeMemory(.resolveMemoryProposal(memberId: memberId, entryId: entry.id, action: action, expectedEtag: etag))
    }

    public func compactMemory() async {
        guard let memberId = selectedMemberId, let etag = personalMemory?.etag,
              (personalMemory?.expiredPendingCount ?? 0) > 0 else { return }
        await changeMemory(.compactMemory(memberId: memberId, expectedEtag: etag))
    }

    private func changeMemory(_ action: DesktopAdminAction) async {
        guard personalMemory?.canModify == true, memoryError?.requiresMemoryReload != true, beginFamilyChange() else { return }
        defer { endFamilyChange() }
        let epoch = configurationEpoch
        do {
            _ = try await managementClient().send(MemoryMutationResponse.self, action)
            guard epoch == configurationEpoch else { return }
            personalMemory = nil
            memoryError = nil
            requestRefresh()
        } catch is CancellationError { return }
        catch {
            guard epoch == configurationEpoch else { return }
            memoryError = error as? DesktopAdminError ?? .invalidResponse
        }
    }

    public func updateExperiment(_ experiment: HabitExperiment, status: ExperimentStatus? = nil,
                                 correction: BehaviorLogCorrection? = nil) async {
        guard let memberId = selectedMemberId, experiments?.items?.contains(experiment) == true,
              beginFamilyChange() else { return }
        defer { endFamilyChange() }
        experimentError = nil
        let epoch = configurationEpoch
        do {
            _ = try await managementClient().send(HabitExperiment.self, .updateExperiment(memberId: memberId,
                experimentId: experiment.id, status: status, logCorrection: correction))
            guard epoch == configurationEpoch else { return }
            requestRefresh()
        } catch is CancellationError { return }
        catch {
            guard epoch == configurationEpoch else { return }
            experimentError = error as? DesktopAdminError ?? .invalidResponse
        }
    }

    public var agentScheduleHasUnsavedChanges: Bool {
        guard let draft = agentScheduleDraft, let saved = agentSchedule?.schedule else { return false }
        return draft.writableFields != saved.writableFields
    }

    private var isAgentSchedulePage: Bool { section == .agentRecords && !showsPersonalMemory }

    /// One owner for preview/save/run/navigation; cancellation also releases its management lock.
    public func cancelAgentScheduleOperations() {
        agentScheduleTask?.cancel()
        agentScheduleTask = nil
        agentScheduleOperationID &+= 1
        agentScheduleBusy = false
        agentScheduleLoading = false
        if agentScheduleOwnsFamilyChange {
            agentScheduleOwnsFamilyChange = false
            endFamilyChange()
        }
    }

    private func scheduleOperationIsCurrent(epoch: Int, memberId: String, operation: Int) -> Bool {
        epoch == configurationEpoch && selectedMemberId == memberId && operation == agentScheduleOperationID
            && isAgentSchedulePage && !Task.isCancelled
    }

    private func performAgentScheduleOperation(management: Bool,
        _ body: @escaping @MainActor (String, Int, Int) async throws -> Void) async {
        guard isAgentSchedulePage, !agentScheduleBusy, let memberId = selectedMemberId else { return }
        if management {
            guard beginFamilyChange() else { return }
            agentScheduleOwnsFamilyChange = true
        }
        let epoch = configurationEpoch
        agentScheduleOperationID &+= 1
        let operation = agentScheduleOperationID
        agentScheduleBusy = true
        agentScheduleError = nil
        agentScheduleSaveError = nil
        agentScheduleRunConflict = nil
        agentScheduleRecordNotice = nil
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if epoch == self.configurationEpoch, self.selectedMemberId == memberId,
                   operation == self.agentScheduleOperationID {
                    self.agentScheduleTask = nil
                    self.agentScheduleBusy = false
                    if self.agentScheduleOwnsFamilyChange {
                        self.agentScheduleOwnsFamilyChange = false
                        self.endFamilyChange()
                    }
                }
            }
            do { try await body(memberId, epoch, operation) }
            catch is CancellationError { return }
            catch {
                guard self.scheduleOperationIsCurrent(epoch: epoch, memberId: memberId, operation: operation) else { return }
                if let failure = error as? AgentScheduleSaveError {
                    self.agentScheduleSaveError = failure
                    self.agentScheduleError = failure.localizedDescription
                    if failure.error == "not_found" { self.clearMemberSnapshots(); self.requestRefresh() }
                } else if let conflict = error as? AgentScheduleRunConflict {
                    self.agentScheduleRunConflict = conflict
                    self.agentScheduleError = conflict.localizedDescription
                    if conflict.error == "schedule_slot_already_used",
                       let client = try? self.readClient(setupDirectory: nil).client {
                        // Reload runs inside this schedule operation; never cancel or replace the user's record refresh.
                        await self.loadAgentSchedule(client: client, generation: nil, key: nil)
                    }
                } else if let error = error as? DesktopError {
                    if error == .notFound {
                        do {
                            let client = try self.readClient(setupDirectory: nil).client
                            await self.handleMissingAgentSchedule(client: client, memberId: memberId) {
                                self.scheduleOperationIsCurrent(epoch: epoch, memberId: memberId, operation: operation)
                            }
                        } catch {
                            guard self.scheduleOperationIsCurrent(epoch: epoch, memberId: memberId, operation: operation) else { return }
                            self.agentScheduleError = (error as? DesktopError ?? .invalidResponse).localizedDescription
                        }
                    } else { self.agentScheduleError = error.localizedDescription }
                } else {
                    self.agentScheduleError = (error as? DesktopAdminError ?? .invalidResponse).localizedDescription
                }
            }
        }
        agentScheduleTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    public func previewAgentSchedule(slot: AgentScheduleSlot) async {
        guard !agentScheduleHasUnsavedChanges, agentSchedule != nil, !agentScheduleBusy else { return }
        agentSchedulePreview = nil
        await performAgentScheduleOperation(management: false) { [self] memberId, epoch, operation in
            let client = try readClient(setupDirectory: nil).client
            let preview = try await client.previewAgentSchedule(memberID: memberId, slot: slot)
            guard epoch == configurationEpoch, selectedMemberId == memberId,
                  scheduleOperationIsCurrent(epoch: epoch, memberId: memberId, operation: operation) else { return }
            agentSchedulePreview = preview
        }
    }

    public func saveAgentSchedule() async {
        guard let draft = agentScheduleDraft else { return }
        await performAgentScheduleOperation(management: true) { [self] memberId, epoch, operation in
            let saved = try await managementClient().saveAgentSchedule(memberID: memberId, config: draft)
            guard epoch == configurationEpoch, selectedMemberId == memberId,
                  scheduleOperationIsCurrent(epoch: epoch, memberId: memberId, operation: operation) else { return }
            // Member identity is a privacy boundary, not a new schedule validation rule.
            guard saved.memberId == memberId else { throw DesktopAdminError.invalidResponse }
            if let snapshot = agentSchedule {
                agentSchedule = AgentScheduleSnapshot(memberId: memberId, timezone: saved.timezone, schedule: saved.schedule,
                    availableWebhooks: snapshot.availableWebhooks, recentRuns: snapshot.recentRuns)
            }
            if agentScheduleDraft?.writableFields == draft.writableFields { agentScheduleDraft = saved.schedule }
            agentSchedulePreview = nil
            agentScheduleRunResponse = nil
            requestRefresh(scope: .section)
        }
    }

    /// Called only after the view's explicit real-delivery confirmation.
    public func runAgentSchedule(slot: AgentScheduleSlot) async {
        guard !agentScheduleHasUnsavedChanges, agentSchedule != nil, !agentScheduleBusy else { return }
        agentScheduleRunResponse = nil
        await performAgentScheduleOperation(management: true) { [self] memberId, epoch, operation in
            let result = try await managementClient().runAgentSchedule(memberID: memberId, slot: slot)
            guard epoch == configurationEpoch, selectedMemberId == memberId,
                  scheduleOperationIsCurrent(epoch: epoch, memberId: memberId, operation: operation) else { return }
            guard result.memberId == memberId else { throw DesktopAdminError.invalidResponse }
            agentScheduleRunResponse = result
            agentSchedulePreview = nil
            if var snapshot = agentSchedule {
                let ids = Set(result.runs.map(\.id))
                snapshot.recentRuns = Array((result.runs + snapshot.recentRuns.filter { !ids.contains($0.id) }).prefix(14))
                agentSchedule = snapshot
            }
            requestRefresh(scope: .section)
        }
    }

    public func viewAgentScheduleArchive(recordID: String, slot: AgentScheduleSlot, localDate: String) async {
        guard isAgentSchedulePage, !agentScheduleBusy, selectedMemberId != nil else { return }
        // The user's archive navigation supersedes ordinary pagination, including late callbacks.
        supersedeRecordRefresh()
        let generation = loadGeneration
        if records?.items.contains(where: { $0.id == recordID }) == true {
            selectedRecordId = recordID
            agentScheduleRecordNotice = nil
            return
        }
        await performAgentScheduleOperation(management: false) { [self] memberId, epoch, operation in
            let client = try readClient(setupDirectory: nil).client
            let type: AgentRecordType = slot == .weeklyReview ? .monitoringRecord : .dailyBrief
            var query = DesktopQuery(from: localDate, to: localDate, limit: 100, memberId: memberId, recordType: type.rawValue)
            var visited = Set<String>()
            while true {
                let page = try await client.records(query: query)
                guard generation == loadGeneration, epoch == configurationEpoch, selectedMemberId == memberId,
                      scheduleOperationIsCurrent(epoch: epoch, memberId: memberId, operation: operation) else { return }
                if page.items.contains(where: { $0.id == recordID }) {
                    recordFilter = nil
                    recordType = type
                    records = KeysetPage(items: page.items.filter { $0.id == recordID }, nextCursor: nil,
                        prevCursor: nil, limit: 1, hasMore: false)
                    selectedRecordId = recordID
                    var pagination = PaginationState()
                    pagination.finish(next: nil, hasMore: false, itemCount: 1)
                    pages[.records] = pagination
                    agentScheduleRecordNotice = "已定位 \(localDate) 的归档记录；刷新可返回常规记录列表。"
                    return
                }
                guard page.hasMore, let next = page.nextCursor, visited.insert(next).inserted else {
                    agentScheduleRecordNotice = "未找到该归档记录，可能已删除或当前服务暂不可读。"
                    return
                }
                query.cursor = next
            }
        }
    }

    private func supersedeRecordRefresh() {
        refreshTask?.cancel()
        loadGeneration += 1
        isLoading = false
        agentScheduleLoading = false
        for kind in Array(pages.keys) { pages[kind]?.fail() }
        // Archive navigation preserves the visible detail while replacing the list refresh.
        // Its ID may stay unchanged (or the archive lookup may miss), so didSet cannot revive it.
        if selectedWeeklyTrendState == .idle { loadSelectedWeeklyReviewTrends() }
    }

    private func loadAgentSchedule(client: DesktopClient, generation: Int? = nil, key: String? = nil) async {
        guard isAgentSchedulePage, let memberId = selectedMemberId else { return }
        let epoch = configurationEpoch
        agentScheduleReadID &+= 1
        let readID = agentScheduleReadID
        agentScheduleLoading = true
        defer {
            if epoch == configurationEpoch, selectedMemberId == memberId, readID == agentScheduleReadID,
               generation == nil || generation == loadGeneration, key == nil || key == loadKey {
                agentScheduleLoading = false
            }
        }
        do {
            let snapshot = try await client.agentSchedules(memberID: memberId)
            try Task.checkCancellation()
            guard epoch == configurationEpoch, selectedMemberId == memberId,
                  generation == nil || generation == loadGeneration, key == nil || key == loadKey,
                  readID == agentScheduleReadID, isAgentSchedulePage else { return }
            guard snapshot.memberId == memberId else { throw DesktopError.invalidResponse }
            let dirty = agentScheduleHasUnsavedChanges
            agentSchedule = snapshot
            if !dirty { agentScheduleDraft = snapshot.schedule }
            agentScheduleUnavailable = false
        } catch is CancellationError { return }
        catch {
            guard epoch == configurationEpoch, selectedMemberId == memberId,
                  generation == nil || generation == loadGeneration, key == nil || key == loadKey,
                  readID == agentScheduleReadID, isAgentSchedulePage, !Task.isCancelled else { return }
            if error as? DesktopError == .notFound {
                cancelAgentScheduleOperations()
                await handleMissingAgentSchedule(client: client, memberId: memberId) {
                    epoch == self.configurationEpoch && self.selectedMemberId == memberId
                        && (generation == nil || generation == self.loadGeneration) && (key == nil || key == self.loadKey)
                        && self.isAgentSchedulePage && !Task.isCancelled
                }
            } else { agentScheduleError = (error as? DesktopError ?? .invalidResponse).localizedDescription }
        }
    }

    private func handleMissingAgentSchedule(client: DesktopClient, memberId: String,
                                           isCurrent: () -> Bool) async {
        guard isCurrent() else { return }
        agentScheduleReadID &+= 1
        let readID = agentScheduleReadID
        // A 404 invalidates all schedule controls before the member-directory probe completes.
        clearAgentScheduleState()
        do {
            let directory = try await Self.optionalEndpoint { try await client.fetch(FamilyMembersResponse.self, .members) }
            guard isCurrent(), readID == agentScheduleReadID else { return }
            if let directory, !directory.items.contains(where: { $0.id == memberId && !$0.deleting }) {
                try applyFamilyDirectory(directory, client: client, setupDirectory: nil)
                requestRefresh()
            } else {
                agentScheduleUnavailable = true
                agentScheduleError = "当前后台服务暂未支持每日协作任务"
            }
        } catch {
            guard isCurrent(), readID == agentScheduleReadID else { return }
            agentScheduleError = (error as? DesktopError ?? .invalidResponse).localizedDescription
        }
    }

    private func resetRecords() {
        records = nil
        selectedRecordId = nil
        pages[.records] = nil
    }

    private func clearAgentScheduleState() {
        agentSchedule = nil
        agentScheduleDraft = nil
        agentSchedulePreview = nil
        agentScheduleRunResponse = nil
        agentScheduleSaveError = nil
        agentScheduleRunConflict = nil
        agentScheduleError = nil
        agentScheduleUnavailable = false
        agentScheduleLoading = false
        agentScheduleRecordNotice = nil
    }

    private func clearMemberSnapshots() {
        clearWeeklyReviewTrends()
        cancelAgentScheduleOperations()
        clearAgentScheduleState()
        overview = nil
        memberPreferences = nil
        longevity = nil
        experiments = nil
        experimentError = nil
        personalMemory = nil
        memoryError = nil
        memoryEndpointUnavailable = false
        pendingScorePreference = nil
        staleScoreResources = []
        days = []
        catalog = []
        catalogLoaded = false
        catalogMemberId = nil
        preparedWorkouts = []
        preparedSelectedWorkout = nil
        preparedSleep = []
        sleepIntervals = []
        displayedSleepIntervals = []
        sleepHatchedIntervals = []
        sleepDateOptions = []
        sleepAccessibilitySummary = ""
        sleepDetailPageNumber = 1
        sleepTimelineWindow = 1
        sleepShowsAllIntervals = false
        preparedDailyChart = ChartPresentation(points: [])
        preparedMetricChart = ChartPresentation(points: [])
        trend = nil
        samples = nil
        sleep = nil
        workouts = nil
        pipeline = nil
        audit = nil
        memberDetails = nil
        memberDetailsUnavailable = false
        resetRecords()
        pages.removeAll()
        daysQuery = nil
        loadedMetricsQuery = nil
        loadedWorkoutsQuery = nil
        loadedOverviewDate = nil
        loadedSleepDate = nil
        overviewSelectedDate = nil
        selectedSleepDate = nil
        selectedDay = nil
        selectedWorkout = nil
        workoutType = nil
    }

    public func setRange(_ value: TimeRange) {
        let changedDay = updateAutomaticRangeEnd()
        guard value != range else {
            if changedDay { requestRefresh(scope: .section) }
            return
        }
        range = value
        resetRangePages()
        requestRefresh(scope: .section)
    }
    public func setRangeEndDate(_ value: String) {
        guard LocalDay.isValid(value) else { return }
        followsToday = false
        guard value != rangeEndDate else { return }
        rangeEndDate = value
        if range != .all { resetRangePages() }
        requestRefresh(scope: .section)
    }
    @discardableResult private func updateAutomaticRangeEnd() -> Bool {
        guard followsToday else { return false }
        let current = today
        guard current != rangeEndDate else { return false }
        rangeEndDate = current
        if range != .all { resetRangePages() }
        return true
    }
    private func resetRangePages() {
        for kind in [PageKind.days, .samples, .workouts] { pages[kind] = nil }
    }
    @discardableResult public func setOverviewDate(_ value: String?) -> Bool {
        if let value, !LocalDay.isValid(value) { return false }
        guard value != overviewSelectedDate else { return true }
        overviewSelectedDate = value; requestRefresh(scope: .section)
        return true
    }
    @discardableResult public func setSleepDate(_ value: String?) -> Bool {
        if let value, !LocalDay.isValid(value) { return false }
        guard value != selectedSleepDate else { return true }
        selectedSleepDate = value
        sleepDetailPageNumber = 1
        sleepTimelineWindow = 1
        sleepShowsAllIntervals = false
        prepareSleepDateOptions()
        requestRefresh(scope: .section)
        return true
    }
    public func openSleep(for date: String?) {
        guard setSleepDate(date) else { return }
        section = .sleep
    }
    public func selectMetric(_ value: HealthMetricType) {
        guard value != selectedMetric else { return }
        selectedMetric = value; trend = nil; samples = nil; pages[.samples] = PaginationState(); requestRefresh(scope: .metricSelection)
    }
    private nonisolated static func validWorkoutFilter(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && value.unicodeScalars.count <= 80
            && value.unicodeScalars.allSatisfy { $0.value >= 32 }
    }

    public func setWorkoutType(_ value: String?) {
        if let value, !Self.validWorkoutFilter(value) { return }
        guard value != workoutType else { return }
        workoutType = value; selectedWorkout = nil; pages[.workouts] = PaginationState(); requestRefresh(scope: .section)
    }
    public func showDeleted(_ value: Bool, for kind: PageKind) {
        switch kind {
        case .samples: deletedSamples = value
        case .workouts: deletedWorkouts = value
        default: return
        }
        pages[kind] = PaginationState()
        requestRefresh(scope: kind == .samples && trendForQuery == nil ? .metricSelection : .page(kind))
    }
    public func showDeletedSleep(_ value: Bool) {
        deletedSleep = value
        prepareSleepRows()
        requestRefresh(scope: .section)
    }
    public func movePage(_ kind: PageKind, forward: Bool) {
        let changedDay = updateAutomaticRangeEnd()
        var state = page(kind)
        let moves = forward ? state.next() : state.previous()
        if moves {
            pages[kind] = state
            if kind == .records { selectedRecordId = nil }
        }
        if moves || changedDay { requestRefresh(scope: changedDay ? .section : .page(kind)) }
    }
    private var dateRangeQuery: DesktopQuery {
        DesktopQuery(from: range.dayCount.map { LocalDay.adding(1 - $0, to: rangeEndDate) ?? LocalDay.earliest },
                     to: range == .all ? nil : rangeEndDate, memberId: selectedMemberId)
    }
    public func query(for kind: PageKind? = nil) -> DesktopQuery {
        if kind == .records {
            return DesktopQuery(cursor: page(.records).cursor, limit: 30, memberId: selectedMemberId, recordType: recordType?.rawValue,
                                recordKey: recordFilter?.recordKey, recordKeyPrefix: recordFilter?.recordKeyPrefix)
        }
        var query = dateRangeQuery
        query.cursor = kind.flatMap { page($0).cursor }
        switch kind {
        case .samples:
            query.includeDeleted = deletedSamples
        case .workouts:
            query.workoutType = workoutType
            query.includeDeleted = deletedWorkouts
            query.limit = 20
        default:
            break
        }
        return query
    }
    public func trendQuery() -> DesktopQuery {
        var query = query()
        query.limit = range == .all ? 365 : range.dayCount ?? 30
        query.includeBaseline = true
        return query
    }
    private var metricsQueryKey: MetricsQueryKey {
        MetricsQueryKey(metric: selectedMetric, trend: trendQuery(), samples: query(for: .samples))
    }

    private func finishPage(_ kind: PageKind, next: String?, hasMore: Bool, count: Int) {
        var page = page(kind); page.finish(next: next, hasMore: hasMore, itemCount: count); pages[kind] = page
    }

    private func prepareDailyChart() {
        preparedDailyChart = ChartPresentation(points: ChartSeries.points(from: days, metric: dailyMetric))
    }
    private func prepareWorkouts() {
        preparedWorkouts = (workouts?.items ?? []).filter {
            (deletedWorkouts || !$0.isDeleted) && (workoutType == nil || $0.workoutType == workoutType)
        }
        preparedSelectedWorkout = preparedWorkouts.first { $0.id == selectedWorkout }
    }
    private func prepareSleepRows() {
        preparedSleep = (sleep?.segments ?? []).filter { deletedSleep || !$0.isDeleted }
        sleepDetailPageNumber = LocalPage(preparedSleep, page: sleepDetailPageNumber, size: 50).number
    }
    private func prepareSleep() {
        prepareSleepRows()
        sleepIntervals = (sleep?.segments ?? []).compactMap(SleepTimelineInterval.init).sorted { $0.start < $1.start }
        prepareSleepDateOptions()
        sleepAccessibilitySummary = sleep.map(SleepAccessibilitySummary.text(for:)) ?? "暂无睡眠区间"
        prepareSleepWindow()
    }
    private func prepareSleepDateOptions() {
        sleepDateOptions = Array(Set((sleep?.availableDates ?? []) + [selectedSleepDate, displayedSleepDate].compactMap { $0 })).sorted(by: >)
    }
    public var sleepDetailPage: LocalPage<SleepSegmentRow> { LocalPage(visibleSleep, page: sleepDetailPageNumber, size: 50) }
    public func setSleepDetailPage(_ number: Int) { sleepDetailPageNumber = LocalPage(visibleSleep, page: number, size: 50).number }
    public var sleepWindowPage: LocalPage<SleepTimelineInterval> { LocalPage(sleepIntervals, page: sleepTimelineWindow, size: 240) }
    public func setSleepWindow(_ number: Int) {
        sleepTimelineWindow = LocalPage(sleepIntervals, page: number, size: 240).number
        prepareSleepWindow()
    }
    public func showAllSleepIntervals(_ value: Bool) { sleepShowsAllIntervals = value; prepareSleepWindow() }
    private func prepareSleepWindow() {
        sleepTimelineWindow = sleepWindowPage.number
        displayedSleepIntervals = sleepShowsAllIntervals ? sleepIntervals : sleepWindowPage.items
        sleepHatchedIntervals = displayedSleepIntervals.filter { $0.row.stage == .asleep || $0.row.stage == .unknown }
    }
    private func prepareExperiments() { experimentItems = (experiments?.items ?? []).filter(experimentFilter.matches) }
    public var experimentPage: LocalPage<HabitExperiment> { LocalPage(experimentItems, page: experimentPageNumber, size: 10) }
    public func setExperimentFilter(_ value: ExperimentListFilter) {
        experimentFilter = value; experimentPageNumber = 1; prepareExperiments()
    }
    public func setExperimentPage(_ number: Int) { experimentPageNumber = LocalPage(experimentItems, page: number, size: 10).number }
    public func logPage(for experiment: HabitExperiment) -> LocalPage<BehaviorLog> {
        LocalPage(logsByTag[experiment.tagKey ?? ""] ?? [], page: logPageNumbers[experiment.id] ?? 1, size: 15)
    }
    public func setLogPage(_ number: Int, for experiment: HabitExperiment) {
        logPageNumbers[experiment.id] = LocalPage(logsByTag[experiment.tagKey ?? ""] ?? [], page: number, size: 15).number
    }
    public var otherLogPage: LocalPage<BehaviorLog> { LocalPage(otherBehaviorLogs, page: otherLogPageNumber, size: 15) }
    public func setOtherLogPage(_ number: Int) { otherLogPageNumber = LocalPage(otherBehaviorLogs, page: number, size: 15).number }
    public func refreshPresentationDate() {
        if memoryPresentation.day != today { prepareMemory() }
    }
    private func prepareMemory() { memoryPresentation = MemoryPresentation(personalMemory, day: today) }
    private func prepareRecordJSON() {
        selectedRecordJSON = (selectedRecord?.payloadJson ?? [:]).sorted { $0.key < $1.key }
            .map { RecordJSONField(key: $0.key, text: $0.value.formattedJSON()) }
    }

    private func prepareSelectedRecord() {
        prepareRecordJSON()
        let record = selectedRecord
        let markdownKey = record.map { MarkdownCacheKey(id: $0.id, updatedAt: $0.updatedAt, summaryMarkdown: $0.summaryMarkdown) }
        if selectedMarkdownKey != markdownKey {
            selectedMarkdownKey = markdownKey
            selectedRecordMarkdownDocument = SafeAgentMarkdownParser.parse(record?.summaryMarkdown ?? "")
        }
        selectedWeeklyReviewAnchor = record.flatMap(WeeklyReviewAnchor.parse)
        loadSelectedWeeklyReviewTrends()
    }

    private func clearWeeklyReviewTrends() {
        weeklyReviewTrendsTask?.cancel()
        weeklyReviewTrendsTask = nil
        weeklyReviewTrendsRequestID &+= 1
        weeklyReviewTrendsKey = nil
        weeklyReviewTrendsCache.removeAll()
        weeklyReviewTrendsLRU.removeAll()
        selectedWeeklyTrendState = .idle
    }

    public func retryWeeklyReviewTrends() {
        if let key = weeklyReviewTrendsKey {
            weeklyReviewTrendsCache[key] = nil
            weeklyReviewTrendsLRU.removeAll { $0 == key }
        }
        weeklyReviewTrendsKey = nil
        loadSelectedWeeklyReviewTrends()
    }

    private func loadSelectedWeeklyReviewTrends() {
        guard let anchor = selectedWeeklyReviewAnchor, let memberId = selectedMemberId else {
            weeklyReviewTrendsTask?.cancel()
            weeklyReviewTrendsTask = nil
            weeklyReviewTrendsRequestID &+= 1
            weeklyReviewTrendsKey = nil
            selectedWeeklyTrendState = .idle
            return
        }
        let key = WeeklyTrendCacheKey(configurationEpoch: configurationEpoch, memberId: memberId, weekId: anchor.weekId)
        if weeklyReviewTrendsKey == key { return }
        weeklyReviewTrendsTask?.cancel()
        weeklyReviewTrendsRequestID &+= 1
        let requestID = weeklyReviewTrendsRequestID
        weeklyReviewTrendsKey = key
        if let cached = weeklyReviewTrendsCache[key] {
            weeklyReviewTrendsLRU.removeAll { $0 == key }
            weeklyReviewTrendsLRU.append(key)
            selectedWeeklyTrendState = .loaded(cached)
            weeklyReviewTrendsTask = nil
            return
        }
        selectedWeeklyTrendState = .loading(weekId: anchor.weekId)
        // This task never changes refreshTask/loadGeneration, records, selection or phase.
        weeklyReviewTrendsTask = Task { [weak self] in
            guard let self else { return }
            do {
                guard let client = self.cachedClient else { throw DesktopError.configurationMissing }
                let response = try await client.weeklyReviewTrends(memberID: memberId, weekID: anchor.weekId)
                try Task.checkCancellation()
                guard self.weeklyReviewTrendsRequestID == requestID, self.weeklyReviewTrendsKey == key,
                      self.configurationEpoch == key.configurationEpoch, self.selectedMemberId == memberId else { return }
                guard response.memberId == memberId, response.reviewWeekId == anchor.weekId else { throw DesktopError.invalidResponse }
                let presentation = try WeeklyTrendCardPresentation(response: response)
                self.weeklyReviewTrendsCache[key] = presentation
                self.weeklyReviewTrendsLRU.removeAll { $0 == key }
                self.weeklyReviewTrendsLRU.append(key)
                if self.weeklyReviewTrendsLRU.count > 6 {
                    self.weeklyReviewTrendsCache[self.weeklyReviewTrendsLRU.removeFirst()] = nil
                }
                self.selectedWeeklyTrendState = .loaded(presentation)
            } catch {
                guard !Task.isCancelled, self.weeklyReviewTrendsRequestID == requestID,
                      self.weeklyReviewTrendsKey == key else { return }
                let safe = error as? DesktopError ?? .invalidResponse
                self.selectedWeeklyTrendState = safe == .notFound ? .unavailable : .failed(message: safe.localizedDescription)
            }
            if self.weeklyReviewTrendsRequestID == requestID { self.weeklyReviewTrendsTask = nil }
        }
    }

    private func loadPage(_ kind: PageKind, client: DesktopClient, generation: Int, key: String) async throws {
        switch kind {
        case .days:
            let result = try await fetchPage(KeysetPage<DailySummaryRow>.self, .days, kind: kind, client: client)
            try Task.checkCancellation(); guard generation == loadGeneration, key == loadKey else { return }
            daysQuery = dateRangeQuery; days = result.items; prepareDailyChart()
            if !days.contains(where: { $0.id == selectedDay }) { selectedDay = days.first?.id }
            finishPage(kind, next: result.nextCursor, hasMore: result.hasMore, count: result.items.count)
        case .samples:
            guard selectedMetric != .nightHrvMs else { return }
            let result = try await fetchPage(MetricSamplesResponse.self, .samples(selectedMetric), kind: kind, client: client)
            try Task.checkCancellation(); guard generation == loadGeneration, key == loadKey else { return }
            samples = result; loadedMetricsQuery = metricsQueryKey
            updateCatalogSamplePresence()
            finishPage(kind, next: result.nextCursor, hasMore: result.hasMore, count: result.items.count)
        case .workouts:
            let result = try await fetchPage(WorkoutsResponse.self, .workouts, kind: kind, client: client)
            try Task.checkCancellation(); guard generation == loadGeneration, key == loadKey else { return }
            workouts = result; loadedWorkoutsQuery = query(for: .workouts); prepareWorkouts()
            staleScoreResources.remove(.workouts)
            if !preparedWorkouts.contains(where: { $0.id == selectedWorkout }) { selectedWorkout = preparedWorkouts.first?.id }
            finishPage(kind, next: result.nextCursor, hasMore: result.hasMore, count: result.items.count)
        case .pipeline:
            let result = try await fetchPage(SyncPipelineResponse.self, .pipeline, kind: kind, client: client)
            try Task.checkCancellation(); guard generation == loadGeneration, key == loadKey else { return }
            pipeline = result
            finishPage(kind, next: result.nextCursor, hasMore: result.hasMore, count: result.items.count)
        case .audit:
            let result = try await fetchPage(KeysetPage<AuditEventRow>.self, .audit, kind: kind, client: client)
            try Task.checkCancellation(); guard generation == loadGeneration, key == loadKey else { return }
            audit = result
            finishPage(kind, next: result.nextCursor, hasMore: result.hasMore, count: result.items.count)
        case .records:
            let result = try await Self.optionalEndpoint { try await fetchRecords(client: client) }
            try Task.checkCancellation(); guard generation == loadGeneration, key == loadKey else { return }
            records = result
            agentScheduleRecordNotice = nil
            if !(result?.items.contains { $0.id == selectedRecordId } ?? false) { selectedRecordId = result?.items.first?.id }
            if let result { finishPage(kind, next: result.nextCursor, hasMore: result.hasMore, count: result.items.count) }
            if result != nil { try await prefetchMemoryIfNeeded(client: client, generation: generation, key: key) }
        }
    }

    private func prefetchMemoryIfNeeded(client: DesktopClient, generation: Int, key: String) async throws {
        guard personalMemory == nil, !memoryEndpointUnavailable else { return }
        let snapshot: PersonalMemoryResponse?
        do {
            snapshot = try await client.fetch(PersonalMemoryResponse.self, .memory,
                query: DesktopQuery(memberId: selectedMemberId, includeExpired: memoryIncludesExpired))
        } catch DesktopError.notFound {
            try Task.checkCancellation()
            guard generation == loadGeneration, key == loadKey else { return }
            memoryEndpointUnavailable = true
            return
        } catch is CancellationError { throw CancellationError() }
        catch { return } // Optional prefetch must not interrupt record browsing.
        try Task.checkCancellation()
        guard generation == loadGeneration, key == loadKey else { return }
        personalMemory = snapshot
    }
    private func fetchPage<T: Decodable & Sendable>(_ type: T.Type, _ endpoint: DesktopEndpoint,
                                                   kind: PageKind, client: DesktopClient) async throws -> T {
        let generation = loadGeneration
        let key = loadKey
        var query = query(for: kind)
        do { return try await client.fetch(type, endpoint, query: query) }
        catch DesktopError.invalidCursor {
            try Task.checkCancellation()
            guard generation == loadGeneration, key == loadKey else { throw CancellationError() }
            var state = PaginationState(); state.begin(); pages[kind] = state
            query.cursor = nil
            return try await client.fetch(type, endpoint, query: query)
        }
    }

    private func updateFamily(client: DesktopClient, generation: Int, key: String, setupDirectory: URL?) async throws {
        let directory = try await Self.optionalEndpoint { try await client.fetch(FamilyMembersResponse.self, .members) }
        try Task.checkCancellation()
        guard generation == loadGeneration, key == loadKey else { throw CancellationError() }
        try applyFamilyDirectory(directory, client: client, setupDirectory: setupDirectory)
    }

    private func applyFamilyDirectory(_ directory: FamilyMembersResponse?, client: DesktopClient, setupDirectory: URL?) throws {
        let items = directory?.items ?? []
        if directory != nil {
            guard items.allSatisfy({ FamilyIdentifier.isUUID($0.id) }),
                  Set(items.map(\.id)).count == items.count,
                  items.filter(\.isPrimary).count == 1,
                  !items.contains(where: { $0.isPrimary && $0.deleting }) else { throw DesktopError.invalidResponse }
        }
        let member = items.first { $0.id == selectedMemberId && !$0.deleting } ?? items.first(where: \.isPrimary)
        if selectedMemberId != member?.id { clearMemberSnapshots() }
        familyDirectory = items
        selectedMemberId = member?.id
        supportsFamily = directory != nil
        adminClient = nil
        adminConfigurationError = nil
        if supportsFamily {
            do {
                let admin = try adminClientProvider?() ?? DesktopAdminClient(config: DesktopAdminConfig.load(
                    environment: setupEnvironment, home: setupHome, defaults: setupDefaults, setupDirectory: setupDirectory))
                guard admin.origin == client.origin else { throw DesktopAdminError.originMismatch }
                adminClient = admin
            } catch {
                adminConfigurationError = error as? DesktopAdminError ?? .configurationInvalid
            }
        }
    }

    private func fetchRecords(client: DesktopClient) async throws -> KeysetPage<AgentRecord> {
        let first = try await fetchPage(KeysetPage<AgentRecord>.self, .records, kind: .records, client: client)
        guard let filter = recordFilter else { return first }
        var page = first
        var query = query(for: .records)
        var visited = Set<String>()
        while true {
            let matches = page.items.filter(filter.matches)
            guard matches.isEmpty, page.hasMore, let cursor = page.nextCursor, visited.insert(cursor).inserted else {
                return KeysetPage(items: matches, nextCursor: page.nextCursor, prevCursor: first.prevCursor,
                                  limit: first.limit, hasMore: page.hasMore)
            }
            try Task.checkCancellation()
            query.cursor = cursor
            page = try await client.fetch(KeysetPage<AgentRecord>.self, .records, query: query)
        }
    }

    private func loadMemberPreferences(client: DesktopClient, generation: Int, key: String, force: Bool = false) async throws {
        guard let memberId = selectedMemberId, force || memberPreferences == nil else { return }
        let overview = try await client.fetch(OverviewResponse.self, .overview, query: DesktopQuery(memberId: memberId))
        try Task.checkCancellation()
        guard generation == loadGeneration, key == loadKey else { throw CancellationError() }
        memberPreferences = overview.memberPreferences
    }

    private static func optionalEndpoint<T>(_ request: () async throws -> T) async throws -> T? {
        do { return try await request() }
        catch DesktopError.notFound { return nil }
    }

    /// All entry points share one cancellable request owner.
    public func refresh() async { await refresh(setupDirectory: nil) }

    public func refreshFully() async {
        pendingRefresh = .full
        await refresh()
    }

    private func readClient(setupDirectory: URL?) throws -> (client: DesktopClient, configurationChanged: Bool) {
        if let clientProvider {
            if let cachedClient { return (cachedClient, false) }
            let client = try clientProvider()
            cachedClient = client
            return (client, false)
        }
        let config = try DesktopConfig.load(environment: setupEnvironment, home: setupHome,
                                            defaults: setupDefaults, setupDirectory: setupDirectory)
        if config == cachedClientConfig, let cachedClient { return (cachedClient, false) }
        let changed = cachedClientConfig != nil
        if changed {
            configurationEpoch &+= 1
            cachedClient?.invalidate()
            cachedClient = nil
            adminClient = nil
            adminConfigurationError = nil
            clearMemberSnapshots()
            familyDirectory = []
            selectedMemberId = nil
            supportsFamily = false
            status = nil
            relayVerification = nil
            relayVerificationError = nil
            firstDataPollDeadlines = [:]
            phase = .connecting
        }
        let client = DesktopClient(config: config, transport: transportProvider())
        cachedClientConfig = config
        cachedClient = client
        return (client, changed)
    }

    private func refresh(setupDirectory: URL?) async {
        if setupDirectory == nil, pendingRefresh == nil, let refreshTask, !refreshTask.isCancelled {
            await refreshTask.value
            return
        }
        let scope = pendingRefresh ?? .full
        pendingRefresh = nil
        refreshTask?.cancel()
        refreshTaskID += 1
        let taskID = refreshTaskID
        let task = Task { await performRefresh(scope: scope, setupDirectory: setupDirectory) }
        refreshTask = task
        // SwiftUI callers only wait. Their disappearance must not cancel shared work.
        await task.value
        if refreshTaskID == taskID { refreshTask = nil }
    }

    private func performRefresh(scope requested: RefreshScope, setupDirectory: URL?) async {
        var scope = requested
        // Mirror movePage/setRange: a day rollover makes a date-ranged page request stale for the whole section.
        if updateAutomaticRangeEnd(), case .page(let kind) = scope, [.days, .samples, .workouts].contains(kind) { scope = .section }
        // A schedule-only refresh must neither fetch records nor invalidate an archive lookup.
        if scope != .agentSchedule { loadGeneration += 1 }
        let generation = loadGeneration
        let key = loadKey
        let target = section
        if target == .agentRecords, scope != .agentSchedule { clearWeeklyReviewTrends() }
        isLoading = true; error = nil
        var full = scope == .full || status == nil || phase != .ready(hasIngestedData: true)
        let kinds: [PageKind]
        if scope == .agentSchedule { kinds = [] }
        else if case .page(let kind) = scope { kinds = [kind] }
        else {
            switch target {
            case .daily: kinds = [.days]
            case .metrics: kinds = [.samples]
            case .workouts: kinds = [.workouts]
            case .syncAudit: kinds = [.pipeline, .audit]
            case .agentRecords: kinds = [.records]
            default: kinds = []
            }
        }
        for kind in kinds { var page = page(kind); page.begin(); pages[kind] = page }
        if memoryPresentation.day != today { prepareMemory() }
        defer {
            if generation == loadGeneration {
                isLoading = false
                for key in Array(pages.keys) { pages[key]?.fail() }
            }
        }
        do {
            // During an upgrade to a different setup directory, the saved read
            // configuration can still point at the old, now unbound port.
            if full { updatePendingUpgrade() }
            if hasPendingUpgrade {
                adminClient = nil
                throw DesktopError.configurationMissing
            }
            let (client, configurationChanged) = try readClient(setupDirectory: setupDirectory)
            if configurationChanged {
                full = true
                updatePendingUpgrade()
                if hasPendingUpgrade { throw DesktopError.configurationMissing }
            }
            if full {
                let status: SystemStatusModel
                var familyUpdated = false
                do {
                    status = try await client.fetch(SystemStatusModel.self, .status, query: DesktopQuery(memberId: selectedMemberId))
                } catch DesktopError.notFound {
                    // A member may have been deleted since the last directory read.
                    try await updateFamily(client: client, generation: generation, key: key, setupDirectory: setupDirectory)
                    familyUpdated = true
                    status = try await client.fetch(SystemStatusModel.self, .status, query: DesktopQuery(memberId: selectedMemberId))
                }
                try Task.checkCancellation()
                guard generation == loadGeneration, key == loadKey else { return }
                self.status = status
                if !status.runtimeReachable { throw DesktopError.runtimeOffline }
                if !status.databaseReady {
                    throw status.processorStatus == .pausedKey ? DesktopError.pausedKey : DesktopError.serviceUnavailable
                }
                if !familyUpdated {
                    try await updateFamily(client: client, generation: generation, key: key, setupDirectory: setupDirectory)
                }
                let hasData = selectedMember.map { $0.lastIngestedAt != nil } ?? status.hasIngestedData
                phase = .ready(hasIngestedData: hasData)
            }
            let hasData = selectedMember.map { $0.lastIngestedAt != nil } ?? status?.hasIngestedData ?? false
            guard hasData || [.longevity, .syncAudit, .agentRecords, .familyControl].contains(target) else { return }
            if case .page(let kind) = scope, !full {
                try await loadPage(kind, client: client, generation: generation, key: key)
                return
            }
            switch target {
            case .overview:
                let date = overviewSelectedDate
                let result = try await client.fetch(OverviewResponse.self, .overview, query: DesktopQuery(date: date, memberId: selectedMemberId))
                try Task.checkCancellation()
                guard generation == loadGeneration, key == loadKey else { return }
                loadedOverviewDate = date
                overview = result
                memberPreferences = result.memberPreferences
            case .longevity:
                if supportsFamily { try await loadMemberPreferences(client: client, generation: generation, key: key, force: full) }
                if showsExperiments {
                    let result = try await Self.optionalEndpoint {
                        try await client.fetch(ExperimentsResponse.self, .experiments, query: DesktopQuery(memberId: selectedMemberId))
                    }
                    try Task.checkCancellation()
                    guard generation == loadGeneration, key == loadKey else { return }
                    experiments = result
                    staleScoreResources.remove(.experiments)
                } else {
                    let result = try await Self.optionalEndpoint {
                        try await client.fetch(LongevityResponse.self, .longevity, query: DesktopQuery(memberId: selectedMemberId))
                    }
                    try Task.checkCancellation()
                    guard generation == loadGeneration, key == loadKey else { return }
                    longevity = result
                    staleScoreResources.remove(.longevity)
                }
            case .daily:
                try await loadPage(.days, client: client, generation: generation, key: key)
            case .metrics:
                if full || !catalogLoaded || catalogMemberId != selectedMemberId {
                    let items = try await client.fetch(MetricCatalogResponse.self, .catalog, query: DesktopQuery(memberId: selectedMemberId, includeOptional: true))
                    try Task.checkCancellation()
                    guard generation == loadGeneration, key == loadKey else { return }
                    catalog = items.items
                    catalogLoaded = true
                    catalogMemberId = selectedMemberId
                }
                if selectedMetric.isOptional && !catalog.contains(where: { $0.metricType == selectedMetric }) {
                    selectedMetric = .steps
                    pages[.samples] = nil
                }
                let metric = selectedMetric
                let trend = try await client.fetch(MetricTrendResponse.self, .trend(metric), query: trendQuery())
                try Task.checkCancellation()
                guard generation == loadGeneration, key == loadKey else { return }
                let samples = metric == .nightHrvMs ? nil :
                    try await fetchPage(MetricSamplesResponse.self, .samples(metric), kind: .samples, client: client)
                try Task.checkCancellation(); guard generation == loadGeneration, key == loadKey else { return }
                self.trend = trend; self.samples = samples
                preparedMetricChart = ChartPresentation(points: ChartSeries.points(from: trend.points))
                loadedMetricsQuery = metricsQueryKey
                updateCatalogSamplePresence()
                if let samples {
                    finishPage(.samples, next: samples.nextCursor, hasMore: samples.hasMore, count: samples.items.count)
                }
            case .sleep:
                if supportsFamily { try await loadMemberPreferences(client: client, generation: generation, key: key, force: full) }
                let date = selectedSleepDate
                let result = try await client.fetch(SleepResponse.self, .sleep, query: DesktopQuery(date: date, includeDeleted: deletedSleep, memberId: selectedMemberId))
                try Task.checkCancellation()
                guard generation == loadGeneration, key == loadKey else { return }
                loadedSleepDate = date
                sleep = result
                staleScoreResources.remove(.sleep)
                prepareSleep()
            case .workouts:
                if supportsFamily { try await loadMemberPreferences(client: client, generation: generation, key: key, force: full) }
                try await loadPage(.workouts, client: client, generation: generation, key: key)
            case .syncAudit:
                try await loadPage(.pipeline, client: client, generation: generation, key: key)
                try Task.checkCancellation()
                guard generation == loadGeneration, key == loadKey else { return }
                try await loadPage(.audit, client: client, generation: generation, key: key)
            case .agentRecords:
                guard supportsFamily else { return }
                if showsPersonalMemory {
                    let result = try await Self.optionalEndpoint {
                        try await client.fetch(PersonalMemoryResponse.self, .memory,
                            query: DesktopQuery(memberId: selectedMemberId, includeExpired: memoryIncludesExpired))
                    }
                    try Task.checkCancellation()
                    guard generation == loadGeneration, key == loadKey else { return }
                    personalMemory = result
                    memoryEndpointUnavailable = result == nil
                    memoryError = nil
                    return
                }
                await loadAgentSchedule(client: client, generation: generation, key: key)
                try Task.checkCancellation()
                guard generation == loadGeneration, key == loadKey else { return }
                if scope == .agentSchedule { return }
                try await loadPage(.records, client: client, generation: generation, key: key)
            case .familyControl:
                guard let memberId = selectedMemberId else { return }
                let details = try await Self.optionalEndpoint {
                    try await client.fetch(FamilyMemberDetails.self, .member(memberId))
                }
                try Task.checkCancellation()
                guard generation == loadGeneration, key == loadKey else { return }
                memberDetails = details ?? .empty
                memberDetailsUnavailable = details == nil
                if details != nil { try await loadMemberPreferences(client: client, generation: generation, key: key, force: full) }
            }
        } catch is CancellationError { return }
        catch {
            guard generation == loadGeneration, key == loadKey, !Task.isCancelled else { return }
            let safe = error as? DesktopError ?? .invalidResponse
            self.error = safe
            switch safe {
            case .runtimeOffline: phase = .runtimeOffline
            case .authInvalid: phase = .authInvalid
            case .pausedKey: phase = .pausedKey
            case .configurationMissing: phase = .unconfiguredFirstRun
            case .configurationInvalid: phase = .configurationInvalid
            default: phase = .requestFailed
            }
        }
    }
}
