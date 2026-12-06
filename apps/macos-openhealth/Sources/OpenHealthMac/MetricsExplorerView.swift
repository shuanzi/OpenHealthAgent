import SwiftUI
import OpenHealthMacCore

struct MetricsExplorerView: View {
    @Environment(\.palette) private var style
    let model: WorkspaceModel
    let compact: Bool
    @State private var selectedChartDate: String?
    private var domains: [(String, String)] {
        let standard = [("activity", "活动与运动"), ("heart", "心率与体能"), ("body", "身体指标")]
        return model.catalog.contains { $0.metricType.isOptional } ? standard + [("optional", "P1 夜间体征与机能")] : standard
    }
    private func catalogItems(for domain: String) -> [MetricCatalogItem] {
        model.catalog.filter { domain == "optional" ? $0.metricType.isOptional : !$0.metricType.isOptional && $0.domain == domain }
    }
    var body: some View {
        let trend = model.trendForQuery
        let samples = model.displayedSamples
        PageHeader(title: "指标探索", subtitle: model.catalog.isEmpty ? "本机已入库的只读记录"
                   : "\(model.catalog.count) 项指标 · 本机已入库的只读记录")
        if compact {
            Picker("指标", selection: Binding(get: { model.selectedMetric }, set: model.selectMetric)) {
                ForEach(domains, id: \.0) { domain in
                    Section(domain.1) { ForEach(catalogItems(for: domain.0)) { item in Text(item.displayName).tag(item.metricType) } }
                }
            }.controlSize(.large)
        }
        HStack(alignment: .top, spacing: 20) {
            if !compact {
                ScrollView {
                    catalog.padding(.bottom, 24)
                }
                .frame(width: 216, height: 644, alignment: .topLeading)
                .defaultScrollAnchor(.top)
            }
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(model.currentCatalogItem?.displayName ?? "指标详情").font(.title2.weight(.semibold))
                        Text(model.currentCatalogItem?.aggregationLabel ?? "").font(.caption).foregroundStyle(style.secondary)
                    }
                    Spacer(); RangePicker(model: model)
                }
                if let explanation = model.currentCatalogItem?.unitExplanation { Text(explanation).font(.caption).foregroundStyle(style.secondary) }
                Card {
                    if trend == nil {
                        ProgressView("正在加载所选指标的趋势…")
                            .frame(maxWidth: .infinity, minHeight: 220)
                    } else if model.showsMetricNoSamplesNotice {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("尚未入库该指标样本").font(.headline)
                            Text("请检查 iPhone HealthBridge 的读取范围。未读到样本不代表数据为零，也不代表读取权限被拒绝。").foregroundStyle(style.secondary)
                        }.frame(maxWidth: .infinity, minHeight: 220, alignment: .center)
                    } else if let trend {
                        VStack(alignment: .leading, spacing: 12) {
                            if model.isLoading { ProgressView("正在刷新指标…").controlSize(.small) }
                            TriStateChart(presentation: model.preparedMetricChart,
                                          kind: trend.chartKind, unit: displayUnit(trend.normalizedUnit, metric: trend.metricType),
                                          selectedDate: $selectedChartDate)
                            if let band = trend.baselineBand {
                                if let low = band.p25, let high = band.p75 {
                                    Text("过去 28 天个人基线四分位区间 \(formatNumber(low))–\(formatNumber(high)) \(displayUnit(trend.normalizedUnit, metric: trend.metricType))")
                                        .font(.caption).foregroundStyle(style.secondary).monospacedDigit()
                                } else if let days = band.observedDays {
                                    Text("基线校准中 · 已观测 \(days) 天").font(.caption).foregroundStyle(style.secondary).monospacedDigit()
                                }
                            }
                            if model.range == .all {
                                Text(trend.metricType == .nightHrvMs ? "趋势图最多展示最近 365 个有效夜间观测日。"
                                     : "趋势图最多展示最近 365 个已入库日，明细表可分页查看全部记录。")
                                    .font(.caption).foregroundStyle(style.secondary)
                            }
                        }
                    }
                }
                if model.selectedMetric == .nightHrvMs {
                    Card(secondary: true) {
                        Text("夜间 HRV 由主睡眠窗口内的 HRV 样本汇总，可在心率变异性中浏览原始样本。")
                            .font(.callout).foregroundStyle(style.secondary)
                    }
                } else {
                    Card {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text("样本明细").font(.headline)
                                if let samples {
                                    Text("可见记录约 \(samples.totalVisibleHint) 条").font(.caption).foregroundStyle(style.secondary)
                                }
                                Spacer()
                                Toggle("显示已删除记录", isOn: Binding(get: { model.deletedSamples }, set: { model.showDeleted($0, for: .samples) })).toggleStyle(.checkbox)
                            }
                            if samples == nil {
                                ProgressView("正在加载样本明细…").frame(maxWidth: .infinity, minHeight: 100)
                            } else {
                                let rows = (samples?.items ?? []).filter { model.deletedSamples || !$0.isDeleted }
                                if rows.isEmpty {
                                    Text("所选范围暂无样本").font(.caption).foregroundStyle(style.tertiary)
                                } else {
                                    sampleTable(rows)
                                }
                            }
                            PageControls(model: model, kind: .samples)
                            Text(scopeNote).font(.caption).foregroundStyle(style.secondary)
                        }
                    }
                }
            }.frame(maxWidth: .infinity)
        }
    }
    private func sampleTable(_ rows: [MetricSampleRow]) -> some View {
        let isShort = rows.count <= 3
        // Allow for the native header and content insets, plus the taller deletion badge.
        let height = isShort ? rows.reduce(CGFloat(43)) { $0 + ($1.isDeleted ? 32 : 24) } : 240
        return Table(rows) {
            TableColumn("本地时间") { row in
                Text(displayTime(row.localStartTime)).help(row.timezoneOffset.map { "UTC\($0)" } ?? "原始时区偏移未记录，显示服务端提供的时间")
            }.width(min: 140, ideal: 155)
            TableColumn("数值") { row in
                HStack {
                    MetricValue(value: TriStateMetricValue(row.value), compact: true).strikethrough(row.isDeleted)
                    if row.isDeleted { StatusBadge(text: "已删除") }
                }
            }.width(min: 95, ideal: 115)
            TableColumn("归一化单位") { Text(displayUnit($0.normalizedUnit, metric: model.selectedMetric)) }.width(min: 70, ideal: 85)
            TableColumn("来源名称") { Text(sourceName($0.sourceName)) }.width(min: 90, ideal: 120)
        }
        .alternatingRowBackgrounds(isShort ? .disabled : .automatic)
        .frame(height: height)
    }

    private var catalog: some View {
        VStack(alignment: .leading, spacing: 20) {
            ForEach(domains, id: \.0) { domain in
                VStack(alignment: .leading, spacing: 6) {
                    Text(domain.1).font(.caption.weight(.semibold)).foregroundStyle(style.secondary).padding(.horizontal, 8)
                    ForEach(catalogItems(for: domain.0)) { item in
                        Button { model.selectMetric(item.metricType) } label: {
                            HStack {
                                Circle().fill(item.hasAnySamples ? style.ink : style.tertiary.opacity(0.3)).frame(width: 5, height: 5)
                                Text(item.displayName).lineLimit(1)
                                Spacer(minLength: 4)
                                Text(item.metric.value.map(formatNumber) ?? "—").font(.caption).foregroundStyle(style.secondary)
                            }.padding(8).frame(minHeight: 36)
                                .background(item.metricType == model.selectedMetric ? style.surface : .clear, in: RoundedRectangle(cornerRadius: 8))
                        }.buttonStyle(.plain).accessibilityAddTraits(item.metricType == model.selectedMetric ? .isSelected : [])
                    }
                }
            }
        }
    }
}
