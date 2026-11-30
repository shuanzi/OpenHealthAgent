import Foundation

public struct DisplayChartPoint: Identifiable, Equatable, Sendable {
    public var id: String { localDate }
    public let localDate: String
    public let metric: TriStateMetricValue<Double>
    public let minValue: Double?, maxValue: Double?
    public let sampleCount: Int?
    public let lineSegment: Int
}

public enum ChartSeries {
    public static func points(from wire: [TrendPoint]) -> [DisplayChartPoint] {
        build(wire.sorted { $0.localDate < $1.localDate }.map { ($0.localDate, $0.metric, $0.minValue, $0.maxValue, $0.sampleCount) })
    }
    public static func points(from days: [DailySummaryRow], metric: DailyChartMetric) -> [DisplayChartPoint] {
        build(days.sorted { $0.localDate < $1.localDate }.map { ($0.localDate, $0.value(for: metric), nil, nil, nil) })
    }
    private static func build(_ rows: [(String, TriStateMetricValue<Double>, Double?, Double?, Int?)]) -> [DisplayChartPoint] {
        var segment = 0
        var previousDate: String?
        return rows.map { row in
            if row.1.isMissing || previousDate.map({ LocalDay.distance($0, row.0) != 1 }) == true { segment += 1 }
            let point = DisplayChartPoint(localDate: row.0, metric: row.1, minValue: row.2, maxValue: row.3, sampleCount: row.4, lineSegment: segment)
            if row.1.isMissing { segment += 1 }
            previousDate = row.0
            return point
        }
    }
    public static func summary(_ points: [DisplayChartPoint]) -> String {
        let sampleDescription = points.allSatisfy { $0.sampleCount != nil }
            ? "\(points.reduce(0) { $0 + ($1.sampleCount ?? 0) }) 条样本"
            : "样本数量未提供"
        let values = points.compactMap(\.metric.value)
        let range = values.isEmpty ? "暂无数值" : "数值范围 \(values.min()!) 至 \(values.max()!)"
        return "\(points.first?.localDate ?? "—") 至 \(points.last?.localDate ?? "—")，\(points.count) 个日期，\(sampleDescription)，\(range)，\(points.filter { $0.metric.isZero }.count) 个实测零值，\(points.filter { $0.metric.isMissing }.count) 个缺项。缺项处折线断开。"
    }
}

public enum LocalDay {
    private static var formatter: DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }
    public static func string(_ date: Date = Date()) -> String {
        let local = DateFormatter(); local.calendar = Calendar(identifier: .gregorian)
        local.locale = Locale(identifier: "en_US_POSIX"); local.dateFormat = "yyyy-MM-dd"
        return local.string(from: date)
    }
    public static func adding(_ days: Int, to day: String) -> String {
        guard let date = formatter.date(from: day) else { return day }
        return formatter.string(from: date.addingTimeInterval(Double(days) * 86400))
    }
    public static func isValid(_ day: String) -> Bool {
        guard day.range(of: "^[0-9]{4}-[0-9]{2}-[0-9]{2}$", options: .regularExpression) != nil else { return false }
        let dateFormatter = formatter
        dateFormatter.isLenient = false
        guard let date = dateFormatter.date(from: day) else { return false }
        return dateFormatter.string(from: date) == day
    }
    public static func distance(_ from: String, _ to: String) -> Int? {
        guard let a = formatter.date(from: from), let b = formatter.date(from: to) else { return nil }
        return Int(b.timeIntervalSince(a) / 86400)
    }
}
