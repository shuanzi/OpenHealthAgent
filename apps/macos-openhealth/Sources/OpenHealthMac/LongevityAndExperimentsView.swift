import SwiftUI
import OpenHealthMacCore

struct LongevityAndExperimentsView: View {
    let model: WorkspaceModel
    let compact: Bool

    var body: some View {
        PageHeader(title: "长寿与实验", subtitle: "个人长期轨迹与习惯观察")
        Picker("长寿与实验", selection: Binding(get: { model.showsExperiments }, set: model.showExperiments)) {
            Text("长寿轨迹").tag(false)
            Text("习惯实验").tag(true)
        }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 340)
        if model.showsExperiments {
            HabitExperimentsSubView(model: model)
        } else {
            LongevityTrajectorySubView(response: model.longevity, hideScores: model.longevityHidesScores,
                                       loading: model.isLoading, compact: compact)
        }
    }
}

private struct LongevityTrajectorySubView: View {
    @Environment(\.palette) private var style
    @State private var showHealthAge = false
    let response: LongevityResponse?
    let hideScores: Bool
    let loading: Bool
    let compact: Bool

    private func name(_ key: String) -> String {
        response?.dimensions?.first { $0.dimensionKey == key }?.displayName ?? key
    }

    var body: some View {
        if let response {
            Card(radius: 20) {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text("长寿轨迹").font(.headline)
                        if loading { ProgressView().controlSize(.small).accessibilityLabel("正在刷新长寿轨迹") }
                        InfoButton(title: "长期水位与速度", text: "近 30 天与此前 90–180 天慢基线比较。轨道中央表示与个人慢基线持平，方向依据服务端计算的各维相对变化。")
                    }
                    Text("慢基线 \(response.slowWindow?.days.map(String.init) ?? "—") 天 · 有效 \(response.coverage?.slowObservedDays.map(String.init) ?? "—") 天")
                        .font(.callout)
                    Text("近 \(response.recentWindow?.days ?? 30) 天趋势 · 各维度分别标出有效观测天数")
                        .font(.caption).foregroundStyle(style.secondary)
                    Divider()
                    if let dimensions = response.dimensions, !dimensions.isEmpty {
                        ForEach(Array(dimensions.enumerated()), id: \.offset) { _, dimension in
                            dimensionRow(dimension, recentDays: response.recentWindow?.days ?? 30)
                        }
                    } else {
                        Text("长期观测数据积累中。").font(.callout).foregroundStyle(style.secondary)
                    }
                }.monospacedDigit()
            }
            let layout = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
                                 : AnyLayout(HStackLayout(alignment: .top, spacing: 20))
            layout {
                rankedCard("正向支柱", keys: response.positivePillars)
                rankedCard("改进杠杆", keys: response.improvementLevers)
            }
            if !hideScores {
                Card {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle("展开白盒参考健康年龄偏移", isOn: $showHealthAge).font(.headline)
                        if showHealthAge { healthAge(response.healthAge, coverage: response.coverage) }
                        else { Text("在家庭与管控启用后，需要至少 60 天可比慢基线及 4 个有效维度。")
                            .font(.caption).foregroundStyle(style.secondary) }
                    }.monospacedDigit().transaction { $0.animation = nil }
                }
            }
        } else {
            Card {
                if loading { ProgressView("正在读取长期轨迹…") }
                else { Text("当前服务未提供长期轨迹。").foregroundStyle(style.secondary) }
            }
        }
    }

    private func dimensionRow(_ dimension: LongevityDimension, recentDays: Int) -> some View {
        let title = dimension.displayName ?? dimension.dimensionKey ?? "长期观测"
        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.callout.weight(.semibold))
                Spacer()
                Text(dimension.velocityLabel ?? dimension.levelLabel ?? "数据积累中").font(.caption).foregroundStyle(style.secondary)
                if !hideScores, let change = dimension.relativeChange {
                    Text(change.formatted(.percent.sign(strategy: .always()).precision(.fractionLength(1))))
                        .font(.caption).frame(minWidth: 60, alignment: .trailing)
                }
            }
            if !hideScores {
                if let change = dimension.relativeChange {
                    waterline(change: change, label: title)
                } else {
                    HatchSlot().frame(height: 9)
                        .accessibilityElement(children: .ignore).accessibilityLabel("\(title)，可比较的观测仍在积累")
                }
            }
            let slow = dimension.coverage?.slowObservedDays
            let recent = dimension.coverage?.recentObservedDays
            Text("慢基线 \(slow.map(String.init) ?? "—") 天 · 近期 \(recent.map(String.init) ?? "—")/\(recentDays) 天")
                .font(.caption2).foregroundStyle(style.secondary)
            if let steps = dimension.factors?.first(where: { $0.metric == "steps" }) {
                if let target = steps.stepTarget, let slowTargetDays = steps.slowTargetDays, let recentTargetDays = steps.recentTargetDays {
                    Text("目标 \(target.formatted()) 步/日 · 慢基线达标 \(slowTargetDays) 天 · 近期达标 \(recentTargetDays) 天")
                        .font(.caption2).foregroundStyle(style.secondary)
                } else if steps.stepTarget == nil {
                    Text("每日步数目标未设置").font(.caption2).foregroundStyle(style.secondary)
                }
            }
        }
    }

    private func waterline(change: Double, label: String) -> some View {
        let position = min(1, max(-1, change))
        return GeometryReader { geometry in
            let middle = geometry.size.width / 2
            ZStack(alignment: .leading) {
                Capsule().fill(style.line).frame(height: 8)
                Capsule().fill(style.ink.opacity(0.65))
                    .frame(width: middle * abs(position), height: 8)
                    .offset(x: middle + middle * min(0, position))
                Rectangle().fill(style.ink).frame(width: style.borderWidth, height: 12).offset(x: middle)
            }.frame(height: 12)
        }.frame(height: 12)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(label)，相对变化 \(change.formatted(.percent))")
    }

    private func rankedCard(_ title: String, keys: [String]?) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.headline)
                if let keys, !keys.isEmpty {
                    ForEach(Array(keys.prefix(2)), id: \.self) { key in Text(name(key)).font(.callout) }
                } else {
                    Text("当前观测尚无可排序的项目").font(.caption).foregroundStyle(style.secondary)
                }
            }.frame(minHeight: 72, alignment: .topLeading)
        }
    }

    @ViewBuilder private func healthAge(_ healthAge: HealthAgeOffset?, coverage: LongevityCoverage?) -> some View {
        if let healthAge, healthAge.status == "ready" {
            if let offset = healthAge.offsetYears {
                Text("参考偏移 \(offset.formatted(.number.sign(strategy: .always()).precision(.fractionLength(1)))) 年")
                    .font(.title3.weight(.semibold))
            }
            ForEach(Array((healthAge.factors ?? []).enumerated()), id: \.offset) { _, factor in
                HStack {
                    Text(factor.dimensionKey.map(name) ?? "—")
                    Spacer()
                    Text(factor.baseWeight.map { "基础 \($0.formatted(.percent.precision(.fractionLength(0))))" } ?? "基础 —")
                    Text(factor.effectiveWeight.map { "有效 \($0.formatted(.percent.precision(.fractionLength(1))))" } ?? "有效 —")
                    if let offset = factor.offsetYears {
                        Text("\(offset.formatted(.number.sign(strategy: .always()).precision(.fractionLength(2)))) 年")
                    }
                }.font(.caption)
            }
        } else {
            Label(lockReason(healthAge?.lockedReason, coverage: coverage), systemImage: "lock")
                .font(.callout).foregroundStyle(style.secondary)
        }
        Text(verbatim: healthAge?.disclaimer ?? "白盒生活方式参考偏移，仅用于自我观察。非医学或生物年龄临床检测。")
            .font(.caption).foregroundStyle(style.secondary)
    }

    private func lockReason(_ reason: String?, coverage: LongevityCoverage?) -> String {
        switch reason {
        case "opt_in_required": "可在家庭与管控为当前成员启用参考健康年龄。"
        case "age_required": "在家庭与管控填写当前成员的年龄后可继续校准。"
        case "insufficient_dimensions": "需要至少 4 个具有可比数据的维度。"
        case "insufficient_slow_baseline": "有效慢基线 \(coverage?.slowObservedDays ?? 0)/60 天。"
        default: "等待 60 天可比慢基线与至少 4 个有效维度。"
        }
    }
}

private struct HabitExperimentsSubView: View {
    @Environment(\.palette) private var style
    @State private var editingLog: LogSelection?
    let model: WorkspaceModel

    private struct LogSelection: Identifiable {
        let experiment: HabitExperiment
        let log: BehaviorLog
        var id: String { log.id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) { content }
            .sheet(item: $editingLog) { selected in
                BehaviorLogEditor(log: selected.log) { occurred, value in
                    guard let date = selected.log.localDate else { return }
                    Task {
                        await model.updateExperiment(selected.experiment,
                            correction: .init(localDate: date, occurred: occurred, valueText: value))
                    }
                }
            }
    }

    @ViewBuilder private var content: some View {
        Text("微日志通过外部 Personal Agent 对话或 HealthKit 同步记录，本页仅用于查看、归档与必要修正。")
            .font(.callout).foregroundStyle(style.secondary)
        if let error = model.experimentError {
            Label(error.localizedDescription, systemImage: "exclamationmark.circle").font(.callout)
        }
        if let response = model.experiments {
            if let active = response.activeExperimentCount { Text("进行中 \(active) 项").font(.caption).monospacedDigit() }
            Picker("实验状态", selection: Binding(get: { model.experimentFilter }, set: model.setExperimentFilter)) {
                ForEach(ExperimentListFilter.allCases) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).frame(maxWidth: 320)
            if model.isLoading { ProgressView("正在刷新实验…").controlSize(.small) }
            let items = model.experimentPage.items
            LocalPageControls(page: model.experimentPage, move: model.setExperimentPage)
            if items.isEmpty { Card { Text("当前成员还没有习惯实验。").foregroundStyle(style.secondary) } }
            ForEach(items) { experiment in
                experimentCard(experiment, logs: model.logPage(for: experiment))
            }
            LocalPageControls(page: model.experimentPage, move: model.setExperimentPage)
            if !model.otherBehaviorLogs.isEmpty {
                Card {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("其他行为微日志").font(.headline)
                        Text("尚未关联习惯实验的行为记录").font(.caption).foregroundStyle(style.secondary)
                        LocalPageControls(page: model.otherLogPage, move: model.setOtherLogPage, alwaysVisible: true)
                        ForEach(model.otherLogPage.items) { log in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(verbatim: log.tagKey ?? "未提供标签").fontWeight(.medium)
                                    Text(verbatim: log.localDate ?? "日期未提供")
                                    Text(log.occurred == true ? "已发生" : log.occurred == false ? "未发生" : "未标记")
                                }
                                if let value = log.valueText { Text(verbatim: value).textSelection(.enabled) }
                            }.font(.caption)
                        }
                        LocalPageControls(page: model.otherLogPage, move: model.setOtherLogPage, alwaysVisible: true)
                    }
                }
            }
        } else {
            Card {
                if model.isLoading { ProgressView("正在读取习惯实验…") }
                else { Text("当前服务未提供习惯实验。").foregroundStyle(style.secondary) }
            }
        }
    }

    private func experimentCard(_ experiment: HabitExperiment, logs: LocalPage<BehaviorLog>) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(verbatim: experiment.title ?? experiment.tagKey ?? "习惯实验").font(.headline)
                    if let status = experiment.status { StatusBadge(text: status.label) }
                    Spacer()
                    if model.canManageFamily && (experiment.status == .active || experiment.status == .paused) {
                        Menu("状态操作") {
                            if experiment.status == .active {
                                Button("暂停") { update(experiment, to: .paused) }
                            } else {
                                Button("恢复") { update(experiment, to: .active) }
                            }
                            Button("归档") { update(experiment, to: .archived) }
                        }.fixedSize().disabled(model.isSubmittingFamilyChange || model.isLoading)
                    }
                }
                if let metric = experiment.targetMetric { Text(metricLabel(metric)).font(.caption).foregroundStyle(style.secondary) }
                if let progress = experiment.sampleProgress, let minimum = progress.minimumPerGroup, minimum > 0 {
                    HStack(spacing: 20) {
                        progressRow("有记录", progress.yesCount, minimum: minimum)
                        progressRow("未发生", progress.noCount, minimum: minimum)
                    }
                }
                if let impact = experiment.unlockedImpact {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(impact.status == "notable_association" ? "观察到相关变化" : "暂无明确模式").font(.callout.weight(.semibold))
                            Spacer()
                            StatusBadge(text: "相关性观察 · 非因果")
                        }
                        if model.experimentHidesScores(impact), let label = impactDirection(impact.associationDirection) {
                            Text(label).font(.title3.weight(.semibold))
                        } else if !model.experimentHidesScores(impact), let difference = impact.medianDiff ?? impact.difference {
                            let signed = difference.formatted(.number.sign(strategy: .always()).precision(.fractionLength(0...2)))
                            Text("组间中位差值 \(signed)").font(.title3.weight(.semibold))
                        }
                        if let days = impact.coverage?.pairedDays {
                            Text("近 90 天配对样本 \(days) 天 · Mann–Whitney U / Hodges–Lehmann")
                                .font(.caption).foregroundStyle(style.secondary)
                        }
                    }.padding(12).background(style.surface, in: RoundedRectangle(cornerRadius: 8))
                } else {
                    Label("影响待解锁 · 两组各需至少 5 天配对样本", systemImage: "lock")
                        .font(.callout).foregroundStyle(style.secondary)
                }
                if logs.total > 0 {
                    DisclosureGroup("查看已有微日志") {
                        VStack(alignment: .leading, spacing: 10) {
                            LocalPageControls(page: logs, move: { model.setLogPage($0, for: experiment) })
                            ForEach(logs.items) { log in
                                HStack {
                                    Text(verbatim: log.localDate ?? "日期未提供")
                                    Text(log.occurred == true ? "已发生" : log.occurred == false ? "未发生" : "未标记").foregroundStyle(style.secondary)
                                    if let value = log.valueText { Text(verbatim: value).lineLimit(2) }
                                    Spacer()
                                    if model.canManageFamily && log.localDate != nil && log.occurred != nil {
                                        Button("修正…") { editingLog = LogSelection(experiment: experiment, log: log) }
                                            .disabled(model.isSubmittingFamilyChange || model.isLoading)
                                    }
                                }.font(.caption)
                            }
                            LocalPageControls(page: logs, move: { model.setLogPage($0, for: experiment) })
                        }.padding(.top, 10)
                    }
                }
            }.monospacedDigit()
        }
    }

    private func progressRow(_ title: String, _ count: Int?, minimum: Int) -> some View {
        let shown = min(count ?? 0, minimum)
        return VStack(alignment: .leading, spacing: 4) {
            ProgressView(value: Double(shown), total: Double(minimum)) {
                Text("\(title) \(count.map(String.init) ?? "—")/\(minimum)").font(.caption)
            }.tint(style.ink)
        }.accessibilityElement(children: .ignore)
            .accessibilityLabel("\(title)样本 \(count.map(String.init) ?? "未知")，门槛 \(minimum)")
    }

    private func update(_ experiment: HabitExperiment, to status: ExperimentStatus) {
        Task { await model.updateExperiment(experiment, status: status) }
    }

    private func impactDirection(_ direction: String?) -> String? {
        switch direction {
        case "higher": "行为发生组的观测值较高"
        case "lower": "行为发生组的观测值较低"
        case "neutral": "两组观测值相近"
        default: nil
        }
    }

    private func metricLabel(_ key: String) -> String {
        let labels = ["night_hrv_ms": "夜间 HRV", "sleep_duration_h": "实际睡眠时长", "sleep_efficiency_pct": "睡眠效率",
                      "resting_heart_rate_bpm": "静息心率", "steps": "步数"]
        return labels[key] ?? key
    }
}

private struct BehaviorLogEditor: View {
    @Environment(\.dismiss) private var dismiss
    let log: BehaviorLog
    let save: (Bool, String?) -> Void
    @State private var occurred: Bool
    @State private var value: String

    init(log: BehaviorLog, save: @escaping (Bool, String?) -> Void) {
        self.log = log
        self.save = save
        _occurred = State(initialValue: log.occurred == true)
        _value = State(initialValue: log.valueText ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("修正已有微日志").font(.headline)
            Text(verbatim: log.localDate ?? "—").monospacedDigit().foregroundStyle(.secondary)
            Toggle("行为已发生", isOn: $occurred)
            TextField("原记录说明", text: $value)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存修正") {
                    save(occurred, value == (log.valueText ?? "") ? nil : value)
                    dismiss()
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 360)
    }
}
