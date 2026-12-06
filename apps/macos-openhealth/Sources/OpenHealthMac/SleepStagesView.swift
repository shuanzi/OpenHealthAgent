import SwiftUI
import Charts
import OpenHealthMacCore

struct SleepStagesView: View {
    @Environment(\.palette) private var style
    let model: WorkspaceModel
    let compact: Bool
    var body: some View {
        HStack {
            PageHeader(title: "睡眠分期", subtitle: "归属日期 \(model.displayedSleepDate ?? "待服务端确认") · 跨日区间保留本地时间")
            Spacer()
            if model.isLoading { ProgressView().controlSize(.small).accessibilityLabel("正在刷新睡眠") }
            InfoButton(title: "睡眠归属规则", text: model.sleepForSelection?.attributionRuleNote ?? "跨日睡眠按服务端既有归属规则汇总。无睡眠区间记为缺项，不记为 0 小时。")
        }
        SleepDateControls(model: model, compact: compact)
        if let sleep = model.sleepForSelection {
            if let dimensions = sleep.sleepDimensions {
                SleepDimensionsGrid(dimensions: dimensions, hideScores: model.sleepHidesScores, compact: compact)
                BedtimeWindowStrip(window: dimensions.suggestedBedtimeWindow,
                                   historicalDate: model.selectedSleepDate == nil || model.selectedSleepDate == model.today
                                       ? nil : sleep.attributedLocalDate)
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3), spacing: 16) {
                    summaryCard("实际睡眠", value: sleep.summary.state.classify(sleep.summary.asleepTotalMinutes))
                    summaryCard("卧床时长", value: TriStateMetricValue(sleep.summary.inBedMinutes))
                    summaryCard("清醒时长", value: TriStateMetricValue(sleep.summary.awakeMinutes))
                }
            }
            Card {
                VStack(alignment: .leading, spacing: 12) {
                    Text("睡眠结构").font(.headline)
                    let structure = sleep.summary.stageMinutes.structure
                    if structure.parts.isEmpty {
                        Text("暂无可展示的分期时长").font(.caption).foregroundStyle(style.tertiary)
                    } else {
                        SleepStructureBar(structure: structure, height: 18)
                        HStack(spacing: 12) {
                            ForEach(structure.parts, id: \.stage) { part in
                                Text(part.stage.label).font(.caption2).foregroundStyle(style.secondary)
                            }
                        }
                    }
                    if let minutes = structure.unclassifiedMinutes {
                        Text("未细分睡眠 \(DesktopDisplay.duration(minutes: minutes))，可能与细分阶段重叠，单独列出。")
                            .font(.caption).foregroundStyle(style.secondary)
                    }
                    Text("按分期记录时长展示，分期之间可能重叠。\(SleepStructure.note)").font(.caption).foregroundStyle(style.secondary)
                }
            }
            Card {
                VStack(alignment: .leading, spacing: 12) {
                    if model.sleepIntervals.count > 240 {
                        Picker("时间轴范围", selection: Binding(get: { model.sleepShowsAllIntervals }, set: model.showAllSleepIntervals)) {
                            Text("分窗 · 每窗最多 240 段").tag(false)
                            Text("全部").tag(true)
                        }.pickerStyle(.segmented).frame(maxWidth: 360)
                        if !model.sleepShowsAllIntervals {
                            LocalPageControls(page: model.sleepWindowPage, move: model.setSleepWindow, alwaysVisible: true)
                            if let first = model.displayedSleepIntervals.first, let last = model.displayedSleepIntervals.last {
                                Text("本窗起点范围 \(displayTime(first.row.startTimeLocal)) – \(displayTime(last.row.startTimeLocal))")
                                    .font(.caption).foregroundStyle(style.secondary)
                            }
                        }
                        Text("整夜汇总与评分包含全部 \(model.sleepIntervals.count) 段；分窗按开始时间排列，可逐窗查看。")
                            .font(.caption).foregroundStyle(style.secondary)
                    }
                    SleepGanttChart(intervals: model.displayedSleepIntervals, hatchedIntervals: model.sleepHatchedIntervals,
                                    accessibilitySummary: model.sleepAccessibilitySummary)
                        .id(sleep.attributedLocalDate)
                }
            }
            Card {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("分期明细").font(.headline); Spacer()
                        Toggle("显示已删除记录", isOn: Binding(get: { model.deletedSleep }, set: model.showDeletedSleep)).toggleStyle(.checkbox)
                    }
                    LocalPageControls(page: model.sleepDetailPage, move: model.setSleepDetailPage, alwaysVisible: true)
                    Table(model.sleepDetailPage.items) {
                        TableColumn("本地起止时间") { row in
                            Text("\(displayTime(row.startTimeLocal)) – \(displayTime(row.endTimeLocal))").strikethrough(row.isDeleted)
                        }.width(min: 260, ideal: 290)
                        TableColumn("分期") { row in
                            HStack { Text(row.stage.label); if row.isDeleted { StatusBadge(text: "已删除") } }
                        }.width(min: 110, ideal: 130)
                        TableColumn("时长") { Text("\(formatNumber($0.durationMinutes)) 分钟") }.width(min: 65, ideal: 75)
                        TableColumn("来源名称") { Text(sourceName($0.sourceName)) }
                    }.frame(height: 260)
                    LocalPageControls(page: model.sleepDetailPage, move: model.setSleepDetailPage, alwaysVisible: true)
                    Text(scopeNote).font(.caption).foregroundStyle(style.secondary)
                }
            }
        } else {
            Card {
                ProgressView("正在加载所选日期的睡眠分期…")
                    .frame(maxWidth: .infinity, minHeight: 210)
            }
        }
    }
    private func summaryCard(_ title: String, value: TriStateMetricValue<Double>) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                Text(title).font(.headline)
                if let minutes = value.value {
                    Text(DesktopDisplay.duration(minutes: minutes))
                        .font(.title.weight(.medium)).monospacedDigit()
                    if minutes >= 60 {
                        Text("（共 \(formatNumber(minutes)) 分钟）").font(.caption).foregroundStyle(style.secondary)
                    }
                    if value.isZero { StatusBadge(text: "实测为 0") }
                } else {
                    MetricValue(value: value, large: true)
                }
            }.frame(minHeight: 120, alignment: .topLeading)
        }
    }
}

struct SleepDateControls: View {
    let model: WorkspaceModel
    let compact: Bool
    @State private var dateInput = ""
    @State private var invalidDate = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if compact {
                VStack(alignment: .leading, spacing: 12) { navigation; dateEntry }
            } else {
                HStack(spacing: 20) { navigation; Spacer(); dateEntry }
            }
            if invalidDate { Text("请输入有效日期，格式为 YYYY-MM-DD。").font(.caption).foregroundStyle(.red) }
        }
        .onAppear { dateInput = inputDate ?? "" }
        .onChange(of: inputDate) { _, value in dateInput = value ?? ""; invalidDate = false }
    }
    private var inputDate: String? { model.selectedSleepDate ?? model.displayedSleepDate }

    private var navigation: some View {
        let previous = inputDate.flatMap { LocalDay.adding(-1, to: $0) }
        let next = inputDate.flatMap { LocalDay.adding(1, to: $0) }
        return HStack {
            Button { if let previous { model.setSleepDate(previous) } } label: { Image(systemName: "chevron.left").frame(width: 28, height: 28) }
                .accessibilityLabel("前一天").disabled(previous == nil || model.isLoading)
            Picker("归属日期", selection: Binding(get: { model.selectedSleepDate }, set: { model.setSleepDate($0) })) {
                Text("最新已入库").tag(nil as String?)
                ForEach(model.sleepDateOptions, id: \.self) { Text($0).tag(Optional($0)) }
            }.frame(width: 210).disabled(model.isLoading)
            Button { if let next { model.setSleepDate(next) } } label: { Image(systemName: "chevron.right").frame(width: 28, height: 28) }
                .accessibilityLabel("后一天").disabled(next == nil || model.isLoading)
        }
    }
    private var dateEntry: some View {
        HStack {
            Text("指定日期")
            TextField("YYYY-MM-DD", text: $dateInput).textFieldStyle(.roundedBorder).frame(width: 120)
                .accessibilityLabel("输入睡眠归属日期，格式 YYYY-MM-DD")
                .accessibilityIdentifier("sleep-explicit-date")
                .onSubmit(submit)
            Button("前往", action: submit).frame(minHeight: 28).disabled(model.isLoading)
        }
    }
    private func submit() {
        let day = dateInput.trimmingCharacters(in: .whitespacesAndNewlines)
        invalidDate = !model.setSleepDate(day)
        if !invalidDate { dateInput = day }
    }
}

struct SleepStructureBar: View {
    @Environment(\.palette) private var style
    let structure: SleepStructure
    let height: CGFloat

    var body: some View {
        let parts = structure.parts
        let total = parts.reduce(0) { $0 + $1.minutes }
        if total > 0 {
            GeometryReader { geometry in
                let width = max(0, geometry.size.width - CGFloat(parts.count - 1))
                HStack(spacing: 1) {
                    ForEach(parts, id: \.stage) { part in
                        ZStack {
                            style.stage(part.stage)
                            if part.stage == .asleep { HatchSlot() }
                        }
                        .frame(width: width * (part.minutes / total))
                        .help("\(part.stage.label)：\(formatNumber(part.minutes)) 分钟")
                    }
                }.clipShape(RoundedRectangle(cornerRadius: 4))
            }.frame(height: height).accessibilityHidden(true)
        }
    }
}

private struct SleepGanttChart: View {
    @Environment(\.palette) private var style
    let intervals: [SleepTimelineInterval]
    let hatchedIntervals: [SleepTimelineInterval]
    let accessibilitySummary: String
    @State private var hovered: SleepTimelineHit?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("7 分期时间轴").font(.headline)
            if let first = intervals.first {
                timeline(first: first)
                    .overlay(alignment: .topTrailing) {
                        if let hovered {
                            let row = hovered.first
                            Text("\(row.stage.label) · \(displayTime(row.startTimeLocal)) – \(displayTime(row.endTimeLocal)) · \(formatNumber(row.durationMinutes)) 分钟 · \(sourceName(row.sourceName))\(hovered.overlapNote)")
                                .font(.caption).foregroundStyle(style.volt)
                                .padding(8).background(.black, in: RoundedRectangle(cornerRadius: 6))
                                .allowsHitTesting(false)
                        }
                    }
            } else {
                Text("该夜暂无睡眠区间").foregroundStyle(style.tertiary).frame(maxWidth: .infinity, minHeight: 220)
                    .accessibilityLabel(accessibilitySummary)
            }
            HStack(spacing: 12) { ForEach(SleepStage.allCases) { stage in HStack(spacing: 4) { Circle().fill(style.stage(stage)).frame(width: 7, height: 7); Text(stage.label).font(.caption2) } } }
        }.monospacedDigit()
    }

    private func timeline(first: SleepTimelineInterval) -> some View {
        let zone = first.timeZone ?? .current
        return Chart(intervals) { interval in
            RectangleMark(xStart: .value("开始", interval.start), xEnd: .value("结束", interval.end),
                          y: .value("分期", interval.row.stage.label), height: .ratio(0.65))
                .foregroundStyle(style.stage(interval.row.stage)).cornerRadius(3)
        }
        .chartYScale(domain: SleepStage.allCases.map(\.label))
        .chartXScale(range: .plotDimension(startPadding: 20, endPadding: 29))
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 6)) { value in
                AxisGridLine().foregroundStyle(style.chartGrid)
                AxisValueLabel(centered: false, anchor: .top) {
                    if let date = value.as(Date.self) {
                        Text(SleepTimelineInterval.axisLabel(date, first: first.start, timeZone: zone))
                            .font(.caption2).monospacedDigit().fixedSize()
                    }
                }
            }
        }
        .chartYAxis { AxisMarks(position: .leading) { _ in AxisValueLabel().font(.caption); AxisGridLine().foregroundStyle(style.chartGrid) } }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                if let anchor = proxy.plotFrame {
                    let plot = geometry[anchor]
                    ForEach(hatchedIntervals) { interval in
                        let stage = interval.row.stage
                        if let x1 = proxy.position(forX: interval.start), let x2 = proxy.position(forX: interval.end),
                           let y = proxy.position(forY: stage.label) {
                            HatchSlot(doubleHatch: stage == .unknown).frame(width: max(2, x2 - x1), height: plot.height / 7 * 0.65)
                                .position(x: plot.minX + (x1 + x2) / 2, y: plot.minY + y).allowsHitTesting(false)
                        }
                    }
                    Rectangle().fill(.clear).contentShape(Rectangle()).frame(width: plot.width, height: plot.height)
                        .onContinuousHover { phase in
                            switch phase {
                            case .ended: if hovered != nil { hovered = nil }
                            case .active(let point):
                                if let time = proxy.value(atX: point.x, as: Date.self),
                                   let stage = proxy.value(atY: point.y, as: String.self) {
                                    let hit = SleepTimelineInterval.hit(in: intervals, at: time, stageLabel: stage)
                                    if hit != hovered { hovered = hit }
                                } else if hovered != nil {
                                    hovered = nil
                                }
                            }
                        }
                        .position(x: plot.midX, y: plot.midY)
                }
            }
        }.frame(height: 250)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilitySummary)
    }
}
