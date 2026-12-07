import SwiftUI
import Charts
import OpenHealthMacCore

struct WeeklyReviewTrendCard: View {
    @Environment(\.palette) private var style
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let anchor: WeeklyReviewAnchor
    let state: WeeklyTrendLoadState
    let compact: Bool
    let onRetry: () -> Void
    @State private var hoveredWeekId: String?
    @State private var selectedWeekId: String?
    private var activeWeekId: String? { hoveredWeekId ?? selectedWeekId }

    var body: some View {
        Group {
            switch state {
            case .idle, .loading: loading
            case .unavailable: notice("当前本机服务暂未提供 12 周趋势图", retry: false)
            case .failed(let message): notice("未能加载近 12 周趋势图（\(message)），下方正文可正常阅读", retry: true)
            case .loaded(let presentation): content(presentation)
            }
        }.monospacedDigit()
            .transaction { if reduceMotion { $0.animation = nil } }
    }

    private var loading: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(verbatim: "正在读取 \(anchor.weekId) 近 12 周客观趋势…").font(.caption).foregroundStyle(style.secondary)
            }
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(0..<(compact ? 2 : 4), id: \.self) { _ in
                    RoundedRectangle(cornerRadius: 10).fill(style.surface).frame(height: 68)
                }
            }.accessibilityHidden(true)
        }.frame(minHeight: 168)
    }

    private func notice(_ text: String, retry: Bool) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
            if retry { Button("重试趋势图", action: onRetry).controlSize(.small) }
        }.font(.caption).foregroundStyle(style.secondary).padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(style.surface, in: RoundedRectangle(cornerRadius: 8))
    }

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .topLeading), count: compact ? 1 : 2)
    }

    private func content(_ presentation: WeeklyTrendCardPresentation) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("近 12 周客观趋势").font(.headline).accessibilityAddTraits(.isHeader)
                    InfoButton(title: "12 周趋势与 4 周基线口径", text: infoText)
                    Spacer(minLength: 0)
                    Text(verbatim: "\(presentation.firstWeekId) – \(presentation.reviewWeekId)")
                        .font(.caption).foregroundStyle(style.secondary)
                }
                if presentation.isPartialReportWeek || presentation.hideScoresMode {
                    HStack(spacing: 6) {
                        if presentation.isPartialReportWeek {
                            StatusBadge(text: "进行中 · 已过 \(presentation.reportWeekElapsedDays)/7 天", tone: .info)
                        }
                        if presentation.hideScoresMode { StatusBadge(text: "Hide Scores · 仅客观周均", tone: .info) }
                    }
                }
            }
            HStack(alignment: .top, spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    legend(presentation, vertical: false)
                    legend(presentation, vertical: true)
                }
                Spacer(minLength: 0)
                // Reserve the readout's space so inspecting a week never moves the plots.
                let point = activeWeekId.flatMap { presentation.tiles.first?.pointByWeekId[$0] }
                    ?? presentation.tiles.first?.reportWeekPoint
                if let point {
                    HStack(spacing: 6) {
                        Text(verbatim: "\(point.weekId) · \(point.shortDateRange)\(point.isPartial ? " · 截至 \(presentation.shortAsOfDate)" : "")")
                            .font(.caption2.weight(.medium)).foregroundStyle(style.volt)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(.black, in: RoundedRectangle(cornerRadius: 6))
                        Button("返回本周") { selectedWeekId = nil }.buttonStyle(.plain)
                                .font(.caption2).foregroundStyle(style.secondary)
                                .opacity(selectedWeekId != nil && hoveredWeekId == nil ? 1 : 0)
                                .allowsHitTesting(selectedWeekId != nil && hoveredWeekId == nil)
                                .accessibilityHidden(selectedWeekId == nil || hoveredWeekId != nil)
                    }
                    .opacity(activeWeekId == nil ? 0 : 1).accessibilityHidden(activeWeekId == nil)
                }
            }.frame(minHeight: 28, alignment: .topLeading)
            if presentation.allMetricsMissing {
                VStack(alignment: .leading, spacing: 6) {
                    Text("该报告周及前 11 周暂无已入库客观观测").font(.callout)
                    Text("未读到样本记为缺测而非零值，下方归档正文仍可正常阅读。")
                        .font(.caption).foregroundStyle(style.secondary)
                }.padding(12).frame(maxWidth: .infinity, minHeight: 92, alignment: .leading)
                    .background(style.surface, in: RoundedRectangle(cornerRadius: 10))
            } else {
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(presentation.tiles) { tile in
                        WeeklyMetricTile(tile: tile, hideScores: presentation.hideScoresMode,
                                         hoveredWeekId: $hoveredWeekId, selectedWeekId: $selectedWeekId)
                    }
                }
            }
            Text(verbatim: presentation.dataNote).font(.caption).foregroundStyle(style.secondary)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }

    private func legend(_ presentation: WeeklyTrendCardPresentation, vertical: Bool) -> some View {
        let showsBaseline = !presentation.hideScoresMode && presentation.tiles.contains { $0.baseline.status != .hidden }
        return Group {
            if vertical {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 12) {
                        Text("— 客观周均")
                        if showsBaseline { Text("--- 前 4 周基线") }
                    }
                    HStack(spacing: 12) { Text("○ 实测为 0"); Text("▨ 缺测周"); Text("▊ 本报告周") }
                }
            } else {
                HStack(spacing: 12) {
                    Text("— 客观周均")
                    if showsBaseline { Text("--- 前 4 周基线") }
                    Text("○ 实测为 0"); Text("▨ 缺测周"); Text("▊ 本报告周")
                }
            }
        }.font(.caption2).foregroundStyle(style.secondary)
    }

    private var infoText: String {
        "展示以本报告周（\(anchor.weekId)）为终点的连续 12 个 ISO 自然周客观均值。\n\n• 周均与前 4 周个人基线（W-4 至 W-1）均按有效观测日/夜等权平均，缺测日不计为 0。\n• 前 4 周累计有效观测满 7 天/晚才绘制基线虚线。\n• 睡眠仅统计含真实睡眠分期的有效夜；活动与训练沿用本机已入库记录口径。"
    }
}

private struct WeeklyMetricTile: View {
    @Environment(\.palette) private var style
    let tile: WeeklyMetricTilePresentation
    let hideScores: Bool
    @Binding var hoveredWeekId: String?
    @Binding var selectedWeekId: String?
    private var activeWeekId: String? { hoveredWeekId ?? selectedWeekId }
    private var focusPoint: WeeklyChartPointPresentation {
        activeWeekId.flatMap { tile.pointByWeekId[$0] } ?? tile.reportWeekPoint
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: tile.displayLabel).font(.subheadline.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 4)
                Text(verbatim: valueText).font(.callout.weight(.semibold))
                    .foregroundStyle(focusPoint.state == .missing ? style.tertiary : style.ink)
            }
            Text(verbatim: subtitle).font(.caption2).foregroundStyle(style.secondary)
                .lineLimit(1).minimumScaleFactor(0.9)
            if tile.validWeekCount == 0 {
                Text(verbatim: "近 12 周暂无已入库\(tile.displayLabel)记录")
                    .font(.caption).foregroundStyle(style.tertiary)
                    .frame(maxWidth: .infinity, minHeight: 86)
            } else {
                chart.frame(height: 86)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(verbatim: tile.accessibilitySummary))
                    .accessibilityValue(Text(verbatim: tile.readout(focusPoint)))
                    .accessibilityAdjustableAction { direction in
                        switch direction { case .increment: step(1); case .decrement: step(-1); @unknown default: break }
                    }
                    .focusable()
                    .onMoveCommand { direction in
                        switch direction { case .right, .up: step(1); case .left, .down: step(-1); default: break }
                    }
            }
        }.foregroundStyle(style.ink).padding(12)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(style.surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(style.line, lineWidth: style.borderWidth))
    }

    private var valueText: String {
        guard let value = focusPoint.value else { return "暂无数据" }
        return "\(tile.formattedValue(value)) \(tile.displayUnit)\(focusPoint.state == .naturalZero ? " ○" : "")"
    }
    private var subtitle: String {
        let point = focusPoint
        let denom = tile.denominatorLabel
        let prefix = point.isReportWeek ? "本周" : point.shortWeekLabel
        let coverage = "\(prefix)有效 \(point.observedDays)/\(point.elapsedDays) \(denom)\(point.isPartial ? "（未完周）" : "")"
        let comparison: String
        if hideScores || tile.baseline.status == .hidden { comparison = "12 周有效 \(tile.validWeekCount)/12 周" }
        else if tile.baseline.status == .ready, let value = tile.baseline.value {
            comparison = "基线 \(tile.formattedValue(value))（\(tile.baseline.observedDays)\(denom)）"
        } else { comparison = "基线积累中（\(tile.baseline.observedDays)/7\(denom)）" }
        return coverage + " · " + comparison
    }

    private func step(_ delta: Int) {
        let index = tile.points.firstIndex { $0.weekId == activeWeekId } ?? tile.points.count - 1
        hoveredWeekId = nil
        selectedWeekId = tile.points[min(max(0, index + delta), tile.points.count - 1)].weekId
    }

    private var chart: some View {
        Chart {
            ForEach(tile.points) { point in
                if point.state == .missing { RuleMark(x: .value("缺项周", point.weekId)).foregroundStyle(.clear) }
            }
            if !hideScores, tile.baseline.status == .ready, let value = tile.baseline.value {
                RuleMark(y: .value("前 4 周基线", value)).foregroundStyle(style.secondary)
                    .lineStyle(StrokeStyle(lineWidth: style.highContrast ? 1.5 : 1.1, dash: [4, 3]))
            }
            ForEach(tile.points) { point in
                if point.state != .missing, let value = point.value {
                    LineMark(x: .value("周", point.weekId), y: .value(tile.displayUnit, value),
                             series: .value("连续周段", point.lineSegment))
                        .foregroundStyle(style.ink)
                        .lineStyle(StrokeStyle(lineWidth: style.highContrast ? 2.2 : 1.75, lineCap: .round, lineJoin: .round))
                    PointMark(x: .value("周", point.weekId), y: .value(tile.displayUnit, value))
                        .symbol { pointSymbol(point) }
                }
            }
        }
        .chartXScale(domain: tile.points.map(\.weekId))
        .chartYScale(domain: tile.yDomain)
        .chartLegend(.hidden)
        .chartXAxis {
            AxisMarks(values: tile.xAxisWeekIds) { axis in
                AxisValueLabel {
                    if let id = axis.as(String.self), tile.xAxisWeekIds.contains(id), let point = tile.pointByWeekId[id] {
                        Text(verbatim: point.shortWeekLabel).font(.caption2).monospacedDigit()
                            .foregroundStyle(point.isReportWeek ? style.ink : style.secondary)
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { axis in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(style.chartGrid)
                AxisValueLabel {
                    if let value = axis.as(Double.self) {
                        Text(verbatim: value.formatted(.number.precision(.significantDigits(1...3))))
                            .font(.caption2).monospacedDigit().foregroundStyle(style.secondary)
                            .frame(width: 44, alignment: .trailing)
                    }
                }
            }
        }
        .chartBackground { proxy in
            GeometryReader { geometry in
                if let anchor = proxy.plotFrame {
                    let plot = geometry[anchor]
                    if let x = proxy.position(forX: tile.reportWeekPoint.weekId) {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(style.ink.opacity(style.dark ? (style.highContrast ? 0.16 : 0.10) : (style.highContrast ? 0.11 : 0.055)))
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(style.highContrast ? style.line : .clear, lineWidth: 1))
                            .frame(width: plot.width / 12 * 0.84, height: plot.height)
                            .position(x: plot.minX + x, y: plot.midY).allowsHitTesting(false)
                    }
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                if let anchor = proxy.plotFrame {
                    let plot = geometry[anchor]
                    ForEach(tile.points.filter { $0.state == .missing }) { point in
                        if let x = proxy.position(forX: point.weekId) {
                            HatchSlot().frame(width: min(16, plot.width / 12 * 0.56), height: 16)
                                .position(x: plot.minX + x, y: plot.maxY - 8).allowsHitTesting(false)
                        }
                    }
                    if let activeWeekId, let x = proxy.position(forX: activeWeekId) {
                        Rectangle().fill(style.ink.opacity(style.dark ? 0.65 : 0.50))
                            .frame(width: 1.5, height: plot.height)
                            .position(x: plot.minX + x, y: plot.midY).allowsHitTesting(false)
                    }
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .frame(width: plot.width, height: plot.height)
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let location): hoveredWeekId = proxy.value(atX: location.x, as: String.self)
                            case .ended: hoveredWeekId = nil
                            }
                        }
                        .gesture(SpatialTapGesture().onEnded { value in
                            let hit = proxy.value(atX: value.location.x, as: String.self)
                            selectedWeekId = selectedWeekId == hit ? nil : hit
                        })
                        .position(x: plot.midX, y: plot.midY)
                }
            }
        }
    }

    @ViewBuilder private func pointSymbol(_ point: WeeklyChartPointPresentation) -> some View {
        if point.state == .naturalZero {
            Circle().fill(style.surface).overlay(Circle().stroke(style.ink, lineWidth: 1.8)).frame(width: 7.5, height: 7.5)
        } else if point.isReportWeek && point.isPartial {
            Circle().fill(style.surface).overlay(Circle().stroke(style.ink, lineWidth: 1.8))
                .overlay(Circle().fill(style.ink).frame(width: 3, height: 3)).frame(width: 8.5, height: 8.5)
        } else if point.isReportWeek {
            Circle().fill(style.ink).overlay(Circle().stroke(style.surface, lineWidth: 1.5)).frame(width: 8, height: 8)
        } else { Circle().fill(style.ink).frame(width: 5.5, height: 5.5) }
    }
}
