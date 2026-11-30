import SwiftUI
import Charts
import OpenHealthMacCore

struct HatchSlot: View {
    @Environment(\.palette) private var style
    var doubleHatch = false
    var body: some View {
        Canvas { context, size in
            var path = Path()
            for offset in stride(from: -size.height, through: size.width + size.height, by: 7) {
                path.move(to: CGPoint(x: offset, y: size.height))
                path.addLine(to: CGPoint(x: offset + size.height, y: 0))
                if doubleHatch {
                    path.move(to: CGPoint(x: offset, y: 0))
                    path.addLine(to: CGPoint(x: offset + size.height, y: size.height))
                }
            }
            context.stroke(path, with: .color(style.tertiary.opacity(0.5)), lineWidth: style.highContrast ? 1.5 : 0.7)
        }.background(style.surface.opacity(0.7)).clipShape(RoundedRectangle(cornerRadius: 3))
            .overlay(RoundedRectangle(cornerRadius: 3).stroke(style.tertiary, style: StrokeStyle(lineWidth: style.borderWidth, dash: [3, 3])))
    }
}

struct TriStateChart: View {
    @Environment(\.palette) private var style
    let points: [DisplayChartPoint]
    var kind: ChartKind = .bar
    let unit: String
    @Binding var selectedDate: String?
    @State private var hoverDate: String?
    private var ceiling: Double { max(1, points.compactMap { $0.maxValue ?? $0.metric.value }.max() ?? 1) * 1.15 }
    private var axisDates: [String] {
        let interval = max(1, Int(ceil(Double(points.count) / 7)))
        return points.enumerated().filter { $0.offset % interval == 0 || $0.offset == points.count - 1 }.map { $0.element.localDate }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TriStateLegend(); Spacer()
                if let selected = points.first(where: { $0.localDate == (hoverDate ?? selectedDate) }) {
                    Text("\(selected.localDate) · \(selected.metric.value.map { formatNumber($0) + " " + unit } ?? "暂无数据")\(selected.metric.isZero ? " · 已采集，实测为 0" : "")")
                        .font(.caption).foregroundStyle(style.volt).padding(7).background(.black, in: RoundedRectangle(cornerRadius: 6))
                }
            }.frame(minHeight: 30)
            if points.isEmpty {
                Text("所选范围暂无数据").foregroundStyle(style.tertiary).frame(maxWidth: .infinity, minHeight: 210)
            } else {
                Chart(points) { point in
                    if let value = point.metric.value {
                        if point.metric.isZero {
                            PointMark(x: .value("日期", point.localDate), y: .value(unit, 0))
                                .symbol { Rectangle().fill(style.ink).frame(width: 14, height: 3) }
                            PointMark(x: .value("日期", point.localDate), y: .value(unit, 0))
                                .symbol { Circle().fill(style.canvas).overlay(Circle().stroke(style.ink, lineWidth: 2)).frame(width: 9, height: 9) }
                        } else if kind == .bar {
                            BarMark(x: .value("日期", point.localDate), y: .value(unit, value), width: .ratio(0.52)).foregroundStyle(style.ink)
                        }
                        if kind == .line {
                            LineMark(x: .value("日期", point.localDate), y: .value(unit, value), series: .value("连续数据段", point.lineSegment))
                                .foregroundStyle(style.ink).lineStyle(StrokeStyle(lineWidth: 1.8))
                            if !point.metric.isZero { PointMark(x: .value("日期", point.localDate), y: .value(unit, value)).foregroundStyle(style.ink).symbolSize(26) }
                        }
                        if kind == .range {
                            if let low = point.minValue, let high = point.maxValue {
                                RuleMark(x: .value("日期", point.localDate), yStart: .value("最低", low), yEnd: .value("最高", high))
                                    .foregroundStyle(style.ink).lineStyle(StrokeStyle(lineWidth: 3))
                            }
                            if !point.metric.isZero { PointMark(x: .value("日期", point.localDate), y: .value(unit, value)).foregroundStyle(style.ink).symbolSize(30) }
                        }
                    } else {
                        // Establish the categorical X slot without creating a numeric zero mark.
                        RuleMark(x: .value("缺项日期", point.localDate)).foregroundStyle(.clear)
                    }
                }
                .chartYScale(domain: 0...ceiling)
                .chartXAxis {
                    AxisMarks(values: axisDates) { axis in
                        AxisValueLabel { if let date = axis.as(String.self) { Text(String(date.suffix(5))).font(.caption2).monospacedDigit().fixedSize() } }
                    }
                }
                .chartYAxis { AxisMarks(position: .leading) { _ in AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(style.line); AxisValueLabel().foregroundStyle(style.secondary) } }
                .chartOverlay { proxy in
                    GeometryReader { geometry in
                        if let anchor = proxy.plotFrame {
                            let plot = geometry[anchor]
                            ForEach(points.filter { $0.metric.isMissing }) { point in
                                if let x = proxy.position(forX: point.localDate) {
                                    HatchSlot().frame(width: min(32, plot.width / CGFloat(max(1, points.count)) * 0.55), height: max(24, plot.height * 0.3))
                                        .position(x: plot.minX + x, y: plot.maxY - max(24, plot.height * 0.3) / 2)
                                        .allowsHitTesting(false)
                                }
                            }
                            if let date = hoverDate ?? selectedDate, let x = proxy.position(forX: date) {
                                Rectangle().fill(style.volt).frame(width: 2, height: plot.height)
                                    .overlay(Rectangle().stroke(.black, lineWidth: 0.5))
                                    .position(x: plot.minX + x, y: plot.midY).allowsHitTesting(false)
                            }
                            Rectangle().fill(.clear).contentShape(Rectangle()).frame(width: plot.width, height: plot.height)
                                .position(x: plot.midX, y: plot.midY)
                                .onContinuousHover { phase in
                                    switch phase {
                                    case .active(let location): hoverDate = proxy.value(atX: location.x, as: String.self)
                                    case .ended: hoverDate = nil
                                    }
                                }
                                .gesture(SpatialTapGesture().onEnded { value in
                                    selectedDate = proxy.value(atX: value.location.x, as: String.self)
                                })
                        }
                    }
                }.frame(height: 220)
                    .accessibilityElement(children: .ignore).accessibilityLabel(ChartSeries.summary(points))
            }
        }.monospacedDigit()
    }
}
