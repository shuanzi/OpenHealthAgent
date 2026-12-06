import SwiftUI
import OpenHealthMacCore

struct WorkoutsView: View {
    @Environment(\.palette) private var style
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var model: WorkspaceModel
    let compact: Bool
    var body: some View {
        let queryLoading = !model.hasWorkoutsSnapshot
        PageHeader(title: "体能训练", subtitle: "本机已入库的训练记录 · 只读浏览")
        HStack {
            RangePicker(model: model)
            Picker("训练类型", selection: Binding(get: { model.workoutType ?? "" }, set: { model.setWorkoutType($0.isEmpty ? nil : $0) })) {
                Text("全部类型").tag("")
                ForEach(model.workoutTypes, id: \.self) { type in
                    Text(WorkoutTypeLabel.text(for: type)).tag(type)
                }
            }.frame(maxWidth: 180)
            Spacer()
            Toggle("显示已删除记录", isOn: Binding(get: { model.deletedWorkouts }, set: { model.showDeleted($0, for: .workouts) })).toggleStyle(.checkbox)
        }
        if let acwr = model.workoutsForQuery?.acwr7D28D {
            ACWRStatusBand(payload: acwr, hideScores: model.acwrHidesScores(acwr))
        }
        let layout = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
                             : AnyLayout(HStackLayout(alignment: .top, spacing: 20))
        layout {
            VStack(alignment: .leading, spacing: 12) {
                PageControls(model: model, kind: .workouts)
                if queryLoading { LoadingRows() }
                else {
                    ScrollViewReader { scroll in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 12) {
                                ForEach(model.displayedWorkouts) { workout in
                                    Button { model.selectedWorkout = workout.id } label: {
                                        VStack(alignment: .leading, spacing: 8) {
                                            HStack { Image(systemName: "figure.run"); Text(workout.displayType).font(.headline).strikethrough(workout.isDeleted) }
                                            Text(displayTime(workout.startTimeLocal)).font(.caption).foregroundStyle(style.secondary)
                                            Text("\(workout.durationSec.map { formatNumber($0 / 60) } ?? "—") 分钟 · \(workout.totalEnergyKcal.map(formatNumber) ?? "—") 千卡").font(.caption)
                                            if let distance = workout.distanceLabel {
                                                Text("距离 \(distance)").font(.caption).foregroundStyle(style.secondary)
                                            }
                                            if workout.isDeleted { StatusBadge(text: "已删除") }
                                        }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
                                            .background(workout.id == model.selectedWorkout ? style.surface : style.canvas, in: RoundedRectangle(cornerRadius: 10))
                                            .overlay(alignment: .leading) { if workout.id == model.selectedWorkout { Rectangle().fill(style.ink).frame(width: 3).padding(.vertical, 12) } }
                                    }.buttonStyle(.plain).accessibilityAddTraits(workout.id == model.selectedWorkout ? .isSelected : [])
                                }
                                if model.displayedWorkouts.isEmpty {
                                    Text("所选范围暂无训练记录").foregroundStyle(style.tertiary).padding(20)
                                }
                            }
                        }.frame(height: 500)
                            .onChange(of: model.workouts?.items.first?.id) { _, first in
                                if let first {
                                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                                        scroll.scrollTo(first, anchor: .top)
                                    }
                                }
                            }
                    }
                }
                PageControls(model: model, kind: .workouts)
            }.frame(maxWidth: compact ? .infinity : 270)
            Card {
                if queryLoading {
                    ProgressView("正在加载所选范围的训练…").frame(maxWidth: .infinity, minHeight: 260)
                } else if let workout = model.displayedWorkout {
                    VStack(alignment: .leading, spacing: 20) {
                        Text(workout.displayType).font(.title2.weight(.semibold)).strikethrough(workout.isDeleted)
                        Text("\(displayTime(workout.startTimeLocal)) – \(displayTime(workout.endTimeLocal))\n\(workout.timezoneOffset.map { "UTC\($0)" } ?? "原始时区偏移未记录") · \(sourceName(workout.sourceName))").font(.caption).foregroundStyle(style.secondary).lineSpacing(4)
                        LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], alignment: .leading, spacing: 24) {
                            workoutMetric("总时长", value: workout.durationSec.map { $0 / 60 }, unit: "分钟")
                            workoutMetric("活动能量", value: workout.totalEnergyKcal, unit: "千卡")
                            workoutMetric("距离", value: workout.distanceM.map { $0 / 1000 }, unit: "公里")
                            workoutMetric("平均心率", value: workout.avgHeartRateBpm, unit: "次/分")
                            workoutMetric("最大心率", value: workout.maxHeartRateBpm, unit: "次/分")
                            VStack(alignment: .leading, spacing: 8) { Text("记录状态").font(.caption).foregroundStyle(style.secondary); StatusBadge(text: workout.isDeleted ? "已删除" : "有效") }
                        }
                        if workout.trainingStatus != nil, !workout.isDeleted {
                            Divider()
                            WorkoutHRZonesView(workout: workout, hideScores: model.workoutHidesScores(workout), preferences: model.memberPreferences)
                        }
                    }
                } else { Text("选择训练查看详情").foregroundStyle(style.tertiary).frame(maxWidth: .infinity, minHeight: 260) }
            }.frame(maxWidth: .infinity)
        }
        Text(scopeNote).font(.caption).foregroundStyle(style.secondary)
    }
    private func workoutMetric(_ title: String, value: Double?, unit: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.caption).foregroundStyle(style.secondary)
            MetricValue(value: TriStateMetricValue(value), unit: unit, compact: true)
            if value == nil { Text("未记录").font(.caption).foregroundStyle(style.tertiary) }
            if value == 0 { StatusBadge(text: "实测为 0") }
        }
    }
}
struct SyncAuditCenterView: View {
    @Environment(\.palette) private var style
    @Bindable var model: WorkspaceModel
    let compact: Bool
    var body: some View {
        HStack { PageHeader(title: "同步与审计中心", subtitle: "本机同步流水与低敏操作事件 · 只读"); Spacer(); StatusBadge(text: "当前零模型调用") }
        if let pipeline = model.pipeline {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .topLeading), count: compact ? 2 : 4), spacing: 16) {
                pipelineCard("已入库批次", value: pipeline.counts.committedBatches, note: "最近（本地时间） \(DesktopDisplay.localTime(pipeline.items.first?.committedAt))")
                pipelineCard("A2 回执已发布", value: pipeline.counts.a2ReceiptsPosted, note: "待发布 \(pipeline.counts.a2ReceiptsPending)")
                pipelineCard("本地处理任务", value: pipeline.counts.jobsDone, note: "排队或处理中 \(pipeline.counts.jobsQueuedOrLeased)")
                pipelineCard("密文结果已发布", value: pipeline.counts.encryptedResultsPublished, note: "确定性结果密文")
            }
            Text("A2 已发布不代表手机已取回。仅表示本机已发至中转。").font(.caption).foregroundStyle(style.secondary)
            Card {
                VStack(alignment: .leading, spacing: 16) {
                    Picker("流水类型", selection: $model.auditTab) { Text("批次与投递流水").tag(false); Text("脱敏审计日志").tag(true) }.pickerStyle(.segmented).frame(maxWidth: 350)
                    if model.auditTab {
                        Text("仅展示低敏操作事件，不含健康原值、密钥或模型提示词。").font(.caption).foregroundStyle(style.secondary)
                        if model.audit == nil && model.isLoading { LoadingRows() }
                        else if let items = model.audit?.items, !items.isEmpty {
                            Table(items) {
                                TableColumn("时间（本地）") { Text(DesktopDisplay.localTime($0.createdAt)) }.width(min: 145, ideal: 155)
                                TableColumn("执行者", value: \.actorLabel).width(min: 80, ideal: 100)
                                TableColumn("动作", value: \.actionLabel).width(min: 95, ideal: 115)
                                TableColumn("资源类型", value: \.resourceLabel).width(min: 75, ideal: 95)
                                TableColumn("脱敏摘要", value: \.summary)
                            }.frame(height: tableHeight(rows: items.count, rowHeight: 24, chrome: 32))
                        } else { Text("暂无审计事件").foregroundStyle(style.secondary) }
                        PageControls(model: model, kind: .audit)
                    } else {
                        if !pipeline.items.isEmpty {
                            batchTable(pipeline.items)
                        } else { Text("暂无同步批次").foregroundStyle(style.secondary) }
                        PageControls(model: model, kind: .pipeline)
                    }
                }
            }
            if model.supportsFamily {
                Card(secondary: true) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Personal Agent").font(.headline)
                        Text("在家庭与管控中授权成员专属凭据，并在简报与记录中浏览 Agent 归档。")
                            .font(.callout).foregroundStyle(style.secondary)
                        HStack {
                            Button("管理凭据") { model.section = .familyControl }
                            Button("浏览记录") { model.section = .agentRecords }
                        }
                    }
                }
            } else {
                legacyModelSettings(pipeline)
            }
        } else if model.isLoading { LoadingRows() }
    }

    private func legacyModelSettings(_ pipeline: SyncPipelineResponse) -> some View {
        Card(secondary: true) {
            VStack(alignment: .leading, spacing: 16) {
                HStack { Text("云模型设置").font(.headline); StatusBadge(text: "未启用 · 只读占位"); Spacer(); Image(systemName: "lock.shield") }
                Text("云模型开关：未启用（PD-S2A 阶段不可开启）")
                Text("外发数据策略：规划中 · 仅白名单脱敏聚合指标，严禁原始样本").foregroundStyle(style.secondary)
                Text("规划中 · 兼容 OpenAI Responses API；每日 09:00 AM 自动生成；显式同意开关、单次输出上限与防死循环频次限制、非医疗后审与完整审计日志（暂不启用每日金额硬上限）").foregroundStyle(style.secondary)
                if pipeline.cloudModel.enabled { StatusBadge(text: "服务状态与 PD-S2A 零模型契约不一致，请核对后台配置", tone: .danger) }
            }.font(.callout)
        }
    }

    private func batchTable(_ items: [SyncPipelineRow]) -> some View {
        Table(items) {
            TableColumn("关联简码", value: \.shortRef).width(95)
            TableColumn("入库时间（本地）") { Text(DesktopDisplay.localTime($0.committedAt)) }.width(min: 145, ideal: 155)
            TableColumn("样本 / 睡眠 / 训练") { Text("\($0.sampleCount) / \($0.sleepSegmentCount) / \($0.workoutCount)") }.width(110)
            TableColumn("A2 回执") { StatusBadge(text: $0.a2ReceiptPosted ? "已发布" : "待发布", tone: $0.a2ReceiptPosted ? .info : .warning) }.width(90)
            TableColumn("本地任务") { StatusBadge(text: $0.jobLabel, tone: $0.jobState == "done" ? .healthy : .neutral) }.width(85)
            TableColumn("密文结果") { StatusBadge(text: $0.resultPublished ? "已发布" : "未生成 / 待发布", tone: $0.resultPublished ? .healthy : .neutral) }.width(115)
        // 为原生表头与常驻横向滚动条统一留白。
        }.frame(maxWidth: .infinity).frame(height: tableHeight(rows: items.count, rowHeight: 29, chrome: 48))
    }

    private func tableHeight(rows: Int, rowHeight: CGFloat, chrome: CGFloat) -> CGFloat {
        min(380, chrome + CGFloat(rows) * rowHeight)
    }

    private func pipelineCard(_ title: String, value: Int, note: String) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                Text(title).font(.headline)
                Text(value.formatted()).font(.system(size: 32, weight: .medium)).monospacedDigit()
                Text(note).font(.caption).foregroundStyle(style.secondary).frame(minHeight: 30, alignment: .top)
            }
        }
    }
}
