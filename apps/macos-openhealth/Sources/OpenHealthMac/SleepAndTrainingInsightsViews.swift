import SwiftUI
import OpenHealthMacCore

struct SleepDimensionsGrid: View {
    @Environment(\.palette) private var style
    let dimensions: SleepDimensions
    let hideScores: Bool
    let compact: Bool

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .topLeading), count: compact ? 2 : 4),
                  spacing: compact ? 16 : 20) {
            tile("实际睡眠与 7 日睡眠债") {
                let duration = dimensions.durationAdequacy?.sleepDurationH
                value(duration.map { DesktopDisplay.duration(minutes: $0 * 60) })
                if duration == 0 { StatusBadge(text: "○ 实测为 0") }
                if hideScores, let sleepDebtLabel {
                    StatusBadge(text: sleepDebtLabel, tone: dimensions.sleepDebtTier == "elevated" ? .warning : .neutral)
                } else if !hideScores, dimensions.coverage?.observedNights7D == 7, let debt = dimensions.sleepDebt7DH {
                    StatusBadge(text: "7 日睡眠债 \(formatNumber(debt)) 小时", tone: debt > 3 ? .warning : .neutral)
                }
                if let nights = dimensions.coverage?.observedNights7D, nights > 0, nights < 7 {
                    Text("过去 7 晚有 \(nights) 晚记录").font(.caption).foregroundStyle(style.secondary)
                } else if hideScores ? sleepDebtLabel == nil : dimensions.sleepDebt7DH == nil {
                    Text("睡眠债数据积累中").font(.caption).foregroundStyle(style.secondary)
                }
            }
            tile("14 天作息一致性") {
                if !hideScores, let mad = dimensions.consistency14DMadMin {
                    value("±\(formatNumber(mad)) 分钟")
                    if let consistency { Text(consistency).font(.caption).foregroundStyle(style.secondary) }
                } else {
                    value(consistency ?? "作息记录积累中")
                    if let nights = dimensions.coverage?.observedNights14D, nights > 0 {
                        Text("过去 14 晚有 \(nights) 晚记录").font(.caption).foregroundStyle(style.secondary)
                    }
                }
            }
            tile("睡眠效率") {
                if hideScores {
                    value(efficiencyLabel ?? "暂无效率数据")
                } else {
                    value(dimensions.efficiencyPct.map { "\(formatNumber($0))%" })
                    if dimensions.efficiencyPct == 0 { StatusBadge(text: "○ 实测为 0") }
                }
                if let basis = dimensions.efficiencyBasis, efficiencyLabel != nil || (!hideScores && dimensions.efficiencyPct != nil) {
                    Text(basis == "in_bed" ? "以记录的卧床时长为参照" : "以有效睡眠时段跨度为参照")
                        .font(.caption).foregroundStyle(style.secondary)
                }
            }
            tile(hideScores ? "夜间中断" : "夜间中断与修复") {
                value(dimensions.fragmentationAwakeCount.map { "\($0) 次中断" })
                if dimensions.fragmentationAwakeCount == 0 { StatusBadge(text: "○ 实测为 0") }
                if let minutes = dimensions.fragmentationAwakeMin {
                    Text("清醒 \(formatNumber(minutes)) 分钟").font(.caption).foregroundStyle(style.secondary)
                }
                if !hideScores {
                    Text(dimensions.restorativePct.map { "深睡与 REM 占 \(formatNumber($0))%" } ?? "修复占比暂无数据")
                        .font(.caption).foregroundStyle(style.secondary)
                }
            }
        }.monospacedDigit()
    }

    private var consistency: String? {
        switch dimensions.consistencyTier {
        case "regular": "作息规律"
        case "mild_drift": "作息略有变化"
        case "variable": "作息波动较多"
        default: nil
        }
    }

    private var sleepDebtLabel: String? {
        switch dimensions.sleepDebtTier {
        case "none": "近期未累积睡眠债"
        case "mild": "近期有轻度睡眠债"
        case "elevated": "近期睡眠债偏多"
        default: nil
        }
    }

    private var efficiencyLabel: String? {
        switch dimensions.efficiencyTier {
        case "high": "睡眠效率较高"
        case "typical": "睡眠效率平稳"
        case "low": "睡眠效率有提升空间"
        default: nil
        }
    }

    private func value(_ text: String?) -> some View {
        Text(text ?? "—").font(.title3.weight(.semibold))
            .foregroundStyle(text == nil ? style.tertiary : style.ink)
            .accessibilityLabel(text ?? "暂无数据")
    }

    private func tile<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.subheadline.weight(.semibold))
                content()
            }.frame(minHeight: 94, alignment: .topLeading)
        }
    }
}

struct BedtimeWindowStrip: View {
    let window: SleepDimensions.BedtimeWindow?
    let historicalDate: String?

    var body: some View {
        Card(secondary: true, verticalPadding: 14) {
            HStack(spacing: 10) {
                Image(systemName: "moon.stars")
                Text(historicalDate.map { "\($0) 建议入睡窗" } ?? "今晚建议入睡窗").font(.headline)
                Spacer()
                if let start = window?.startLocal, let end = window?.endLocal {
                    StatusBadge(text: "\(start) – \(end)", tone: .info)
                } else {
                    Text("作息记录积累中").font(.caption).foregroundStyle(.secondary)
                }
            }.monospacedDigit()
        }
    }
}

struct ACWRStatusBand: View {
    @Environment(\.palette) private var style
    let payload: ACWRPayload
    let hideScores: Bool

    var body: some View {
        Card(secondary: true) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("训练负荷 · ACWR").font(.headline)
                    InfoButton(title: "训练负荷比较窗口", text: "近 7 天负荷与过去 28 天周均负荷的比值。前三个完整周各需至少一次有效训练负荷，最近一周也需有覆盖。")
                    Spacer()
                    StatusBadge(text: payload.bandLabel, tone: tone)
                }
                if payload.status == "ready", !hideScores, let ratio = payload.acwr {
                    scale(ratio)
                    HStack {
                        Text("适宜带 0.8–1.3").foregroundStyle(style.secondary)
                        Spacer()
                        Text("当前 \(ratio.formatted(.number.precision(.fractionLength(2))))")
                    }.font(.caption)
                }
                if let days = payload.coverage?.observedDays, payload.status == "ready", hideScores {
                    Text("近 28 天有 \(days) 天训练负荷记录").font(.caption).foregroundStyle(style.secondary)
                } else if payload.status != "ready",
                          let weeks = payload.coverage?.priorActiveWeeks, let minimum = payload.coverage?.minimumPriorActiveWeeks {
                    Text("前三周已有 \(weeks)/\(minimum) 周有效负荷").font(.caption).foregroundStyle(style.secondary)
                }
            }.monospacedDigit()
        }
    }

    private var tone: BadgeTone {
        switch payload.band {
        case "in_range": .healthy
        case "elevated": .warning
        default: .neutral
        }
    }

    private func scale(_ ratio: Double) -> some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let maximum = max(2, ratio)
            let safeStart = width * 0.8 / maximum
            let safeWidth = width * 0.5 / maximum
            let marker = min(max(3, width * ratio / maximum), max(3, width - 3))
            ZStack(alignment: .leading) {
                Capsule().fill(style.line).frame(height: 8)
                Capsule().fill(style.ink.opacity(0.35)).frame(width: safeWidth, height: 8).offset(x: safeStart)
                RoundedRectangle(cornerRadius: 2)
                    .fill(payload.band == "elevated" ? Color(hex: style.dark ? 0xFBBF24 : 0x9A5204) : style.ink)
                    .frame(width: 6, height: 16).offset(x: marker - 3)
            }.frame(height: 16)
        }.frame(height: 16)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("训练负荷比 \(ratio.formatted(.number.precision(.fractionLength(2))))，适宜带 0.8 至 1.3，\(payload.bandLabel)")
    }
}

struct WorkoutHRZonesView: View {
    @Environment(\.palette) private var style
    let workout: WorkoutRow
    let hideScores: Bool
    let preferences: MemberPreferences?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("心率区间").font(.headline)
                let zonesMethod = "Zone 1–5 对应最大心率的 50%、60%、70%、80% 与 90% 起点。每个采样区间最多计 120 秒。"
                InfoButton(title: hideScores ? "心率区间" : "心率区间与非线性负荷",
                           text: hideScores ? zonesMethod : zonesMethod + "按区间加权汇总分钟，再做对数压缩。")
            }
            if let minutes = workout.hrZonesMinutes {
                let zones = (1...5).map { minutes["zone_\($0)"] }
                let total = zones.compactMap { $0 }.reduce(0, +)
                if total > 0 { stackedBar(zones, total: total) }
                else if zones.contains(0) { StatusBadge(text: "○ 实测为 0") }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 5), spacing: 8) {
                    ForEach(Array(zones.enumerated()), id: \.offset) { index, value in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 5) {
                                Circle().fill(style.hrZone(index + 1)).frame(width: 7, height: 7)
                                Text("Z\(index + 1)").font(.caption.weight(.semibold))
                            }
                            Text(value.map { "\(formatNumber($0)) 分钟" } ?? "—").font(.caption)
                            if let value, total > 0 {
                                Text((value / total).formatted(.percent.precision(.fractionLength(0))))
                                    .font(.caption2).foregroundStyle(style.secondary)
                            }
                        }.accessibilityElement(children: .combine)
                    }
                }
                if let minutes = workout.trainingCoverage?.coveredMinutes {
                    Text("心率覆盖 \(formatNumber(minutes)) 分钟\(workout.estimatedHrMax == true ? " · 最大心率按年龄估算" : "")")
                        .font(.caption).foregroundStyle(style.secondary)
                }
            } else {
                let needsPreference = preferences != nil && preferences?.maxHrOverride == nil && preferences?.ageYears == nil
                Text(needsPreference ? "可在家庭与管控设置年龄或最大心率以计算区间。" : "这次训练的心率采样不足，暂无区间分布。")
                    .font(.callout).foregroundStyle(style.secondary)
            }
            if !hideScores, workout.trainingLoad != nil || workout.workoutEffortScore != nil {
                HStack(spacing: 16) {
                    if let load = workout.trainingLoad { Text("对数负荷 \(formatNumber(load)) AU") }
                    if let effort = workout.workoutEffortScore { Text("主观努力度 \(formatNumber(effort))") }
                }.font(.callout)
            }
        }.monospacedDigit()
    }

    private func stackedBar(_ zones: [Double?], total: Double) -> some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                ForEach(Array(zones.enumerated()), id: \.offset) { index, value in
                    if let value, value > 0 {
                        Rectangle().fill(style.hrZone(index + 1)).frame(width: geometry.size.width * value / total)
                    }
                }
            }.clipShape(Capsule())
        }.frame(height: 12)
            .overlay(Capsule().strokeBorder(style.line, lineWidth: style.borderWidth))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("心率区间分钟分布，" + zones.enumerated().map { index, value in
                "区间 \(index + 1) " + (value.map { "\(formatNumber($0)) 分钟" } ?? "暂无数据")
            }.joined(separator: "，"))
    }
}
