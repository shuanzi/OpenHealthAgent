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
            InfoButton(title: "睡眠归属规则", text: model.sleep?.attributionRuleNote ?? "跨日睡眠按服务端既有归属规则汇总。无睡眠区间记为缺项，不记为 0 小时。")
        }
        SleepDateControls(model: model, compact: compact)
        if let sleep = model.sleep {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3), spacing: 16) {
                summaryCard("实际睡眠", value: sleep.summary.state.classify(sleep.summary.asleepTotalMinutes))
                summaryCard("卧床时长", value: TriStateMetricValue(sleep.summary.inBedMinutes))
                summaryCard("清醒时长", value: TriStateMetricValue(sleep.summary.awakeMinutes))
            }
            Card {
                VStack(alignment: .leading, spacing: 12) {
                    Text("睡眠结构").font(.headline)
                    GeometryReader { geometry in
                        let total = SleepStage.allCases.reduce(0.0) { $0 + (sleep.summary.stageMinutes.value($1) ?? 0) }
                        HStack(spacing: 2) {
                            ForEach(SleepStage.allCases) { stage in
                                if let minutes = sleep.summary.stageMinutes.value(stage), minutes > 0 {
                                    ZStack {
                                        style.stage(stage)
                                        if stage == .asleep || stage == .unknown { HatchSlot(doubleHatch: stage == .unknown) }
                                    }.frame(width: max(1, (geometry.size.width - 14) * minutes / max(total, 1)))
                                        .help("\(stage.label)：\(formatNumber(minutes)) 分钟")
                                }
                            }
                        }.clipShape(RoundedRectangle(cornerRadius: 5))
                    }.frame(height: 18)
                    Text("各分期记录时长比例；实际睡眠采用服务端合并去重统计，卧床不计入实际睡眠。").font(.caption).foregroundStyle(style.secondary)
                    if (sleep.summary.stageMinutes.asleep ?? 0) > 0 || (sleep.summary.stageMinutes.unknown ?? 0) > 0 {
                        Text("包含未细分或未知分期，未推断为精细睡眠阶段。").font(.caption).foregroundStyle(style.secondary)
                    }
                }
            }
            Card {
                SleepGanttChart(segments: sleep.segments.filter { !$0.isDeleted }, accessibilitySummary: SleepAccessibilitySummary.text(for: sleep))
            }
            Card {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("分期明细").font(.headline); Spacer()
                        Toggle("显示已删除记录", isOn: Binding(get: { model.deletedSleep }, set: model.showDeletedSleep)).toggleStyle(.checkbox)
                    }
                    if model.isLoading { LoadingRows() }
                    else {
                        Table(model.visibleSleep) {
                            TableColumn("本地起止时间") { row in
                                Text("\(displayTime(row.startTimeLocal)) – \(displayTime(row.endTimeLocal))").strikethrough(row.isDeleted)
                            }.width(min: 260, ideal: 290)
                            TableColumn("分期") { row in
                                HStack { Text(row.stage.label); if row.isDeleted { StatusBadge(text: "已删除") } }
                            }.width(min: 110, ideal: 130)
                            TableColumn("时长") { Text("\(formatNumber($0.durationMinutes)) 分钟") }.width(min: 65, ideal: 75)
                            TableColumn("来源名称") { Text(sourceName($0.sourceName)) }
                        }.frame(minHeight: 230)
                    }
                    Text(scopeNote).font(.caption).foregroundStyle(style.secondary)
                }
            }
        } else if model.isLoading { LoadingRows() }
    }
    private func summaryCard(_ title: String, value: TriStateMetricValue<Double>) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                Text(title).font(.headline)
                MetricValue(value: value, unit: "分钟", large: true, compact: true)
                if value.isZero { StatusBadge(text: "实测为 0") }
                if value.isMissing { Text("暂无数据").font(.caption).foregroundStyle(style.tertiary) }
            }.frame(minHeight: 120, alignment: .topLeading)
        }
    }
}

private struct SleepDateControls: View {
    let model: WorkspaceModel
    let compact: Bool
    @State private var dateInput = ""
    @State private var invalidDate = false

    private var availableDates: [String] {
        Array(Set((model.sleep?.availableDates ?? []) + [model.displayedSleepDate].compactMap { $0 })).sorted().reversed()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if compact {
                VStack(alignment: .leading, spacing: 12) { navigation; dateEntry }
            } else {
                HStack(spacing: 20) { navigation; Spacer(); dateEntry }
            }
            if invalidDate { Text("请输入有效日期，格式为 YYYY-MM-DD。").font(.caption).foregroundStyle(.red) }
        }
        .onAppear { dateInput = model.displayedSleepDate ?? "" }
        .onChange(of: model.displayedSleepDate) { _, value in dateInput = value ?? ""; invalidDate = false }
    }
    private var navigation: some View {
        HStack {
            Button { move(-1) } label: { Image(systemName: "chevron.left").frame(width: 28, height: 28) }
                .accessibilityLabel("前一天").disabled(model.displayedSleepDate == nil || model.isLoading)
            Picker("归属日期", selection: Binding(get: { model.selectedSleepDate }, set: { model.setSleepDate($0) })) {
                Text("最新已入库").tag(nil as String?)
                ForEach(availableDates, id: \.self) { Text($0).tag(Optional($0)) }
            }.frame(width: 210).disabled(model.isLoading)
            Button { move(1) } label: { Image(systemName: "chevron.right").frame(width: 28, height: 28) }
                .accessibilityLabel("后一天").disabled(model.displayedSleepDate == nil || model.isLoading)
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
    private func move(_ days: Int) {
        if let day = model.displayedSleepDate { model.setSleepDate(LocalDay.adding(days, to: day)) }
    }
    private func submit() {
        let day = dateInput.trimmingCharacters(in: .whitespacesAndNewlines)
        invalidDate = !model.setSleepDate(day)
        if !invalidDate { dateInput = day }
    }
}

private struct SleepGanttChart: View {
    @Environment(\.palette) private var style
    let segments: [SleepSegmentRow]
    let accessibilitySummary: String
    @State private var hovered: SleepSegmentRow?
    private func instant(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter(); fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }
    private func axisLabel(_ date: Date) -> String {
        let formatter = DateFormatter(); formatter.dateFormat = "HH:mm"
        if let local = segments.first?.startTimeLocal, local.count >= 6 {
            if local.hasSuffix("Z") { formatter.timeZone = TimeZone(secondsFromGMT: 0) }
            let offset = String(local.suffix(6)); let parts = offset.dropFirst().split(separator: ":")
            if parts.count == 2, let hours = Int(parts[0]), let minutes = Int(parts[1]) {
                formatter.timeZone = TimeZone(secondsFromGMT: (offset.first == "-" ? -1 : 1) * (hours * 3600 + minutes * 60))
            }
        }
        let dayFormatter = DateFormatter(); dayFormatter.timeZone = formatter.timeZone; dayFormatter.dateFormat = "yyyy-MM-dd"
        let first = segments.compactMap { instant($0.startTimeUtc) }.min()
        let prefix = first.map { dayFormatter.string(from: date) > dayFormatter.string(from: $0) ? "次日 " : "" } ?? ""
        return prefix + formatter.string(from: date)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("7 分期时间轴").font(.headline)
            if let hovered {
                Text("\(hovered.stage.label) · \(displayTime(hovered.startTimeLocal)) – \(displayTime(hovered.endTimeLocal)) · \(formatNumber(hovered.durationMinutes)) 分钟 · \(sourceName(hovered.sourceName))")
                    .font(.caption).foregroundStyle(style.volt).padding(8).background(.black, in: RoundedRectangle(cornerRadius: 6))
            }
            if segments.isEmpty {
                Text("该夜暂无睡眠区间").foregroundStyle(style.tertiary).frame(maxWidth: .infinity, minHeight: 220)
                    .accessibilityLabel(accessibilitySummary)
            }
            else {
                Chart(segments) { segment in
                    if let start = instant(segment.startTimeUtc), let end = instant(segment.endTimeUtc) {
                        RectangleMark(xStart: .value("开始", start), xEnd: .value("结束", end), y: .value("分期", segment.stage.label), height: .ratio(0.65))
                            .foregroundStyle(style.stage(segment.stage)).cornerRadius(3)
                    }
                }
                .chartYScale(domain: SleepStage.allCases.map(\.label))
                .chartXAxis { AxisMarks(values: .automatic(desiredCount: 6)) { value in AxisGridLine().foregroundStyle(style.line); AxisValueLabel { if let date = value.as(Date.self) { Text(axisLabel(date)).font(.caption2).monospacedDigit() } } } }
                .chartYAxis { AxisMarks(position: .leading) { _ in AxisValueLabel().font(.caption); AxisGridLine().foregroundStyle(style.line) } }
                .chartOverlay { proxy in
                    GeometryReader { geometry in
                        if let anchor = proxy.plotFrame {
                            let plot = geometry[anchor]
                            ForEach(segments.filter { $0.stage == .asleep || $0.stage == .unknown }) { segment in
                                if let start = instant(segment.startTimeUtc), let end = instant(segment.endTimeUtc),
                                   let x1 = proxy.position(forX: start), let x2 = proxy.position(forX: end), let y = proxy.position(forY: segment.stage.label) {
                                    HatchSlot(doubleHatch: segment.stage == .unknown).frame(width: max(2, x2 - x1), height: plot.height / 7 * 0.65)
                                        .position(x: plot.minX + (x1 + x2) / 2, y: plot.minY + y).allowsHitTesting(false)
                                }
                            }
                            Rectangle().fill(.clear).contentShape(Rectangle()).frame(width: plot.width, height: plot.height).position(x: plot.midX, y: plot.midY)
                                .onContinuousHover { phase in
                                    switch phase {
                                    case .ended: hovered = nil
                                    case .active(let point):
                                        let time = proxy.value(atX: point.x, as: Date.self)
                                        let stage = proxy.value(atY: point.y, as: String.self)
                                        hovered = segments.first { segment in
                                            guard let time, let start = instant(segment.startTimeUtc), let end = instant(segment.endTimeUtc) else { return false }
                                            return segment.stage.label == stage && start <= time && time <= end
                                        }
                                    }
                                }
                        }
                    }
                }.frame(height: 250)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(accessibilitySummary)
            }
            HStack(spacing: 12) { ForEach(SleepStage.allCases) { stage in HStack(spacing: 4) { Circle().fill(style.stage(stage)).frame(width: 7, height: 7); Text(stage.label).font(.caption2) } } }
        }.monospacedDigit()
    }
}
