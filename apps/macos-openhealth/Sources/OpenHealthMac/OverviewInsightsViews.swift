import SwiftUI
import OpenHealthMacCore

struct ReadinessStatusCard: View {
    @Environment(\.palette) private var style
    let readiness: DailyReadinessPayload?
    let baseline: BaselineSummary?
    let hideScores: Bool
    let compact: Bool

    var body: some View {
        Card(radius: 20) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top) {
                    Text("今日准备度").font(.subheadline.weight(.semibold)).foregroundStyle(style.secondary)
                    Spacer(minLength: 4)
                    if hideScores {
                        StatusBadge(text: "Hide Scores 已启用", tone: .info)
                    } else if let score = readiness?.visibleScore(hideScores: hideScores) {
                        StatusBadge(text: "\(score)/10 · \(readiness?.actionLabel ?? "参考值")", tone: tone)
                    }
                }
                Text(readiness?.headline ?? "暂无准备度数据")
                    .font(.title2.weight(.semibold)).monospacedDigit().accessibilityAddTraits(.isHeader)
                if let label = readiness?.actionLabel, readiness?.status != "calibrating" {
                    Text(verbatim: label).font(.callout).foregroundStyle(style.secondary)
                }
                if let cluster = baseline?.vitalsCluster, cluster.isOffBaseline {
                    Label("多维偏离 · 可以放缓节奏，留意近期体感。", systemImage: "info.circle")
                        .font(.callout).foregroundStyle(Color(hex: style.dark ? 0xFBBF24 : 0x9A5204))
                        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(hex: style.dark ? 0xFBBF24 : 0x9A5204).opacity(0.07),
                                    in: RoundedRectangle(cornerRadius: 8))
                }
                if hideScores, let message = readiness?.derivedInsights?.first(where: { $0.insightKey == "sleep_debt" })?.message {
                    Text(verbatim: message).font(.callout).foregroundStyle(style.secondary)
                }
                if baseline?.vitals != nil {
                    Divider()
                    vitalGrid
                }
                if let factors = readiness?.factors, !factors.isEmpty {
                    Divider()
                    HStack {
                        DisclosureGroup(hideScores ? "基线观测" : "基线因子与权重") {
                            factorTable(factors).padding(.top, 8)
                        }
                        InfoButton(title: "准备度计算方法", text: formula)
                    }
                    .transaction { transaction in transaction.animation = nil }
                }
                Text("反映近期个人基线，仅供日常健康管理参考。").font(.caption).foregroundStyle(style.secondary)
            }.monospacedDigit()
        }
    }

    private var tone: BadgeTone {
        if baseline?.vitalsCluster?.isOffBaseline == true || readiness?.overallBaselineTier?.isOffBaseline == true { return .warning }
        return readiness?.overallBaselineTier != nil ? .healthy : .neutral
    }

    private var vitalGrid: some View {
        let items: [(String, String)] = [("night_hrv_ms", "夜间 HRV"), ("resting_heart_rate_bpm", "静息心率"),
            ("respiratory_rate_bpm", "呼吸率"), ("wrist_temperature_delta_c", "腕温"), ("oxygen_saturation_pct", "血氧")]
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4, alignment: .leading), count: compact ? 3 : 5),
                         alignment: .leading, spacing: 8) {
            ForEach(items, id: \.0) { key, title in
                let vital = baseline?.vitals?[key]
                let tier = vital?.baselineTier
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.caption2).foregroundStyle(style.secondary)
                    StatusBadge(text: tier?.label ?? (vital?.value == nil ? "暂无数据" : "校准中"),
                                tone: tier.map { $0.isOffBaseline ? .warning : .healthy } ?? .neutral)
                }.accessibilityElement(children: .combine)
            }
        }
    }

    private func factorTable(_ factors: [ReadinessFactor]) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
            GridRow {
                Text("因子")
                Text("观测")
                Text("相对基线")
                if !hideScores {
                    Text("偏移 z")
                    Text("权重")
                }
            }.fontWeight(.semibold)
            Divider()
            ForEach(Array(factors.enumerated()), id: \.offset) { _, factor in
                GridRow {
                    Text(verbatim: factor.displayName ?? "—")
                    Text(factor.value.map { "\(formatNumber($0)) \(factor.unit ?? "")" } ?? "暂无观测")
                    Text(factor.baselineTier?.label ?? (factor.value == nil ? "暂无数据" : "校准中"))
                    if !hideScores {
                        Text(factor.zScore.map(formatNumber) ?? "—")
                        Text(factor.zScore == nil ? "—" : (factor.effectiveWeight.map { "\(formatNumber($0 * 100))%" } ?? "—"))
                    }
                }
            }
        }.font(.caption).foregroundStyle(style.secondary)
    }

    private var formula: String {
        let method = "按过去 28 天个人中位数与四分位距计算偏离，当天不计入基线。至少两个核心因子各有 7 天有效基线才生成参考值。"
        return hideScores ? method : method
            + "\n\n夜间 HRV、静息心率、睡眠权重分别为 40%、30%、30%。单个夜间 HRV 样本的权重减半，再按有效因子重新归一化。"
            + "\n\n参考值 = 将 6.5 + 1.8 × 加权偏移 − 睡眠债缓冲 − 体征协同调整限制在 0–10 后取整。"
    }
}

struct AgentBriefPreviewCard: View {
    @Environment(\.palette) private var style
    @State private var evening = false
    let brief: LatestAgentBrief?
    let hidesUnprojectedText: Bool
    let onOpenAgentHub: () -> Void

    var body: some View {
        Card(radius: 20) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("Personal Agent 简报").font(.headline)
                    Spacer(minLength: 4)
                    if let day = brief?.localDate { Text(verbatim: day).font(.caption).foregroundStyle(style.secondary) }
                }
                Picker("简报时段", selection: $evening) {
                    Text("晨间 Daily Outlook").tag(false)
                    Text("晚间 Day in Review").tag(true)
                }.labelsHidden().pickerStyle(.segmented)
                if let preview = evening ? brief?.eveningReview : brief?.morningOutlook {
                    if hidesUnprojectedText {
                        Text("归档记录").font(.title3.weight(.semibold))
                        Text("隐藏分数模式下暂不展示归档正文。").font(.callout).foregroundStyle(style.secondary)
                    } else {
                        Text(verbatim: preview.title ?? "当日简报").font(.title3.weight(.semibold))
                        Text(verbatim: preview.summaryMarkdown.flatMap { $0.isEmpty ? nil : $0 } ?? "暂无正文")
                            .font(.callout).lineSpacing(3).lineLimit(5).textSelection(.enabled)
                    }
                } else {
                    Text(evening ? "还没有这一天的晚间简报。" : "还没有这一天的晨间简报。")
                        .font(.callout).foregroundStyle(style.secondary)
                }
                Button("⌘7 Agent 协作", action: onOpenAgentHub)
            }.frame(minHeight: 150, alignment: .topLeading).monospacedDigit()
        }
    }
}
