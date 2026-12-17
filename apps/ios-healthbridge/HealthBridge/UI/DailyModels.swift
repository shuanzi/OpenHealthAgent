import Foundation

/// An unpinned selection follows the device's current day, including after sleep or travel.
struct DailyDateSelection {
    private var pinned: DateComponents?

    mutating func choose(_ value: Date, now: Date = Date(), calendar: Calendar = .current) {
        pinned = calendar.isDate(value, inSameDayAs: now) ? nil : calendar.dateComponents([.year, .month, .day], from: value)
    }

    func date(now: Date = Date(), calendar: Calendar = .current) -> Date {
        let today = calendar.startOfDay(for: now)
        guard let pinned, let date = calendar.date(from: pinned),
              let first = calendar.date(byAdding: .day, value: -59, to: today) else { return today }
        return max(first, min(date, today))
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

@MainActor
final class DailyViewModel: ObservableObject {
    @Published private(set) var local: DailyLocalRecords?
    @Published private(set) var remote = DailyRemoteRecords()
    @Published private(set) var loading = false
    @Published private(set) var localFailed = false
    private(set) var groups: Set<HealthDataGroup> = []
    private var generation = UUID()
    private var task: Task<Void, Never>?
    private var expiry: Task<Void, Never>?

    func load(model: AppModel, date: Date, hideScores: Bool, network: Bool = true) {
        task?.cancel()
        generation = UUID()
        let token = generation
        let key = DailyHealthDates.key(date)
        let sameRequest = groups == model.selectedGroups && local.map { DailyHealthDates.key($0.date) == key } == true
        groups = model.selectedGroups
        if !sameRequest { local = nil; remote = DailyRemoteRecords() }
        loading = true
        localFailed = false
        task = Task { [weak self] in
            async let local = model.readDailyLocal(date: date)
            async let cached = model.readDailyRemote(date: key, hideScores: hideScores, refresh: false)
            let saved = await cached
            guard !Task.isCancelled, let self, token == self.generation else { return }
            self.remote = saved
            self.scheduleExpiry()
            do {
                let records = try await local
                guard !Task.isCancelled, token == self.generation else { return }
                self.local = records
            } catch is CancellationError { return }
            catch { self.localFailed = true }
            self.loading = false
            if network {
                let received = await model.readDailyRemote(date: key, hideScores: hideScores, refresh: true)
                guard !Task.isCancelled, token == self.generation else { return }
                self.remote = received
                self.scheduleExpiry()
            }
        }
    }
    func conceal() {
        generation = UUID()
        task?.cancel()
        expiry?.cancel()
        task = nil
        expiry = nil
        groups = []
        local = nil
        remote = DailyRemoteRecords()
        loading = false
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
            self.remote = DailyRemoteRecords(state: "expired")
        }
    }
}
