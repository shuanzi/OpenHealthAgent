import SwiftUI
import OpenHealthMacCore

struct OverviewDashboardView: View {
    let model: WorkspaceModel
    let compact: Bool
    var body: some View {
        let overview = model.overviewForSelection
        HStack {
            PageHeader(title: model.overviewHeading,
                       subtitle: "\(model.overviewSelectedDate ?? overview?.localDate ?? "日期待确认") · 本机已入库数据")
            Spacer()
            overviewNavigation(date: overview?.localDate)
        }
        if let overview {
            let heroLayout = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
                                     : AnyLayout(HStackLayout(alignment: .top, spacing: 20))
            let overviewHidesScores = overview.memberPreferences?.hideScoresMode == true || overview.readiness?.hideScoresMode == true
            let hideScores = model.hideScoresMode || overviewHidesScores
            heroLayout {
                ReadinessStatusCard(readiness: overview.readiness, baseline: overview.baselineSummary,
                                    hideScores: hideScores, compact: compact)
                AgentBriefPreviewCard(brief: overview.latestAgentBrief, hidesUnprojectedText: hideScores && !overviewHidesScores) {
                    model.showPersonalMemory(false)
                    model.setRecordFilter(nil)
                    model.section = .agentRecords
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .topLeading), count: compact ? 2 : 4), spacing: compact ? 16 : 20) {
                kpi("步数", value: overview.kpis.steps.metric, unit: displayUnit(overview.kpis.steps.unit, metric: .steps),
                    foot: "近 7 日已记录均值 \(overview.kpis.steps.sevenDayAvg.map(formatNumber) ?? "—")") { model.selectMetric(.steps); model.section = .metrics }
                kpi("睡眠", value: overview.kpis.sleepHours.metric, unit: displayUnit(overview.kpis.sleepHours.unit), foot: "查看 7 分期记录 →", sleep: overview.kpis.sleepHours.stages) { model.openSleep(for: overview.localDate) }
                kpi("静息心率", value: overview.kpis.heartRate.metric, unit: displayUnit(overview.kpis.heartRate.unit),
                    foot: "全天 \(overview.kpis.heartRate.minBpm.map(formatNumber) ?? "—")–\(overview.kpis.heartRate.maxBpm.map(formatNumber) ?? "—")\n"
                        + "夜间 HRV \(overview.baselineSummary?.nightHrv?.value.map { "\(formatNumber($0)) ms" } ?? "—")") { model.selectMetric(HeartKPI.metricType); model.section = .metrics }
                kpi("体能训练", value: overview.kpis.workouts.metric, unit: "次",
                    foot: "总时长 \(overview.kpis.workouts.totalDurationSec.map { formatNumber($0 / 60) } ?? "—") 分钟\n"
                        + "ACWR · \(overview.acwr7D28D?.bandLabel ?? "暂无数据")") { model.section = .workouts }
            }
            if !overview.kpis.sleepHours.stages.structure.parts.isEmpty {
                Text(SleepStructure.note).font(.caption).foregroundStyle(.secondary)
            }
            Card {
                VStack(alignment: .leading, spacing: 12) {
                    HStack { Text("最近同步").font(.headline); Spacer(); Button("查看同步与审计 →") { model.section = .syncAudit } }
                    Text("最近入库（本地时间） \(DesktopDisplay.localTime(overview.recentSync.lastCommittedAt)) · 已入库 \(overview.recentSync.committedBatches) 批 · A2 已发布 \(overview.recentSync.a2ReceiptsPosted) · 待处理 \(overview.recentSync.jobsQueuedOrLeased)")
                    Text("A2 已发布不代表手机已取回").font(.caption).foregroundStyle(.secondary)
                }
            }
            Button { model.showExperiments(false); model.section = .longevity } label: {
                Card(secondary: true) {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "chart.line.uptrend.xyaxis").font(.title3)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("长期轨迹速览").font(.headline)
                            Text(overview.longevityTeaser?.overallVelocityLabel ?? "长期观测数据积累中")
                                .font(.callout).foregroundStyle(.secondary)
                            if let caption = overview.longevityTeaser?.elderMobilityCaption {
                                Text(caption).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Text("⌘2 长寿与实验").font(.caption)
                        Image(systemName: "chevron.right").font(.caption)
                    }
                }
            }.buttonStyle(.plain)
        } else {
            Card {
                ProgressView("正在加载概览…").frame(maxWidth: .infinity, minHeight: 160)
            }
        }
    }

    private func overviewNavigation(date: String?) -> some View {
        let day = model.overviewSelectedDate ?? date
        let previous = model.previousOverviewDate
        let next = day.flatMap { LocalDay.adding(1, to: $0) }.flatMap { $0 <= model.today ? $0 : nil }
        return HStack(spacing: 8) {
            Button {
                if let previous { model.setOverviewDate(previous) }
            } label: { Image(systemName: "chevron.left").frame(width: 26, height: 26) }
            .accessibilityLabel("概览前一天").disabled(previous == nil || model.isLoading)
            Button {
                if let next { model.setOverviewDate(next) }
            } label: { Image(systemName: "chevron.right").frame(width: 26, height: 26) }
            .accessibilityLabel("概览后一天").disabled(next == nil || model.isLoading)
            Button("最新") { model.setOverviewDate(nil) }
                .accessibilityLabel("最新已入库概览").disabled(model.overviewSelectedDate == nil || model.isLoading)
        }
    }

    private func kpi(_ title: String, value: TriStateMetricValue<Double>, unit: String, foot: String, sleep: SleepStagesSummary? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Card {
                VStack(alignment: .leading, spacing: 16) {
                    HStack { Text(title).font(.headline); Spacer(); Image(systemName: "arrow.up.right").font(.caption) }
                    // The zero badge sits beneath the value so four-column cards never clip.
                    MetricValue(value: value, unit: unit, large: true, compact: true)
                    if value.isZero { StatusBadge(text: "实测为 0") }
                    if value.isMissing { Text("暂无数据").font(.caption).foregroundStyle(.secondary) }
                    if let sleep, !value.isMissing {
                        let structure = sleep.structure
                        VStack(alignment: .leading, spacing: 5) {
                            SleepStructureBar(structure: structure, height: 6)
                            if structure.unclassifiedMinutes != nil || structure.parts.contains(where: { $0.stage == .asleep }) {
                                Text(structure.unclassifiedMinutes == nil ? "含未细分睡眠" : "未细分睡眠另见睡眠页")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Text(foot).font(.caption).foregroundStyle(.secondary).lineLimit(2).frame(minHeight: 30, alignment: .top)
                }.frame(maxWidth: .infinity, minHeight: 170, alignment: .topLeading)
            }
        }.buttonStyle(.plain)
    }
}

struct DailyTrendsView: View {
    @Bindable var model: WorkspaceModel
    let compact: Bool
    private var rangeLoading: Bool { model.isLoading || model.daysForRange == nil }

    var body: some View {
        PageHeader(title: "每日汇总与趋势", subtitle: "按本地日历日期汇总 · \(scopeNote)")
        HStack {
            RangePicker(model: model); Spacer()
            Picker("图表指标", selection: $model.dailyMetric) {
                ForEach(DailyChartMetric.allCases) { Text($0.rawValue).tag($0) }
            }.frame(width: 170)
        }
        Card {
            VStack(alignment: .leading, spacing: 12) {
                Text(model.dailyMetric.rawValue).font(.headline)
                if rangeLoading {
                    ProgressView("正在加载所选范围的趋势…")
                        .frame(maxWidth: .infinity, minHeight: 262)
                } else {
                    TriStateChart(points: ChartSeries.points(from: model.days, metric: model.dailyMetric),
                                  unit: model.dailyMetric.unit, selectedDate: $model.selectedDay)
                }
            }
        }
        if compact { dailyTable; dayInspector }
        else { HStack(alignment: .top, spacing: 16) { dailyTable; dayInspector.frame(width: 260) } }
    }
    private var dailyTable: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                Text("每日汇总").font(.headline)
                if rangeLoading { LoadingRows() }
                else {
                    ScrollView(.horizontal) {
                        Table(model.days, selection: $model.selectedDay) {
                            TableColumn("本地日期", value: \.localDate).width(90)
                            TableColumn("步数") { MetricValue(value: TriStateMetricValue($0.steps), compact: true) }.width(65)
                            TableColumn("睡眠 h") { MetricValue(value: TriStateMetricValue($0.sleepHours), compact: true) }.width(65)
                            TableColumn("静息心率") { MetricValue(value: TriStateMetricValue($0.restingHeartRateBpm), compact: true) }.width(65)
                            TableColumn("活动能量") { MetricValue(value: TriStateMetricValue($0.activeEnergyKcal), compact: true) }.width(70)
                            TableColumn("训练") { MetricValue(value: TriStateMetricValue($0.workoutCount), compact: true) }.width(48)
                            TableColumn("质量") { Text(qualityLabel($0.quality)).font(.caption) }.width(90)
                        }.frame(minWidth: 650, minHeight: 250)
                    }
                }
                PageControls(model: model, kind: .days)
            }
        }
    }
    @ViewBuilder private var dayInspector: some View {
        Card(secondary: true) {
            if rangeLoading {
                Text("正在加载日期详情…").foregroundStyle(.secondary)
            } else if let day = model.days.first(where: { $0.id == model.selectedDay }) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(day.localDate).font(.headline)
                    Text(day.timezone ?? "时区未标注").font(.caption).foregroundStyle(.secondary)
                    inspectorMetric("步数", value: day.steps, unit: "步")
                    inspectorMetric("实际睡眠", value: day.sleepHours, unit: "小时")
                    inspectorMetric("静息心率", value: day.restingHeartRateBpm, unit: "次/分")
                    inspectorMetric("活动能量", value: day.activeEnergyKcal, unit: "千卡")
                    inspectorMetric("锻炼时长", value: day.exerciseMinutes, unit: "分钟")
                    inspectorMetric("体能训练", value: day.workoutCount, unit: "次")
                    Divider(); Text(qualityLabel(day.quality)).font(.headline)
                    ForEach(Array(day.qualityNotes.enumerated()), id: \.offset) { _, note in Text(DesktopDisplay.qualityNote(note)).font(.caption) }
                    Text(day.sourceWindowSummary ?? "来源覆盖窗口未标注").font(.caption)
                    Text("生成于 \(displayTime(day.generatedAt)) · \(day.version)").font(.caption).foregroundStyle(.secondary)
                }
            } else { Text("选择日期查看详情").foregroundStyle(.secondary) }
        }
    }

    private func inspectorMetric(_ title: String, value: Double?, unit: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            MetricValue(value: TriStateMetricValue(value), unit: unit)
        }.accessibilityElement(children: .combine)
    }
}
private func qualityLabel(_ value: String) -> String {
    switch value { case "complete": "核心指标齐全"; case "partial_missing": "部分缺项"; case "contains_zero": "含实测零值"; case "no_data": "当日无记录"; default: "质量待核验" }
}
