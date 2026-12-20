import Foundation

/// An unpinned selection follows the device's current day, including after sleep or travel.
struct DailyDateSelection {
    private var pinned: DateComponents?

    mutating func choose(_ value: Date, now: Date = Date(), calendar: Calendar = .current) {
        pinned = calendar.isDate(value, inSameDayAs: now) ? nil : calendar.dateComponents([.year, .month, .day], from: value)
    }

    func date(now: Date = Date(), calendar: Calendar = .current) -> Date {
        let today = calendar.startOfDay(for: now)
        guard let pinned, let date = calendar.date(from: pinned) else { return today }
        return max(DailyHealthDates.window(now: now, calendar: calendar).lowerBound, min(date, today))
    }
}

enum DailyAdvice {
    case brief(DailyBrief)
    case workout(String)
    case bedtime(String)
}

struct DailyProjection: Decodable, Sendable {
    let member_id: String
    let as_of_date: String
    let timezone: String
    let hide_scores_mode: Bool
    let days: [DailyAnalysisDay]
    let week_rows: [DailyWeekRow]
}

struct DailyAnalysisDay: Decodable, Sendable {
    let local_date: String
    let generated_at: Double
    let input_as_of: Double?
    let readiness: DailyReadiness?
    let sleep: DailySleepAnalysis?
    let trends: [DailyTrend]
    let workouts: [DailyWorkoutAnalysis]
    let week: DailyWeek?
    let briefs: [DailyBrief]

    func advice(events: [DailyEvent]) -> DailyAdvice? {
        if let evening = briefs.first(where: { $0.slot == "evening_review" }) { return .brief(evening) }
        let matched = Set(workouts.compactMap { UUID(uuidString: $0.external_uuid) })
        if let workout = events.filter({ event in
            guard event.group == .activity, let id = UUID(uuidString: event.id) else { return false }
            return matched.contains(id)
        }).max(by: { $0.date < $1.date }) { return .workout(workout.id) }
        if let morning = briefs.first(where: { $0.slot == "morning_outlook" }) { return .brief(morning) }
        return sleep?.bedtime.map(DailyAdvice.bedtime)
    }
}
struct DailyReadiness: Decodable, Sendable {
    let status: String
    let action_label: String?
    let action_tier: String?
    let overall_baseline_tier: String?
    let score: Double?
    let factors: [DailyFactor]
    let series: [DailyScorePoint]
}
struct DailyFactor: Decodable, Identifiable, Sendable {
    let key: String
    let label: String
    let value: Double?
    let unit: String?
    let days: Double?
    let baseline: Double?
    let band: String?
    var id: String { key }
    var bandLabel: String {
        switch band {
        case "favorable": "高于基线"
        case "typical": "基线内"
        case "slightly_off": "轻度偏离"
        case "notably_off": "偏离平时"
        default: "基线积累中"
        }
    }
}
struct DailyScorePoint: Decodable, Identifiable, Sendable {
    let date: String
    let score: Double?
    var id: String { date }
}
struct DailySleepAnalysis: Decodable, Sendable {
    let efficiency: Double?
    let debt_hours: Double?
    let regularity: String?
    let interruptions: Double?
    let bedtime: String?
}
struct DailyTrend: Decodable, Identifiable, Sendable {
    let key: String
    let label: String
    let level: String?
    let direction: String?
    let recent: Double?
    let previous: Double?
    let unit: String?
    let recent_days: Double?
    let previous_days: Double?
    var id: String { key }
    var directionLabel: String {
        switch direction {
        case "accelerating": "加速改善"
        case "improving": "稳步向好"
        case "steady": "保持平稳"
        case "softening": "轻度回落"
        case "declining": "有所回落"
        default: "积累可比记录中"
        }
    }
}
struct DailyWorkoutAnalysis: Decodable, Identifiable, Sendable {
    let external_uuid: String
    let zones: [Double?]?
    let load: Double?
    let acwr: Double?
    var id: String { external_uuid }
}
struct DailyWeek: Decodable, Sendable {
    let current: DailyWeekTotals
    let previous: DailyWeekTotals
    let sleep_target_minutes: Double?
    let steps_target: Double?
}
struct DailyWeekTotals: Decodable, Sendable {
    let sleep_nights: Double?
    let step_days: Double?
    let zone_minutes: Double?
    let strength_count: Double?
}
struct DailyWeekRow: Decodable, Identifiable, Sendable {
    let local_date: String
    let sleep_nights: Double?
    let step_days: Double?
    let zone_minutes: Double?
    let strength_count: Double?
    var id: String { local_date }
}
struct DailyBrief: Decodable, Identifiable, Sendable {
    let slot: String
    let title: String
    let summary: String
    let archived_at: Double
    var id: String { slot }
}

struct DailyRemoteRecords: Sendable {
    var state = "unavailable"
    var expiresAt: Date?
    var projection: DailyProjection?
    func day(_ date: String) -> DailyAnalysisDay? { projection?.days.first { $0.local_date == date } }
}

/// Shared by the day page and its single-group charts. No HealthKit values are persisted.
struct DailyReadCache {
    private var calendar: Calendar?
    private var days: [Date: [Set<HealthDataGroup>: DailyLocalRecords]] = [:]
    var lastAnalysisCheck: (time: Date, committed: UInt64)?

    func records(for date: Date, groups: Set<HealthDataGroup>, calendar: Calendar, now: Date = Date()) -> DailyLocalRecords? {
        let day = calendar.startOfDay(for: date)
        guard self.calendar == calendar, let entries = days[day],
              var result = entries[groups] ?? entries.first(where: { $0.key.isSuperset(of: groups) })?.value,
              calendar.isDate(result.readAt, inSameDayAs: now) else { return nil }
        let age = now.timeIntervalSince(result.readAt)
        guard age >= 0, age < (calendar.isDate(day, inSameDayAs: now) ? 60 : 900) else { return nil }

        // A chart may reuse a whole day but must only receive the requested group.
        result.metrics = result.metrics.filter { groups.contains($0.key) }
        result.events.removeAll { !groups.contains($0.group) }
        result.restrictedGroups.formIntersection(groups)
        if !groups.contains(.sleep) { result.sleepStages = [:] }
        return result
    }

    mutating func store(_ records: DailyLocalRecords, groups: Set<HealthDataGroup>, calendar: Calendar) {
        let today = calendar.startOfDay(for: records.readAt)
        let day = calendar.startOfDay(for: records.date)
        if self.calendar != calendar { days.removeAll(); self.calendar = calendar }
        guard let weekAgo = calendar.date(byAdding: .day, value: -7, to: today) else { return }
        let first = calendar.startOfDay(for: weekAgo)
        days = days.filter { (first...today).contains($0.key) }
        guard (first...today).contains(day) else { return }
        days[day] = days[day]?.filter { $0.key.isDisjoint(with: groups) }
        guard records.failedGroups.isEmpty else { return }
        days[day, default: [:]][groups] = records
    }

    func needsAnalysisRefresh(_ cached: DailyRemoteRecords, committed: UInt64, now: Date = Date()) -> Bool {
        guard cached.state == "ready", let expiry = cached.expiresAt, expiry > now,
              let check = lastAnalysisCheck, check.committed == committed,
              Calendar.current.isDate(check.time, inSameDayAs: now) else { return true }
        return !(0..<60).contains(now.timeIntervalSince(check.time))
    }
}

/// Only the preceding days need a separate read. The final point always follows the visible page.
struct DailyHistory {
    struct Request: Equatable {
        let date: Date
        let group: HealthDataGroup
        let metricID: String
        let calendar: Calendar
        let firstDate: Date
        let generation: UUID

        @MainActor
        init?(model: AppModel, date: Date, group: HealthDataGroup, metricID: String,
              calendar: Calendar = .current, now: Date = Date()) {
            let first = DailyHealthDates.window(now: now, calendar: calendar).lowerBound
            guard date >= first, model.dailyCanRead, model.selectedGroups.contains(group) else { return nil }
            self.date = date
            self.group = group
            self.metricID = metricID
            self.calendar = calendar
            firstDate = first
            generation = model.dailyCacheGeneration
        }
    }

    struct Point: Identifiable {
        let date: Date
        let value: Double?
        var id: Date { date }
    }

    let request: Request
    private let previous: [Point]

    func points(current: Double?) -> [Point] {
        previous + [Point(date: request.date, value: current)]
    }

    @MainActor
    init?(_ request: Request, model: AppModel) async {
        var previous: [Point] = []
        for offset in -6 ... -1 {
            guard !Task.isCancelled, request.generation == model.dailyCacheGeneration else { return nil }
            guard let day = request.calendar.date(byAdding: .day, value: offset, to: request.date),
                  day >= request.firstDate else { continue }
            let value: Double?
            do {
                let records = try await model.readDailyLocal(date: day, calendar: request.calendar, groups: [request.group])
                value = records.metrics[request.group]?.first { $0.id == request.metricID }?.value
            } catch is CancellationError { return nil }
            catch { value = nil }
            previous.append(Point(date: day, value: value))
        }
        guard !Task.isCancelled, request.generation == model.dailyCacheGeneration, model.dailyCanRead else { return nil }
        self.request = request
        self.previous = previous
    }
}

@MainActor
final class DailyViewModel: ObservableObject {
    private struct Page {
        var date: Date?
        var local: DailyLocalRecords?
        var remote = DailyRemoteRecords(state: "loading")
        var loading = false
        var localFailed = false
    }

    @Published private var page = Page()
    private var pending: Page?
    var displayedDate: Date? { page.date }
    var local: DailyLocalRecords? { page.local }
    var remote: DailyRemoteRecords { page.remote }
    var loading: Bool { page.loading }
    var localFailed: Bool { page.localFailed }
    private(set) var groups: Set<HealthDataGroup> = []
    private var scoresHidden = false
    private var cacheGeneration: UUID?
    private var generation = UUID()
    private var task: Task<Void, Never>?
    private var expiry: Task<Void, Never>?

    @discardableResult
    func load(model: AppModel, date: Date, hideScores: Bool, network: Bool = true,
              refresh: Bool = false) -> Task<Void, Never> {
        task?.cancel()
        generation = UUID()
        let token = generation
        let key = DailyHealthDates.key(date)
        let sameScope = cacheGeneration == model.dailyCacheGeneration && groups == model.selectedGroups
            && scoresHidden == hideScores && model.dailyCanRead
        cacheGeneration = model.dailyCacheGeneration
        groups = model.selectedGroups
        scoresHidden = hideScores
        let hit = refresh ? nil : model.cachedDailyLocal(date: date)
        var target = sameScope && page.date == date ? page : Page(date: date)
        if let hit { target.local = hit }
        target.loading = hit == nil
        target.localFailed = false
        // Keep the visible date and its values together until the selected day's
        // protected snapshot has been checked. Never wait for a network response.
        if sameScope, let visible = page.date, visible != date {
            pending = target
        } else {
            pending = nil
            page = target
            scheduleExpiry()
        }
        let needsLocal = hit == nil
        let request = Task {
            async let analysis: Void = loadAnalysis(model: model, key: key, hideScores: hideScores, network: network,
                                                   refresh: refresh, token: token)
            if needsLocal {
                let records: DailyLocalRecords?
                let failed: Bool
                do {
                    records = try await model.readDailyLocal(date: date, refresh: refresh)
                    failed = false
                } catch {
                    records = nil
                    failed = !(error is CancellationError)
                }
                guard !Task.isCancelled, token == generation, cacheGeneration == model.dailyCacheGeneration else { return }
                var updated = pending ?? page
                if let records { updated.local = records }
                updated.localFailed = failed
                updated.loading = false
                if pending != nil { pending = updated } else { page = updated }
            }
            await analysis
        }
        task = request
        return request
    }
    private func loadAnalysis(model: AppModel, key: String, hideScores: Bool, network: Bool,
                              refresh: Bool, token: UUID) async {
        let saved = await model.readDailyRemote(date: key, hideScores: hideScores, refresh: false)
        guard !Task.isCancelled, token == generation, cacheGeneration == model.dailyCacheGeneration else { return }
        var updated = pending ?? page
        updated.remote = saved
        pending = nil
        page = updated
        scheduleExpiry()
        guard network, refresh || model.needsDailyRefresh(saved) else { return }
        let received = await model.readDailyRemote(date: key, hideScores: hideScores, refresh: true)
        guard !Task.isCancelled, token == generation, cacheGeneration == model.dailyCacheGeneration else { return }
        page.remote = received
        scheduleExpiry()
    }
    func conceal() {
        generation = UUID()
        task?.cancel()
        expiry?.cancel()
        task = nil
        expiry = nil
        groups = []
        pending = nil
        page = Page()
    }
    private func scheduleExpiry() {
        expiry?.cancel()
        guard let deadline = remote.expiresAt else { return }
        expiry = Task { [weak self] in
            let delay = deadline.timeIntervalSinceNow
            if delay > 0 {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            self.page.remote = DailyRemoteRecords(state: "expired")
        }
    }
}

// MARK: - Daily presentation (no derived scores or baseline estimates)

enum DailyFormatters {
    static func number(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return value.formatted(.number.locale(Locale(identifier: "zh_CN")).precision(.fractionLength(0...1)))
    }

    static func durationParts(_ minutes: Double) -> [(String, String)] {
        guard let total = Int(exactly: minutes.rounded()), total >= 0 else { return [("—", "")] }
        var parts = [(String(total / 60), "小时")]
        if total % 60 != 0 { parts.append((String(total % 60), "分")) }
        return parts
    }

    static func duration(_ minutes: Double) -> String {
        durationParts(minutes).map { $0.0 + $0.1 }.joined()
    }

    static func unit(_ raw: String?) -> String {
        switch raw {
        case "h": "小时"
        case "min": "分钟"
        case "count/day", "步": "步/天"
        case "h/day": "小时/天"
        case "min/day": "分/天"
        case "min/week": "分/周"
        case "bpm": "次/分"
        default: raw ?? ""
        }
    }

    static func summary(_ trends: [DailyTrend]) -> [(tone: DailyTone, count: Int)] {
        let counts = Dictionary(grouping: trends, by: \.tone)
        return [DailyTone.up, .steady, .down].compactMap { tone in
            counts[tone].map { (tone, $0.count) }
        }
    }
}

enum DailyTone: Hashable {
    case up, steady, down, neutral
}

extension DailyTrend {
    var tone: DailyTone {
        switch direction {
        case "accelerating", "improving": .up
        case "steady": .steady
        case "softening", "declining": .down
        default: .neutral
        }
    }

    // Only the old fixture encoded sleep duration as 分钟. Production min is sleep consistency.
    private var legacySleep: Bool { key == "sleep_rhythm" && unit == "分钟" }
    var isSteps: Bool { unit == "count/day" || unit == "步" }
    var displayUnit: String { legacySleep ? "小时" : DailyFormatters.unit(unit) }
    func amount(_ value: Double?) -> String {
        DailyFormatters.number(value.map {
            if legacySleep { return $0 / 60 }
            if isSteps { return $0.rounded() }
            return $0
        })
    }
    func activityStepReference(target: Double?) -> (label: String, value: Double)? {
        if let target, target > 0, target.isFinite {
            return ("目标 " + DailyFormatters.number(target.rounded()), target)
        }
        guard isSteps, let recent, recent > 0, recent.isFinite else { return nil }
        return ("30天均 " + DailyFormatters.number(recent.rounded()), recent)
    }
    // Both body composition modes use kg. Only the lean-mass comparison has a direction.
    var bodyMetric: String? {
        guard key == "body_composition" else { return nil }
        return direction == nil ? "体重" : "去脂体重"
    }
    var footer: String {
        guard let recent, let previous, recent.isFinite, previous.isFinite, !displayUnit.isEmpty else {
            return "近期 \(DailyFormatters.number(recent_days ?? 0)) 天 · 积累中"
        }
        let suffix = displayUnit == "小时" ? "h" : " " + displayUnit
        return "30天\(bodyMetric ?? "") \(amount(recent))←\(amount(previous))\(suffix)"
    }
    var comparisonWidths: (recent: Double, previous: Double)? {
        guard let r = recent, let p = previous, r.isFinite, p.isFinite, max(r, p) > 0 else { return nil }
        let scale = max(r, p)
        return (max(0, r) / scale, max(0, p) / scale)
    }
}

struct DailyGoalProgress {
    let ratio: Double
    var cut: Double? {
        ratio >= 1.05 ? min(0.88, max(0.64, 1 / min(ratio, 1.5))) : nil
    }
    init?(value: Double?, target: Double?) {
        guard let value, let target, value >= 0, target > 0, target.isFinite, (value / target).isFinite else { return nil }
        ratio = value / target
    }
}

struct DailyBaseline {
    let reference: String
    var caption = ""
    var position: Double?
    var tone: DailyTone = .neutral
    var calibrating = false
}

extension DailyFactor {
    private var reverse: Bool {
        ["resting_hr", "resting_heart_rate_bpm", "respiratory_rate", "respiratory_rate_bpm"].contains(key)
    }
    private var minutes: Bool { key == "sleep" && (unit == "分钟" || unit == "min") }
    var displayUnit: String { minutes ? "小时" : DailyFormatters.unit(unit) }
    var displayValue: Double? { value.map { minutes ? $0 / 60 : $0 } }
    var displayBaseline: Double? { baseline.map { minutes ? $0 / 60 : $0 } }
    var detailBand: String {
        if band == "favorable", reverse {
            guard let value, let baseline, value < baseline else { return "综合占优" }
            return "低于平时 · 状态占优"
        }
        return bandLabel
    }

    // Local sleep is supplied in hours. A missing resting rate must never be replaced by HRV here.
    func gauge(local: Double?) -> DailyBaseline? {
        guard let local, local.isFinite else { return nil }
        guard let band, let value = displayValue, value.isFinite, let base = displayBaseline, base.isFinite else {
            let coverage = days.flatMap { $0 < 7 ? " \(DailyFormatters.number($0))/7 天" : nil } ?? "中"
            return DailyBaseline(reference: "基线校准" + coverage, calibrating: true)
        }
        let reference = "平时 " + DailyFormatters.number(base) + (key == "sleep" ? "h" : "")
        let tolerance = key == "sleep" ? 0.15 : 1.0
        guard abs(local - value) <= tolerance + 1e-10 else {
            return DailyBaseline(reference: reference, caption: "待 Mac 更新")
        }
        let favorable = band == "favorable"
        let off = band == "slightly_off" || band == "notably_off"
        let delta = reverse ? base - value : value - base
        if favorable && delta < 0 || off && delta > 0 {
            if favorable { return DailyBaseline(reference: reference, caption: "综合占优", tone: .up) }
            if key == "sleep" { return DailyBaseline(reference: reference, caption: "效率偏低", tone: .down) }
            return DailyBaseline(reference: reference, caption: "综合评估")
        }
        if favorable {
            return DailyBaseline(reference: reference, caption: reverse ? "状态占优" : "高于基线",
                                 position: reverse ? 0.22 : 0.78, tone: .up)
        }
        if off {
            let mild = band == "slightly_off"
            return DailyBaseline(reference: reference, caption: mild ? "轻度偏离" : "偏离",
                                 position: reverse ? (mild ? 0.76 : 0.88) : (mild ? 0.24 : 0.12), tone: .down)
        }
        guard band == "typical" else { return nil }
        return DailyBaseline(reference: reference, caption: "基线内",
                             position: value == base ? 0.50 : (value < base ? 0.44 : 0.56), tone: .steady)
    }
}

extension DailyWorkoutAnalysis {
    var hasZones: Bool { zones?.contains(where: { $0 != nil }) == true }
    var hasLoad: Bool { load != nil || acwr != nil }

    var updateCaption: String {
        switch (hasZones, hasLoad) {
        case (true, true): "心率区间与负荷已更新"
        case (true, false): "心率区间已更新"
        case (false, true): "训练负荷已更新"
        case (false, false): "训练记录已关联"
        }
    }
}

struct DailyLocalPresentation {
    let records: DailyLocalRecords?
    let loading: Bool
    let failed: Bool

    // A cached Mac day can arrive before HealthKit. Only a completed group can confirm a missing value.
    func notice(_ group: HealthDataGroup) -> String? {
        if failed { return "读取未完成" }
        guard let records else { return loading ? "读取中…" : "读取未完成" }
        if records.failedGroups.contains(group) { return "读取未完成" }
        if records.restrictedGroups.contains(group) { return "受读取范围限制" }
        return nil
    }

    func value(_ group: HealthDataGroup, _ id: String) -> Double? {
        records?.metrics[group]?.first { $0.id == id }?.value
    }

    func weightSummary(day: String) -> String {
        if let notice = notice(.body) { return notice }
        guard let weight = value(.body, "body_mass_kg") else { return day + "未测" }
        return day + "体重 " + DailyFormatters.number(weight) + " kg"
    }
}
