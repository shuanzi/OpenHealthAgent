import Foundation
import Observation

public enum DesktopSection: String, CaseIterable, Identifiable, Sendable {
    case overview = "今日概览", daily = "每日汇总", metrics = "全部指标", sleep = "睡眠分期", workouts = "体能训练", syncAudit = "同步与审计"
    public var id: String { rawValue }
    public var symbol: String {
        switch self { case .overview: "square.grid.2x2"; case .daily: "chart.bar.xaxis"; case .metrics: "waveform.path.ecg"; case .sleep: "moon.zzz"; case .workouts: "figure.run"; case .syncAudit: "arrow.triangle.2.circlepath" }
    }
}
public enum DesktopConnectionPhase: Equatable, Sendable {
    case connecting, ready(hasIngestedData: Bool), runtimeOffline, authInvalid, pausedKey, configurationInvalid, requestFailed
}
public enum TimeRange: String, CaseIterable, Identifiable, Sendable {
    case week = "7 天", month = "30 天", all = "全部已入库"
    public var id: String { rawValue }
    public var dayCount: Int? { switch self { case .week: 7; case .month: 30; case .all: nil } }
}
public enum PageKind: Hashable, Sendable { case days, samples, workouts, pipeline, audit }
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

@MainActor @Observable
public final class WorkspaceModel {
    public var section: DesktopSection = .overview
    public var selectedDay: String?
    public var dailyMetric: DailyChartMetric = .steps
    public var selectedWorkout: String?
    public var auditTab = false
    public private(set) var selectedMetric: HealthMetricType = .steps
    public private(set) var range: TimeRange = .week
    public private(set) var rangeEndDate = LocalDay.string()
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
    private var pages: [PageKind: PaginationState] = [:]
    @ObservationIgnored private let clientProvider: @Sendable () throws -> DesktopClient
    @ObservationIgnored private var loadGeneration = 0

    public init(clientProvider: @escaping @Sendable () throws -> DesktopClient = { try DesktopClient(config: DesktopConfig.load()) }) {
        self.clientProvider = clientProvider
    }
    public var loadKey: String { "\(section.id):\(revision)" }
    public var isEmptyWarehouse: Bool { phase == .ready(hasIngestedData: false) }
    public var processorRestrictionNotice: String? {
        guard case .ready = phase, status?.databaseReady == true, status?.processorStatus == .pausedKey else { return nil }
        return "后台处理暂受限（paused_key），当前仍可浏览已入库数据"
    }
    public var displayedSleepDate: String? { selectedSleepDate ?? sleep?.attributedLocalDate }
    public var currentCatalogItem: MetricCatalogItem? { catalog.first { $0.metricType == selectedMetric } }
    public var visibleSamples: [MetricSampleRow] { (samples?.items ?? []).filter { deletedSamples || !$0.isDeleted } }
    public var visibleSleep: [SleepSegmentRow] { (sleep?.segments ?? []).filter { deletedSleep || !$0.isDeleted } }
    public var visibleWorkouts: [WorkoutRow] {
        (workouts?.items ?? []).filter { (deletedWorkouts || !$0.isDeleted) && (workoutType == nil || $0.workoutType == workoutType) }
    }
    public func page(_ kind: PageKind) -> PaginationState { pages[kind] ?? PaginationState() }
    public func requestRefresh() { revision += 1 }
    public func setRange(_ value: TimeRange) {
        guard value != range else { return }; range = value; pages = [:]; requestRefresh()
    }
    public func setRangeEndDate(_ value: String) {
        guard LocalDay.isValid(value), value != rangeEndDate else { return }
        rangeEndDate = value; pages = [:]; requestRefresh()
    }
    @discardableResult public func setOverviewDate(_ value: String?) -> Bool {
        if let value, !LocalDay.isValid(value) { return false }
        guard value != overviewSelectedDate else { return true }
        overviewSelectedDate = value; requestRefresh()
        return true
    }
    @discardableResult public func setSleepDate(_ value: String?) -> Bool {
        if let value, !LocalDay.isValid(value) { return false }
        guard value != selectedSleepDate else { return true }
        selectedSleepDate = value; requestRefresh()
        return true
    }
    public func selectMetric(_ value: HealthMetricType) {
        guard value != selectedMetric else { return }
        selectedMetric = value; trend = nil; samples = nil; pages[.samples] = PaginationState(); requestRefresh()
    }
    public func setWorkoutType(_ value: String?) {
        guard value != workoutType else { return }
        workoutType = value; selectedWorkout = nil; pages[.workouts] = PaginationState(); requestRefresh()
    }
    public func showDeleted(_ value: Bool, for kind: PageKind) {
        switch kind {
        case .samples: deletedSamples = value
        case .workouts: deletedWorkouts = value
        default: return
        }
        pages[kind] = PaginationState(); requestRefresh()
    }
    public func showDeletedSleep(_ value: Bool) { deletedSleep = value; requestRefresh() }
    public func movePage(_ kind: PageKind, forward: Bool) {
        var state = page(kind)
        if forward ? state.next() : state.previous() { pages[kind] = state; requestRefresh() }
    }
    public func query(for kind: PageKind? = nil) -> DesktopQuery {
        DesktopQuery(from: range.dayCount.map { LocalDay.adding(1 - $0, to: rangeEndDate) },
                     to: range == .all ? nil : rangeEndDate,
                     cursor: kind.flatMap { page($0).cursor }, workoutType: workoutType,
                     includeDeleted: kind == .samples ? deletedSamples : kind == .workouts ? deletedWorkouts : deletedSleep)
    }
    public func trendQuery() -> DesktopQuery {
        var query = query()
        query.limit = range == .all ? 365 : range.dayCount ?? 30
        return query
    }
    private func finishPage(_ kind: PageKind, next: String?, hasMore: Bool, count: Int) {
        var page = page(kind); page.finish(next: next, hasMore: hasMore, itemCount: count); pages[kind] = page
    }
    private func fetchPage<T: Decodable & Sendable>(_ type: T.Type, _ endpoint: DesktopEndpoint,
                                                   kind: PageKind, client: DesktopClient) async throws -> T {
        var query = query(for: kind)
        do { return try await client.fetch(type, endpoint, query: query) }
        catch DesktopError.invalidCursor {
            try Task.checkCancellation()
            var state = PaginationState(); state.begin(); pages[kind] = state
            query.cursor = nil
            return try await client.fetch(type, endpoint, query: query)
        }
    }

    public func refresh() async {
        loadGeneration += 1
        let generation = loadGeneration
        let target = section
        isLoading = true; error = nil
        for kind in [PageKind.days, .samples, .workouts, .pipeline, .audit] {
            var page = page(kind); page.begin(); pages[kind] = page
        }
        defer {
            if generation == loadGeneration {
                isLoading = false
                for key in Array(pages.keys) { pages[key]?.fail() }
            }
        }
        do {
            let client = try clientProvider()
            let status = try await client.fetch(SystemStatusModel.self, .status)
            try Task.checkCancellation()
            guard generation == loadGeneration else { return }
            self.status = status
            if !status.runtimeReachable { throw DesktopError.runtimeOffline }
            if !status.databaseReady {
                throw status.processorStatus == .pausedKey ? DesktopError.pausedKey : DesktopError.serviceUnavailable
            }
            phase = .ready(hasIngestedData: status.hasIngestedData)
            guard status.hasIngestedData || target == .syncAudit else { return }
            switch target {
            case .overview:
                let result = try await client.fetch(OverviewResponse.self, .overview, query: DesktopQuery(date: overviewSelectedDate))
                try Task.checkCancellation(); guard generation == loadGeneration else { return }; overview = result
            case .daily:
                let result = try await fetchPage(KeysetPage<DailySummaryRow>.self, .days, kind: .days, client: client)
                try Task.checkCancellation(); guard generation == loadGeneration else { return }
                days = result.items
                if !days.contains(where: { $0.id == selectedDay }) { selectedDay = days.first?.id }
                finishPage(.days, next: result.nextCursor, hasMore: result.hasMore, count: result.items.count)
            case .metrics:
                let items = try await client.fetch(MetricCatalogResponse.self, .catalog)
                let trend = try await client.fetch(MetricTrendResponse.self, .trend(selectedMetric), query: trendQuery())
                let samples = try await fetchPage(MetricSamplesResponse.self, .samples(selectedMetric), kind: .samples, client: client)
                try Task.checkCancellation(); guard generation == loadGeneration else { return }
                catalog = items.items; self.trend = trend; self.samples = samples
                finishPage(.samples, next: samples.nextCursor, hasMore: samples.hasMore, count: samples.items.count)
            case .sleep:
                let result = try await client.fetch(SleepResponse.self, .sleep, query: DesktopQuery(date: selectedSleepDate, includeDeleted: deletedSleep))
                try Task.checkCancellation(); guard generation == loadGeneration else { return }; sleep = result
            case .workouts:
                let result = try await fetchPage(WorkoutsResponse.self, .workouts, kind: .workouts, client: client)
                try Task.checkCancellation(); guard generation == loadGeneration else { return }; workouts = result
                if !visibleWorkouts.contains(where: { $0.id == selectedWorkout }) { selectedWorkout = visibleWorkouts.first?.id }
                finishPage(.workouts, next: result.nextCursor, hasMore: result.hasMore, count: result.items.count)
            case .syncAudit:
                let pipeline = try await fetchPage(SyncPipelineResponse.self, .pipeline, kind: .pipeline, client: client)
                let audit = try await fetchPage(KeysetPage<AuditEventRow>.self, .audit, kind: .audit, client: client)
                try Task.checkCancellation(); guard generation == loadGeneration else { return }
                self.pipeline = pipeline; self.audit = audit
                finishPage(.pipeline, next: pipeline.nextCursor, hasMore: pipeline.hasMore, count: pipeline.items.count)
                finishPage(.audit, next: audit.nextCursor, hasMore: audit.hasMore, count: audit.items.count)
            }
        } catch is CancellationError { return }
        catch {
            guard generation == loadGeneration, !Task.isCancelled else { return }
            let safe = error as? DesktopError ?? .invalidResponse
            self.error = safe
            switch safe {
            case .runtimeOffline: phase = .runtimeOffline
            case .authInvalid: phase = .authInvalid
            case .pausedKey: phase = .pausedKey
            case .configurationInvalid, .configurationMissing: phase = .configurationInvalid
            default: phase = .requestFailed
            }
        }
    }
}
