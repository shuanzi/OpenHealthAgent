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
        domain = ChartSeries.yDomain(for: points)
        let interval = max(1, Int(ceil(Double(points.count) / 7)))
        var axisDates: [String] = []
        var missing: [DisplayChartPoint] = []
        var byDate = Dictionary<String, DisplayChartPoint>(minimumCapacity: points.count)
        for (index, point) in points.enumerated() {
            if index % interval == 0 || index == points.count - 1 { axisDates.append(point.localDate) }
            if point.metric.isMissing { missing.append(point) }
            byDate[point.localDate] = point
        }
        self.axisDates = axisDates
        self.missing = missing
        self.byDate = byDate
        summary = ChartSeries.summary(points)
    }
}

public enum ChartSeries {
    private typealias Row = (date: String, metric: TriStateMetricValue<Double>, low: Double?, high: Double?, count: Int?)

    public static func points(from wire: [TrendPoint]) -> [DisplayChartPoint] {
        build(wire.sorted { $0.localDate < $1.localDate }.lazy.map {
            ($0.localDate, $0.metric, $0.minValue, $0.maxValue, $0.sampleCount)
        })
    }

    public static func points(from days: [DailySummaryRow], metric: DailyChartMetric) -> [DisplayChartPoint] {
        build(days.sorted { $0.localDate < $1.localDate }.lazy.map {
            ($0.localDate, $0.value(for: metric), nil, nil, nil)
        })
    }

    private static func build(_ rows: some Sequence<Row>) -> [DisplayChartPoint] {
        var segment = 0
        var previous: Int?
        return rows.enumerated().map { index, row in
            let day = LocalDay.ordinal(row.date)
            let gap = index > 0 && (day == nil || day != previous.map { $0 + 1 })
            if row.metric.isMissing || gap { segment += 1 }
            let point = DisplayChartPoint(localDate: row.date, metric: row.metric, minValue: row.low,
                                          maxValue: row.high, sampleCount: row.count, lineSegment: segment)
            if row.metric.isMissing { segment += 1 }
            previous = day
            return point
        }
    }

    public static func yDomain(for points: [DisplayChartPoint]) -> ClosedRange<Double> {
        var minimum = 0.0
        var maximum = 0.0
        func include(_ bound: Double?) {
            guard let bound, bound.isFinite else { return }
            minimum = min(minimum, bound)
            maximum = max(maximum, bound)
        }
        for point in points {
            guard let value = point.metric.value else { continue }
            include(point.minValue)
            include(value)
            include(point.maxValue)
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
        let values = points.lazy.compactMap(\.metric.value)
        let range: String
        if let low = values.min(), let high = values.max() {
            range = "数值范围 \(low) 至 \(high)"
        } else {
            range = "暂无数值"
        }
        let zeroes = points.count(where: { $0.metric.isZero })
        let missing = points.count(where: { $0.metric.isMissing })
        return "\(points.first?.localDate ?? "—") 至 \(points.last?.localDate ?? "—")，\(points.count) 个日期，" +
            "\(sampleDescription)，\(range)，\(zeroes) 个实测零值，\(missing) 个缺项。缺项处折线断开。"
    }
}
