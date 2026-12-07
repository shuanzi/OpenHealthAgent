import Foundation

public struct WeeklyReviewAnchor: Equatable, Hashable, Sendable {
    public let weekId: String
    public let isoYear: Int
    public let isoWeek: Int
    public let startDate: String
    public let endDate: String

    public static func parse(from record: AgentRecord) -> Self? {
        guard record.recordType == .monitoringRecord else { return nil }
        let parts = record.recordKey.split(separator: "_", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "weekly", parts[1] == "review",
              parts[2].count == 4, parts[3].count == 3, parts[3].first == "W" else { return nil }
        return parse(weekId: "\(parts[2])-\(parts[3])")
    }

    public static func parse(weekId: String) -> Self? {
        let bytes = Array(weekId.utf8)
        guard bytes.count == 8, bytes[4] == 45, bytes[5] == 87,
              [0, 1, 2, 3, 6, 7].allSatisfy({ (48...57).contains(bytes[$0]) }),
              let year = Int(weekId.prefix(4)), year >= 1,
              let week = Int(weekId.suffix(2)), (1...53).contains(week) else { return nil }
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let monday = calendar.date(from: DateComponents(weekday: 2, weekOfYear: week, yearForWeekOfYear: year)),
              calendar.component(.yearForWeekOfYear, from: monday) == year,
              calendar.component(.weekOfYear, from: monday) == week,
              let sunday = calendar.date(byAdding: .day, value: 6, to: monday),
              let firstDay = calendar.date(from: DateComponents(year: 1, month: 1, day: 1)),
              (calendar.dateComponents([.day], from: firstDay, to: monday).day ?? 0) + 1 > 119 else { return nil }
        return Self(weekId: weekId, isoYear: year, isoWeek: week,
                    startDate: dateString(monday, calendar), endDate: dateString(sunday, calendar))
    }

    private static func dateString(_ date: Date, _ calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }
}

public enum WeeklyBaselineStatus: String, Decodable, Equatable, Sendable {
    case ready, insufficientData = "insufficient_data", hidden
}
public enum WeeklyPointState: String, Decodable, Equatable, Sendable {
    case positive, naturalZero = "natural_zero", missing
}
public enum WeeklyDenominatorUnit: String, Decodable, Equatable, Sendable { case days, nights }

public struct WeeklyReviewTrendsResponse: Decodable, Equatable, Sendable {
    public let memberId: String
    public let reviewWeekId: String
    public let timezone: String
    public let asOfDate: String
    public let hideScoresMode: Bool
    public let period: WeeklyReviewPeriod
    public let weeks: [WeeklyReviewWeek]
    public let metrics: [WeeklyReviewMetric]
    public let dataNote: String
}
public struct WeeklyReviewPeriod: Decodable, Equatable, Sendable {
    public let weekId: String
    public let startDate: String
    public let endDate: String
    public let periodDays: Int
    public let elapsedDays: Int
    public let isPartial: Bool
}
public struct WeeklyReviewWeek: Decodable, Equatable, Sendable {
    public let weekId: String
    public let startDate: String
    public let endDate: String
    public let periodDays: Int
    public let elapsedDays: Int
    public let isReportWeek: Bool
    public let isPartial: Bool
}
public struct WeeklyReviewMetric: Decodable, Equatable, Sendable {
    public let metricType: String
    public let label: String
    public let unit: String
    public let aggregation: String
    public let denominatorUnit: WeeklyDenominatorUnit
    public let baseline4W: WeeklyReviewBaseline
    public let points: [WeeklyReviewPoint]
}
public struct WeeklyReviewBaseline: Decodable, Equatable, Sendable {
    public let status: WeeklyBaselineStatus
    public let value: Double?
    public let observedDays: Int
    public let windowStart: String
    public let windowEnd: String
    public let includesPreviousWeek: Bool
    public let minObservedDays: Int
}
public struct WeeklyReviewPoint: Decodable, Equatable, Sendable {
    public let weekId: String
    public let startDate: String
    public let endDate: String
    public let value: Double?
    public let state: WeeklyPointState
    public let observedDays: Int
    public let elapsedDays: Int
    public let isReportWeek: Bool
    public let isPartial: Bool
}

public struct WeeklyBaselinePresentation: Equatable, Sendable {
    public let status: WeeklyBaselineStatus
    public let value: Double?
    public let observedDays: Int
    public let windowStart: String
    public let windowEnd: String
}
public struct WeeklyChartPointPresentation: Identifiable, Equatable, Sendable {
    public var id: String { weekId }
    public let weekId: String
    public let shortWeekLabel: String
    public let startDate: String
    public let endDate: String
    public let shortDateRange: String
    public let value: Double?
    public let state: WeeklyPointState
    public let observedDays: Int
    public let elapsedDays: Int
    public let isReportWeek: Bool
    public let isPartial: Bool
    public let lineSegment: Int
}
public struct WeeklyMetricTilePresentation: Identifiable, Equatable, Sendable {
    public var id: String { metricType }
    public let metricType: String
    public let displayLabel: String
    public let displayUnit: String
    public let denominatorUnit: WeeklyDenominatorUnit
    public let baseline: WeeklyBaselinePresentation
    public let points: [WeeklyChartPointPresentation]
    public let pointByWeekId: [String: WeeklyChartPointPresentation]
    public let reportWeekPoint: WeeklyChartPointPresentation
    public let yDomain: ClosedRange<Double>
    public let xAxisWeekIds: [String]
    public let validWeekCount: Int
    public let accessibilitySummary: String

    public var denominatorLabel: String { denominatorUnit == .nights ? "晚" : "天" }
    public func formattedValue(_ value: Double) -> String {
        value.formatted(.number.locale(Locale(identifier: "zh_CN")).precision(.fractionLength(metricType == "steps" ? 0...0 : 0...1)))
    }
    public func readout(_ point: WeeklyChartPointPresentation) -> String {
        let average = denominatorUnit == .nights ? "夜均" : "日均"
        let value = point.value.map { "\(average) \(formattedValue($0)) \(displayUnit)\(point.state == .naturalZero ? "，实测为零" : "")" } ?? "缺测"
        let partial = point.isPartial ? "，进行中" : ""
        return "\(point.weekId)\(partial)，\(value)，有效 \(point.observedDays) 之 \(point.elapsedDays) \(denominatorLabel)"
    }
}
public struct WeeklyTrendCardPresentation: Equatable, Sendable {
    public let reviewWeekId: String
    public let firstWeekId: String
    public let asOfDate: String
    public let shortAsOfDate: String
    public let hideScoresMode: Bool
    public let isPartialReportWeek: Bool
    public let reportWeekElapsedDays: Int
    public let tiles: [WeeklyMetricTilePresentation]
    public let allMetricsMissing: Bool
    public let dataNote: String

    public static let defaultDataNote = "缺测日不计为零；睡眠重叠区间按并集合并，活动与训练沿用本机入库记录口径。"

    /// Contract validation prevents mismatched/duplicate week identities reaching Charts.
    /// A failure is local to the trend card; archive reading and global phase remain available.
    public init(response: WeeklyReviewTrendsResponse) throws {
        let ids = response.weeks.map(\.weekId)
        guard ids.count == 12, Set(ids).count == ids.count,
              ids.last == response.reviewWeekId, response.period.weekId == response.reviewWeekId,
              WeeklyReviewAnchor.parse(weekId: response.reviewWeekId) != nil,
              !response.metrics.isEmpty,
              Set(response.metrics.map(\.metricType)).count == response.metrics.count else { throw DesktopError.invalidResponse }
        var tiles: [WeeklyMetricTilePresentation] = []
        for metric in response.metrics {
            guard metric.points.map(\.weekId) == ids,
                  metric.points.allSatisfy({ point in
                      (1...7).contains(point.elapsedDays) && (0...point.elapsedDays).contains(point.observedDays)
                          && (point.value?.isFinite ?? true)
                          && (point.state == .missing ? point.value == nil && point.observedDays == 0 : point.value != nil && point.observedDays > 0)
                  }) else { throw DesktopError.invalidResponse }
            let label: String
            let unit: String
            switch metric.metricType {
            case "steps": (label, unit) = ("步数", "步")
            case "exercise_minutes": (label, unit) = ("锻炼时长", "分钟")
            case "sleep_duration_h": (label, unit) = ("实际睡眠", "小时")
            case "resting_heart_rate_bpm": (label, unit) = ("静息心率", "次/分")
            case "night_hrv_ms": (label, unit) = ("夜间 HRV", "毫秒")
            default: (label, unit) = (metric.label, metric.unit)
            }
            // Never derive a hidden baseline, including for the chart's domain.
            let visibleBaseline = !response.hideScoresMode && metric.baseline4W.status == .ready
            let baseline = WeeklyBaselinePresentation(status: metric.baseline4W.status,
                value: visibleBaseline ? metric.baseline4W.value : nil,
                observedDays: metric.baseline4W.observedDays,
                windowStart: metric.baseline4W.windowStart, windowEnd: metric.baseline4W.windowEnd)
            var segment = 0
            let points = metric.points.map { point in
                if point.state == .missing { segment += 1 }
                return WeeklyChartPointPresentation(weekId: point.weekId,
                    shortWeekLabel: String(point.weekId.suffix(3)) + (point.isPartial ? "*" : ""),
                    startDate: point.startDate, endDate: point.endDate,
                    shortDateRange: "\(point.startDate.suffix(5)) – \(point.endDate.suffix(5))",
                    value: point.value, state: point.state, observedDays: point.observedDays,
                    elapsedDays: point.elapsedDays, isReportWeek: point.isReportWeek,
                    isPartial: point.isPartial, lineSegment: segment)
            }
            let report = points[11]
            let valid = points.filter { $0.observedDays > 0 }.count
            let domain = Self.domain(metric: metric.metricType, points: points, baseline: baseline.value)
            let summary = Self.summary(label: label, unit: unit, metric: metric, points: points,
                                       baseline: baseline, response: response)
            tiles.append(WeeklyMetricTilePresentation(metricType: metric.metricType, displayLabel: label,
                displayUnit: unit, denominatorUnit: metric.denominatorUnit, baseline: baseline,
                points: points, pointByWeekId: Dictionary(uniqueKeysWithValues: points.map { ($0.weekId, $0) }),
                reportWeekPoint: report, yDomain: domain, xAxisWeekIds: [0, 4, 8, 11].map { ids[$0] },
                validWeekCount: valid, accessibilitySummary: summary))
        }
        reviewWeekId = response.reviewWeekId; firstWeekId = ids[0]
        asOfDate = response.asOfDate; shortAsOfDate = String(response.asOfDate.suffix(5))
        hideScoresMode = response.hideScoresMode; isPartialReportWeek = response.period.isPartial
        reportWeekElapsedDays = response.period.elapsedDays
        self.tiles = tiles; allMetricsMissing = tiles.allSatisfy { $0.validWeekCount == 0 }
        dataNote = response.dataNote.isEmpty ? Self.defaultDataNote : response.dataNote
    }

    static func domain(metric: String, points: [WeeklyChartPointPresentation], baseline: Double?) -> ClosedRange<Double> {
        var values = points.compactMap(\.value)
        if let baseline, baseline.isFinite { values.append(baseline) }
        guard var low = values.min(), var high = values.max() else { return 0...1 }
        if metric == "steps" || metric == "exercise_minutes" { return 0...max(1, high * 1.18) }
        if points.contains(where: { $0.state == .naturalZero }) { low = min(0, low); high = max(0, high) }
        let minSpan: Double
        switch metric {
        case "sleep_duration_h": minSpan = 1.5
        case "resting_heart_rate_bpm": minSpan = 8
        case "night_hrv_ms": minSpan = 12
        default: minSpan = max(1, high * 0.15)
        }
        let pad = 0.18 * max(high - low, minSpan)
        let lower = max(0, low - pad)
        return lower...max(lower + minSpan, high + pad)
    }

    private static func summary(label: String, unit: String, metric: WeeklyReviewMetric,
                                points: [WeeklyChartPointPresentation], baseline: WeeklyBaselinePresentation,
                                response: WeeklyReviewTrendsResponse) -> String {
        let denom = metric.denominatorUnit == .nights ? "晚" : "天"
        func number(_ value: Double) -> String {
            value.formatted(.number.locale(Locale(identifier: "zh_CN")).precision(.fractionLength(metric.metricType == "steps" ? 0...0 : 0...1)))
        }
        let report = points[11]
        let average = metric.denominatorUnit == .nights ? "夜均" : "日均"
        let reportValue = report.value.map { "\(average) \(number($0)) \(unit)" } ?? "缺测"
        var text = "\(label)，近 12 周客观趋势，\(points[0].weekId) 至 \(response.reviewWeekId)。本报告周 \(report.weekId) \(reportValue)，有效 \(report.observedDays) 之 \(report.elapsedDays) \(denom)。"
        if report.isPartial { text += "本报告周进行中，截至 \(response.asOfDate) 已过 \(report.elapsedDays) 天。" }
        if response.hideScoresMode || baseline.status == .hidden { text += "隐藏分数模式已开启，仅展示客观周均。" }
        else if let value = baseline.value { text += "前 4 周个人基线 \(number(value)) \(unit)，有效 \(baseline.observedDays) \(denom)。" }
        else { text += "基线积累中，有效 \(baseline.observedDays) 之 7 \(denom)。" }
        let values = points.compactMap(\.value)
        text += "12 周内有效 \(values.count) 周，"
        if let low = values.min(), let high = values.max() { text += "范围 \(number(low)) 至 \(number(high)) \(unit)，" }
        text += "\(points.filter { $0.state == .naturalZero }.count) 周实测为零，\(points.filter { $0.state == .missing }.count) 周缺测，缺测处折线断开。"
        return text
    }
}

public enum WeeklyTrendLoadState: Equatable, Sendable {
    case idle, loading(weekId: String), loaded(WeeklyTrendCardPresentation), unavailable, failed(message: String)
}
