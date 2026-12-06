import Foundation

public struct DisplayChartPoint: Identifiable, Equatable, Sendable {
    public var id: String { localDate }
    public let localDate: String
    public let metric: TriStateMetricValue<Double>
    public let minValue: Double?, maxValue: Double?
    public let sampleCount: Int?
    public let lineSegment: Int
}

public struct ChartPresentation: Equatable, Sendable {
    public let points: [DisplayChartPoint]
    public let missing: [DisplayChartPoint]
    public let domain: ClosedRange<Double>
    public let axisDates: [String]
    public let summary: String
    public let byDate: [String: DisplayChartPoint]

    public init(points: [DisplayChartPoint]) {
        self.points = points
        missing = points.filter { $0.metric.isMissing }
        domain = ChartSeries.yDomain(for: points)
        let interval = max(1, Int(ceil(Double(points.count) / 7)))
        axisDates = points.enumerated().filter { $0.offset % interval == 0 || $0.offset == points.count - 1 }.map { $0.element.localDate }
        summary = ChartSeries.summary(points)
        byDate = Dictionary(points.map { ($0.localDate, $0) }, uniquingKeysWith: { _, last in last })
    }
}

/// Formatters never escape the lock. Keys follow the current time zone after system changes.
final class DesktopDateFormats: @unchecked Sendable {
    static let shared = DesktopDateFormats()
    private let lock = NSLock()
    private var formatters: [String: DateFormatter] = [:]

    private func withFormatter<T>(timeZone: TimeZone, format: String, _ operation: (DateFormatter) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        let key = timeZone.identifier + ":" + format
        let snapshotZone = TimeZone(identifier: timeZone.identifier) ?? timeZone
        let formatter = formatters[key] ?? LocalDay.gregorianFormatter(timeZone: snapshotZone, format: format)
        formatters[key] = formatter
        return operation(formatter)
    }
    func string(_ date: Date, timeZone: TimeZone, format: String) -> String {
        withFormatter(timeZone: timeZone, format: format) { $0.string(from: date) }
    }
    func date(_ day: String) -> Date? {
        withFormatter(timeZone: TimeZone(secondsFromGMT: 0)!, format: "yyyy-MM-dd") {
            guard let date = $0.date(from: day), $0.string(from: date) == day else { return nil }
            return date
        }
    }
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
    public static func yDomain(for points: [DisplayChartPoint]) -> ClosedRange<Double> {
        var minimum = 0.0
        var maximum = 0.0
        for point in points {
            guard let value = point.metric.value else { continue }
            for bound in [point.minValue, value, point.maxValue].compactMap({ $0 }) where bound.isFinite {
                minimum = min(minimum, bound)
                maximum = max(maximum, bound)
            }
        }
        func padded(_ value: Double) -> Double {
            let result = value * 1.2
            return result.isFinite ? result : value
        }
        if minimum == 0 && maximum == 0 { return 0...1 }
        return padded(minimum)...padded(maximum)
    }

    public static func barWidth(plotWidth: Double, pointCount: Int) -> Double {
        min(36, plotWidth / Double(max(1, pointCount)) * 0.52)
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
    public static let earliest = "0001-01-01"
    private static let earliestDate = DesktopDateFormats.shared.date(earliest)!
    private static let latestDate = DesktopDateFormats.shared.date("9999-12-31")!

    static func gregorianFormatter(timeZone: TimeZone, format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        // Match the server's proleptic Gregorian dates throughout years 1...9999.
        formatter.gregorianStartDate = Date.distantPast.addingTimeInterval(-366 * 86_400)
        formatter.timeZone = timeZone
        formatter.dateFormat = format
        formatter.isLenient = false
        return formatter
    }

    public static func string(_ date: Date = Date()) -> String {
        DesktopDateFormats.shared.string(date, timeZone: .current, format: "yyyy-MM-dd")
    }

    public static func adding(_ days: Int, to day: String) -> String? {
        guard let date = utcMidnight(day) else { return nil }
        let result = date.addingTimeInterval(Double(days) * 86_400)
        guard (earliestDate...latestDate).contains(result) else { return nil }
        return DesktopDateFormats.shared.string(result, timeZone: TimeZone(secondsFromGMT: 0)!, format: "yyyy-MM-dd")
    }

    public static func isValid(_ day: String) -> Bool { utcMidnight(day) != nil }

    static func utcMidnight(_ day: String) -> Date? {
        guard day.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil,
              day >= earliest,
              let date = DesktopDateFormats.shared.date(day) else { return nil }
        return date
    }

    public static func distance(_ from: String, _ to: String) -> Int? {
        guard let a = utcMidnight(from), let b = utcMidnight(to) else { return nil }
        return Int(b.timeIntervalSince(a) / 86_400)
    }
}
