import SwiftUI
import UIKit

private enum DailyRoute: Hashable {
    case readiness, advice, records(HealthDataGroup), workout(String), timeline, trends, trend(String), week, source
}

struct DailyHealthView: View {
    @ObservedObject var model: AppModel
    @StateObject private var data = DailyViewModel()
    @Environment(\.scenePhase) private var scenePhase
    @Binding var selection: DailyDateSelection
    private var requestedDate: Date { selection.date() }
    private var selectedDate: Date { data.displayedDate ?? requestedDate }
    @State private var calendarPresented = false
    @State private var rangePresented = false
    @State private var accessPresented = false
    @AppStorage("daily.hide-scores") private var hideScores = false
    @AppStorage("daily.goal.sleep") private var sleepGoal = 5.0
    @AppStorage("daily.goal.steps") private var stepsGoal = 5.0
    @AppStorage("daily.goal.aerobic") private var aerobicGoal = 150.0
    @AppStorage("daily.goal.strength") private var strengthGoal = 2.0
    private let background = Color(red: 0.975, green: 0.976, blue: 0.955)
    private var dateKey: String { DailyHealthDates.key(selectedDate) }
    private var day: DailyAnalysisDay? { data.groups == model.selectedGroups ? data.remote.day(dateKey) : nil }
    private var scoresHidden: Bool { hideScores || data.remote.projection?.hide_scores_mode == true }
    private var today: Bool { Calendar.current.isDateInToday(selectedDate) }
    private var earliestDate: Date { Calendar.current.date(byAdding: .day, value: -59, to: Calendar.current.startOfDay(for: Date()))! }
    private var requestID: String {
        [DailyHealthDates.key(requestedDate), model.selectedGroups.map(\.rawValue).sorted().joined(separator: ","), String(hideScores),
         String(model.syncState.isPaused), String(model.syncState.isPaired), model.dailyCacheGeneration.uuidString,
         String(model.syncState.relayCommittedCount), String(model.dailyCanRead), String(scenePhase == .active)].joined(separator: "|")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    header
                    weekStrip
                    if scenePhase == .active && model.dailyCanRead {
                        if let local = data.local, local.isSynthetic {
                            Label("合成数据 · 仅用于演示", systemImage: "testtube.2")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        readinessCard
                        adviceCard
                        recordsSection
                        trendsCard
                        weekCard
                        NavigationLink(value: DailyRoute.source) {
                            Label("记录和分析来自哪里？", systemImage: "info.circle")
                                .font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity)
                        }.padding(.vertical, 8)
                    } else {
                        Label("解锁并打开 App 后查看健康记录", systemImage: "lock")
                            .foregroundStyle(.secondary).dailyCard()
                    }
                }.padding(20).privacySensitive()
            }
            .background(background)
            .navigationBarHidden(true)
            .navigationDestination(for: DailyRoute.self) { route in
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) { destination(route) }.padding(20).privacySensitive()
                }
                .background(background)
                .navigationTitle(title(route))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.visible, for: .navigationBar)
            }
            .refreshable {
                guard scenePhase == .active, model.dailyCanRead else { return }
                await data.load(model: model, date: requestedDate, hideScores: hideScores, refresh: true).value
            }
            .sheet(isPresented: $calendarPresented) {
                NavigationStack {
                    VStack(spacing: 20) {
                        DatePicker("选择日期", selection: Binding(get: { requestedDate }, set: { selection.choose($0) }), in: earliestDate...Date(), displayedComponents: .date)
                            .datePickerStyle(.graphical)
                        Text("可查看近 60 天。本机记录以 Apple 健康当前可见范围为准。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }.padding().navigationTitle("查看每日记录")
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { calendarPresented = false } } }
                }.presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $rangePresented) { HealthReadingRange(model: model) }
            .sheet(isPresented: $accessPresented, onDismiss: {
                guard scenePhase == .active, model.dailyCanRead else { return }
                data.load(model: model, date: requestedDate, hideScores: hideScores)
            }) {
                DailyAccessView(model: model)
            }
        }
            .task(id: requestID) {
                guard !Task.isCancelled else { return }
                guard scenePhase == .active, model.dailyCanRead else { data.conceal(); return }
                data.load(model: model, date: requestedDate, hideScores: hideScores)
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(60)) } catch { return }
                    guard scenePhase == .active, model.dailyCanRead else { return }
                    data.load(model: model, date: requestedDate, hideScores: hideScores)
                }
            }
            .onChange(of: scenePhase) { _, phase in if phase != .active { data.conceal() } }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in data.conceal() }
            .onDisappear { data.conceal() }
            .overlay {
                if scenePhase != .active {
                    background.ignoresSafeArea()
                        .overlay { Label("每日健康", systemImage: "lock").foregroundStyle(.secondary) }
                }
            }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center) {
                Text("每日健康").font(.system(size: 29, weight: .bold)).accessibilityIdentifier("daily-title")
                Spacer(minLength: 4)
                Menu {
                    Toggle("隐藏评分", isOn: $hideScores)
                    Button("读取范围", systemImage: "slider.horizontal.3") { rangePresented = true }
                    Button("Mac 分析授权", systemImage: "lock.shield") { accessPresented = true }
                } label: {
                    Image(systemName: "ellipsis").font(.title3).frame(width: 44, height: 44)
                }.accessibilityLabel("每日健康选项").accessibilityIdentifier("daily-options")
            }
            HStack {
                Button { calendarPresented = true } label: {
                    HStack(spacing: 8) {
                        Text(DailyHealthDates.display(selectedDate, format: "M月d日 EEEE")).font(.subheadline.weight(.medium))
                        Image(systemName: "chevron.down").font(.caption.weight(.semibold))
                    }
                }.accessibilityIdentifier("daily-calendar")
                Spacer()
                if !today {
                    Button("回到今天", systemImage: "arrow.uturn.backward") { selection.choose(Date()) }
                        .font(.caption).accessibilityIdentifier("daily-today")
                }
            }
        }
    }

    private var weekStrip: some View {
        let calendar = Calendar.current
        let offset = (calendar.component(.weekday, from: selectedDate) + 5) % 7
        let monday = calendar.date(byAdding: .day, value: -offset, to: selectedDate)!
        return HStack(spacing: 2) {
            ForEach(0..<7) { index in
                let date = calendar.date(byAdding: .day, value: index, to: monday)!
                let selected = calendar.isDate(date, inSameDayAs: selectedDate)
                Button { selection.choose(date) } label: {
                    VStack(spacing: 6) {
                        Text(["一", "二", "三", "四", "五", "六", "日"][index]).font(.caption2)
                        Text(DailyHealthDates.display(date, format: "d")).font(.body.weight(.semibold))
                    }.frame(maxWidth: .infinity).padding(.vertical, 13)
                        .foregroundStyle(selected ? .white : .primary)
                        .background(selected ? Color.black : .clear, in: Capsule())
                }.buttonStyle(.plain)
                    .disabled(date > Date() || date < earliestDate)
                    .accessibilityLabel(DailyHealthDates.display(date, format: "M月d日 EEEE"))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("daily-date-\(index)")
            }
        }
    }

    private var readinessCard: some View {
        NavigationLink(value: DailyRoute.readiness) {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(today ? "今日准备度" : "当日准备度").font(.subheadline)
                    Text(day?.readiness?.action_label ?? readinessMessage).font(.system(size: 26, weight: .semibold))
                    Text(day?.readiness != nil ? "与自己的近期记录比较" : availabilityMessage)
                        .font(.footnote).foregroundStyle(.secondary)
                    if let day { Text(macTime(day)).font(.caption2).foregroundStyle(.secondary) }
                }.frame(maxWidth: .infinity, alignment: .leading)
                if let score = day?.readiness?.score, !scoresHidden {
                    ZStack {
                        Circle().stroke(.black.opacity(0.08), lineWidth: 7)
                        Circle().trim(from: 0, to: min(1, max(0, score / 10))).stroke(.black, style: StrokeStyle(lineWidth: 7, lineCap: .round)).rotationEffect(.degrees(-90))
                        VStack(spacing: 2) { Text(DailyHealthKitReader.number(score)).font(.title.weight(.semibold)); Text("/ 10").font(.caption2) }
                    }.frame(width: 84, height: 84).accessibilityElement(children: .combine)
                } else { Image(systemName: "leaf").font(.system(size: 36, weight: .light)).padding(6) }
            }.padding(22).background(BridgeStyle.selected.opacity(0.7), in: RoundedRectangle(cornerRadius: 25))
        }.buttonStyle(.plain).accessibilityIdentifier("daily-readiness")
    }
    private var readinessMessage: String {
        if !model.selectedGroups.isSuperset(of: [.sleep, .heart]) { return "调整读取范围" }
        switch data.remote.state {
        case "loading": return "正在读取准备度…"
        case "waiting", "updating": return "等待 Mac 更新"
        case "expired": return "分析已过期"
        case "historyFailed": return "历史更新失败"
        case "denied": return "分析授权不可用"
        default: return "准备度待更新"
        }
    }
    private var availabilityMessage: String {
        if !model.selectedGroups.isSuperset(of: [.sleep, .heart]) { return "睡眠与心率组共同用于准备度分析" }
        switch data.remote.state {
        case "loading": return "正在核对本机保存的分析"
        case "expired": return "离线授权已到期，连接后获取新摘要"
        case "denied": return "可在 Mac 检查本人设备的分析授权"
        case "offline": return "连接暂不可用，仍可查看本机记录"
        case "empty": return "所选日期暂无已发布的分析"
        case "historyFailed": return "历史分析暂不可用，可在 Mac 查看发布状态"
        case "waiting", "updating": return "本机记录可先查看，分析由 Mac 更新"
        default: return "在 Mac 为本机开通后查看个人分析"
        }
    }

    private var advice: DailyAdvice? { day?.advice(events: data.local?.events ?? []) }

    @ViewBuilder private var adviceCard: some View {
        if !scoresHidden {
            switch advice {
            case .brief(let brief):
                NavigationLink(value: DailyRoute.advice) {
                    VStack(alignment: .leading, spacing: 12) {
                        Label(brief.slot == "morning_outlook" ? "晨间展望" : "晚间复盘", systemImage: "sparkles").font(.caption)
                        Text(brief.title).font(.headline)
                        Text(brief.summary).font(.subheadline).lineLimit(3).foregroundStyle(.secondary)
                    }.dailyCard()
                }.buttonStyle(.plain)
            case .bedtime(let bedtime):
                NavigationLink(value: DailyRoute.advice) {
                    VStack(alignment: .leading, spacing: 12) {
                        Label("作息建议 · Mac", systemImage: "moon").font(.caption)
                        Text("参考入睡时段 \(bedtime)").font(.headline)
                        Text("根据近期睡眠记录计算，可结合实际安排调整。").font(.subheadline).foregroundStyle(.secondary)
                    }.dailyCard()
                }.buttonStyle(.plain)
            case .workout(let id):
                NavigationLink(value: DailyRoute.workout(id)) {
                    VStack(alignment: .leading, spacing: 12) {
                        Label("训练小结 · Mac", systemImage: "figure.run").font(.caption)
                        Text("当日训练分析已更新").font(.headline)
                        Text("查看心率区间和近期负荷，结合体感安排接下来的活动。").font(.subheadline).foregroundStyle(.secondary)
                    }.dailyCard()
                }.buttonStyle(.plain)
            case nil: EmptyView()
            }
        }
    }
    private var recordsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionTitle(today ? "今日记录" : "当日记录", subtitle: "本机 Apple 健康")
            if data.loading && data.local == nil { ProgressView("正在读取可见记录…").padding(.vertical, 12) }
            if data.localFailed { Label("读取暂未完成，下拉重试", systemImage: "exclamationmark.circle").font(.footnote) }
            VStack(spacing: 0) {
                ForEach(HealthDataGroup.displayOrder.filter { model.selectedGroups.contains($0) }, id: \.self) { group in
                    NavigationLink(value: DailyRoute.records(group)) {
                        HStack(spacing: 12) {
                            Image(systemName: group.systemImage).frame(width: 30).font(.title3)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(group.displayName).font(.subheadline.weight(.semibold))
                                Text(groupSummary(group)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                        }.padding(.vertical, 17)
                    }.buttonStyle(.plain).accessibilityIdentifier("daily-group-\(group.rawValue)")
                    if group != HealthDataGroup.displayOrder.filter({ model.selectedGroups.contains($0) }).last { Divider() }
                }
            }.padding(.horizontal, 18).background(.white, in: RoundedRectangle(cornerRadius: 22))
            if model.selectedGroups.isEmpty { Text("可从读取范围选择需要查看的数据。").font(.footnote).foregroundStyle(.secondary) }
            if let local = data.local { Text("本机读取于 \(DailyHealthDates.display(local.readAt, format: "HH:mm"))").font(.caption2).foregroundStyle(.secondary) }
            NavigationLink(value: DailyRoute.timeline) { Label("查看当日时间线", systemImage: "clock").font(.footnote) }
                .accessibilityIdentifier("daily-timeline")
        }
    }
    private func groupSummary(_ group: HealthDataGroup) -> String {
        guard let local = data.local else { return "等待可见记录" }
        if local.restrictedGroups.contains(group) { return "部分历史记录受系统读取范围限制" }
        if local.failedGroups.contains(group) { return "部分数据读取失败，可下拉重试" }
        let visible = local.metrics[group, default: []].filter { $0.value != nil }.prefix(2)
        return visible.isEmpty ? "暂无可见记录" : visible.map { "\($0.title) \(display($0.value)) \($0.unit)" }.joined(separator: " · ")
    }

    @ViewBuilder private var trendsCard: some View {
        if let day, !day.trends.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                sectionTitle("健康趋势", subtitle: "Mac 分析")
                NavigationLink(value: DailyRoute.trends) {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack { Text(trendSummary(day.trends)).font(.headline); Spacer(); Image(systemName: "chevron.right").font(.caption) }
                        Text("近 30 天与此前 90 天相比").font(.caption).foregroundStyle(.secondary)
                        ForEach(Array(day.trends.prefix(2))) { trend in
                            HStack { Text(trend.label); Spacer(); Text(trend.directionLabel).foregroundStyle(.secondary) }.font(.subheadline)
                        }
                    }.dailyCard()
                }.buttonStyle(.plain).accessibilityIdentifier("daily-trends")
            }
        }
    }
    @ViewBuilder private var weekCard: some View {
        if let week = day?.week {
            VStack(alignment: .leading, spacing: 14) {
                sectionTitle(today ? "本周进度" : "该周进度", subtitle: "Mac 分析")
                NavigationLink(value: DailyRoute.week) {
                    VStack(alignment: .leading, spacing: 16) { Text("每周目标").font(.headline); weekProgress(week.current) }.dailyCard()
                }.buttonStyle(.plain).accessibilityIdentifier("daily-week")
            }
        }
    }

    @ViewBuilder private func destination(_ route: DailyRoute) -> some View {
        if scenePhase != .active || !model.dailyCanRead { Label("解锁后查看", systemImage: "lock") }
        else {
            switch route {
            case .readiness: readinessDetails
            case .advice: adviceDetails
            case .records(let group):
                if model.selectedGroups.contains(group) { recordDetails(group) }
                else { Text("该组已关闭，可在读取范围重新选择。").foregroundStyle(.secondary) }
            case .workout(let id): workoutDetails(id)
            case .timeline: timelineDetails
            case .trends: trendsDetails
            case .trend(let key):
                if let trend = day?.trends.first(where: { $0.key == key }) { trendDetails(trend) }
                else { Text("当前暂无可见趋势").foregroundStyle(.secondary) }
            case .week: weekDetails
            case .source: sourceDetails
            }
        }
    }
    private var readinessDetails: some View {
        VStack(alignment: .leading, spacing: 24) {
            Text(day?.readiness?.action_label ?? readinessMessage).font(.largeTitle.weight(.semibold))
            Text(day.map(macTime) ?? availabilityMessage).font(.footnote).foregroundStyle(.secondary)
            if let readiness = day?.readiness {
                if let score = readiness.score, !scoresHidden { Text("\(display(score)) / 10").font(.system(size: 44, weight: .semibold)) }
                if !scoresHidden {
                    sectionTitle("主要影响因素")
                    ForEach(readiness.factors) { factor in
                        VStack(alignment: .leading, spacing: 10) {
                            HStack { Text(factor.label).font(.headline); Spacer(); Text("\(display(factor.value)) \(factor.unit ?? "")") }
                            HStack { Text("平时 \(display(factor.baseline)) \(factor.unit ?? "")"); Spacer(); Text(factor.bandLabel) }.font(.caption).foregroundStyle(.secondary)
                            Text("近 28 天内有效基线 \(display(factor.days)) 天").font(.caption2).foregroundStyle(.secondary)
                        }.dailyCard()
                    }
                    if !readiness.series.isEmpty {
                        VStack(alignment: .leading, spacing: 14) {
                            Text("每日准备度 · Mac").font(.headline)
                            HStack(alignment: .bottom, spacing: 12) {
                                ForEach(readiness.series) { point in
                                    VStack { if let score = point.score { Text(display(score)).font(.caption2); RoundedRectangle(cornerRadius: 4).fill(.black).frame(height: max(2, score * 7)) }; Text(String(point.date.suffix(2))).font(.caption2) }.frame(maxWidth: .infinity)
                                }
                            }.frame(height: 110, alignment: .bottom)
                        }.dailyCard()
                    }
                } else { Text("已隐藏数值评分和依据。你仍可查看状态与本机健康记录。").font(.subheadline).foregroundStyle(.secondary) }
            } else {
                Text("Mac 使用所选日期前 28 天的个人记录作为基线。至少两个核心因子就绪后才提供准备度。数据不足时显示校准或缺测状态。")
                Button("Mac 分析授权") { accessPresented = true }.buttonStyle(BridgeButtonStyle(secondary: true))
            }
            Text("仅供日常健康管理参考。记录不完整时，评估也可能变化。").font(.footnote).foregroundStyle(.secondary)
        }
    }
    private var adviceDetails: some View {
        VStack(alignment: .leading, spacing: 20) {
            if !scoresHidden {
                ForEach(day?.briefs ?? []) { brief in
                    VStack(alignment: .leading, spacing: 14) {
                        Text(brief.slot == "morning_outlook" ? "晨间展望" : "晚间复盘").font(.caption).foregroundStyle(.secondary)
                        Text(brief.title).font(.title2.weight(.semibold))
                        Text(brief.summary)
                        Text("归档于 \(DailyHealthDates.display(Date(timeIntervalSince1970: brief.archived_at), format: "M月d日 HH:mm"))").font(.caption2).foregroundStyle(.secondary)
                    }.dailyCard()
                }
            }
            if !scoresHidden, case .workout(let id) = advice {
                NavigationLink("查看当日训练分析", value: DailyRoute.workout(id))
            }
            if !scoresHidden, case .bedtime(let bedtime) = advice {
                Text("参考入睡时段 \(bedtime)").font(.title2.weight(.semibold))
                Text("由 Mac 根据近期睡眠记录计算。作息发生变化时，可结合实际安排调整。").foregroundStyle(.secondary)
            }
            if scoresHidden || advice == nil {
                Text("暂无可见建议。简报默认关闭，可在 Mac 单独授权。").foregroundStyle(.secondary)
            }
        }
    }
    private func recordDetails(_ group: HealthDataGroup) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(DailyHealthDates.display(selectedDate, format: "M月d日")).font(.footnote).foregroundStyle(.secondary)
            Text("本机 Apple 健康").font(.caption.weight(.medium)).foregroundStyle(.secondary)
            ForEach(data.local?.metrics[group] ?? []) { metric in
                VStack(alignment: .leading, spacing: 10) {
                    Text(metric.title).font(.headline)
                    Text(metric.value == nil ? "暂无可见记录" : "\(display(metric.value)) \(metric.unit)").font(.title2.weight(.medium))
                    if let minimum = metric.minimum, let maximum = metric.maximum, minimum != maximum {
                        Text("当日范围 \(display(minimum))–\(display(maximum)) \(metric.unit)").font(.caption).foregroundStyle(.secondary)
                    }
                    if let measuredAt = metric.measuredAt { Text("测量于 \(DailyHealthDates.display(measuredAt, format: "HH:mm"))").font(.caption).foregroundStyle(.secondary) }
                }.dailyCard()
            }
            if let first = data.local?.metrics[group]?.first {
                DailyLocalHistoryChart(model: model, date: selectedDate, group: group, metricID: first.id,
                    title: first.title, unit: first.unit, current: first.value)
            }
            if group == .activity {
                let workouts = (data.local?.events ?? []).filter { $0.group == .activity }
                if !workouts.isEmpty {
                    sectionTitle("体能训练")
                    ForEach(workouts) { workout in
                        NavigationLink(value: DailyRoute.workout(workout.id)) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(workout.title).font(.headline)
                                Text(workout.detail).font(.subheadline).foregroundStyle(.secondary)
                            }.dailyCard()
                        }.buttonStyle(.plain)
                    }
                }
            }
            if group == .sleep {
                if !(data.local?.sleepStages.isEmpty ?? true) {
                    sectionTitle("可见睡眠分期")
                    ForEach(["核心", "深睡", "快速眼动", "清醒"], id: \.self) { stage in
                        if let minutes = data.local?.sleepStages[stage] { valueRow(stage, "\(display(minutes)) 分钟") }
                    }
                }
                if data.local?.sleepStages.isEmpty ?? true {
                    Text("当前可见记录不足以展示互不重叠的睡眠分期。").font(.footnote).foregroundStyle(.secondary)
                }
                if let sleep = day?.sleep {
                    sectionTitle("Mac 睡眠分析")
                    if let value = sleep.efficiency, !scoresHidden { valueRow("睡眠效率", "\(display(value)) %") }
                    if let value = sleep.debt_hours, !scoresHidden { valueRow("近 7 天睡眠欠缺", "\(display(value)) 小时") }
                    if let value = sleep.bedtime { valueRow("建议入睡窗", value) }
                }
            }
            if data.local?.restrictedGroups.contains(group) == true { Text("此日期的部分记录受 Apple 健康读取范围限制。").font(.footnote).foregroundStyle(.secondary) }
            if data.local?.failedGroups.contains(group) == true { Text("部分查询未完成，可返回后下拉重试。").font(.footnote).foregroundStyle(.secondary) }
            if data.local?.metrics[group]?.isEmpty ?? true { Text("所选日期暂无可见记录。").foregroundStyle(.secondary) }
            Text("没有记录不能说明未授权或未佩戴设备。这里仅显示所选日期内可见的记录。").font(.footnote).foregroundStyle(.secondary)
        }
    }
    private func workoutDetails(_ id: String) -> some View {
        VStack(alignment: .leading, spacing: 22) {
            if let event = data.local?.events.first(where: { $0.id == id && $0.group == .activity }) {
                Text(event.title).font(.largeTitle.weight(.semibold))
                Text(event.detail).font(.title3)
                Text(DailyHealthDates.display(event.date, format: "M月d日 HH:mm")).font(.footnote).foregroundStyle(.secondary)
                if let duration = event.durationMinutes { valueRow("训练时长", "\(display(duration)) 分钟") }
                if let energy = event.energyKcal { valueRow("活动能量", "\(display(energy)) 千卡") }
                if let distance = event.distanceMeters { valueRow("训练距离", "\(display(distance)) 米") }
                if model.selectedGroups.contains(.heart), let workout = day?.workouts.first(where: {
                    UUID(uuidString: $0.external_uuid) == UUID(uuidString: id)
                }), UUID(uuidString: id) != nil {
                    sectionTitle("Mac 训练分析")
                    if let zones = workout.zones {
                        ForEach(Array(zones.enumerated()), id: \.offset) { index, minutes in
                            valueRow("心率区间 \(index + 1)", "\(display(minutes)) 分钟")
                        }
                    }
                    if !scoresHidden {
                        if let load = workout.load { valueRow("训练负荷", display(load)) }
                        if let acwr = workout.acwr { valueRow("7 / 28 天负荷比", display(acwr)) }
                    }
                } else { Text("可关联的 Mac 训练分析尚未就绪。这里先显示本机记录。").font(.footnote).foregroundStyle(.secondary) }
            } else if data.loading { ProgressView("正在读取训练记录…") }
            else { Text("当前暂无可见训练记录").foregroundStyle(.secondary) }
        }
    }
    private var timelineDetails: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("仅列出有明确时间的本机记录").font(.footnote).foregroundStyle(.secondary)
            ForEach(data.local?.events ?? []) { event in
                HStack(alignment: .top, spacing: 16) {
                    VStack(spacing: 5) { Circle().fill(.black).frame(width: 7, height: 7); Rectangle().fill(.black.opacity(0.15)).frame(width: 1).frame(minHeight: 48) }.frame(width: 10)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(DailyHealthDates.display(event.date, format: "M月d日 HH:mm")).font(.caption).foregroundStyle(.secondary)
                        Text(event.title).font(.headline)
                        Text(event.detail).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
            if data.local?.events.isEmpty ?? true { ContentUnavailableView("没有可展示的时段", systemImage: "clock", description: Text("步数和心率等连续记录可按组查看。")) }
        }
    }
    private var trendsDetails: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("近 30 天与此前 90 天相比").font(.title2.weight(.semibold))
            ForEach(day?.trends ?? []) { trend in
                NavigationLink(value: DailyRoute.trend(trend.key)) {
                    HStack { Text(trend.label).font(.headline); Spacer(); Text(trend.directionLabel).font(.subheadline).foregroundStyle(.secondary); Image(systemName: "chevron.right").font(.caption) }.dailyCard()
                }.buttonStyle(.plain)
            }
            Text("由 Mac 按所选日期计算。仅与自己的历史记录比较，缺失数据不计为零。").font(.footnote).foregroundStyle(.secondary)
        }
    }
    private func trendDetails(_ trend: DailyTrend) -> some View {
        VStack(alignment: .leading, spacing: 22) {
            Text(trend.label).font(.title.weight(.semibold))
            Text(trend.directionLabel).font(.headline)
            if !scoresHidden {
                valueRow("近 30 天", "\(display(trend.recent)) \(trend.unit ?? "")")
                valueRow("此前 90 天", "\(display(trend.previous)) \(trend.unit ?? "")")
            }
            Text("有效记录 · 近期 \(display(trend.recent_days)) 天，此前 \(display(trend.previous_days)) 天").font(.footnote).foregroundStyle(.secondary)
            if let level = trend.level { Text(level).font(.subheadline) }
        }
    }
    private var weekDetails: some View {
        VStack(alignment: .leading, spacing: 24) {
            if let week = day?.week {
                sectionTitle("本周截至所选日")
                VStack(spacing: 20) { weekProgress(week.current) }.dailyCard()
                sectionTitle("上一完整周")
                VStack(spacing: 20) { weekProgress(week.previous) }.dailyCard()
                if !scoresHidden {
                    DisclosureGroup("调整每周目标") {
                        VStack(spacing: 16) {
                            Stepper("睡眠达标 \(Int(sleepGoal)) 天", value: $sleepGoal, in: 1...7)
                            Stepper("步数达标 \(Int(stepsGoal)) 天", value: $stepsGoal, in: 1...7)
                            Stepper("有氧运动 \(Int(aerobicGoal)) 分钟", value: $aerobicGoal, in: 15...600, step: 15)
                            Stepper("力量训练 \(Int(strengthGoal)) 次", value: $strengthGoal, in: 1...14)
                            Text("目标仅改变本机进度显示。达标记录和统计口径仍由 Mac 提供。").font(.caption).foregroundStyle(.secondary)
                        }.font(.subheadline).padding(.top, 16)
                    }.dailyCard()
                }
                if let sleep = week.sleep_target_minutes { Text("睡眠达标参考每晚 \(display(sleep)) 分钟").font(.caption).foregroundStyle(.secondary) }
                if let steps = week.steps_target { Text("步数达标参考每日 \(display(steps)) 步").font(.caption).foregroundStyle(.secondary) }
                ForEach(data.remote.projection?.week_rows ?? []) { row in
                    valueRow(row.local_date, "步数达标 \(display(row.step_days)) 天 · 有氧 \(display(row.zone_minutes)) 分钟")
                }
            } else { Text("当前暂无可见周进度").foregroundStyle(.secondary) }
        }
    }
    private var sourceDetails: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text("本机记录").font(.title2.weight(.semibold))
            Text("来自这部 iPhone 当前可见的 Apple 健康记录。仅在前台按所选日期读取，查看日期不会启动上传或历史回补。")
            Text("Mac 分析").font(.title2.weight(.semibold))
            Text("准备度、健康趋势和周进度由 Mac 根据本人已入库记录计算，加密回传到获准设备。两端的来源、到达时间和覆盖范围可能不同。")
            if let day { Text(macTime(day)).font(.footnote).foregroundStyle(.secondary) }
            if let zone = data.remote.projection?.timezone, zone != TimeZone.current.identifier { Text("Mac 按 \(zone) 归属日期，本机按 \(TimeZone.current.identifier) 显示日期。").font(.footnote).foregroundStyle(.secondary) }
            Text("离线分析从 Mac 签发起最多可用 48 小时。重新下载不会延长期限。简报默认关闭，需单独授权。").font(.footnote).foregroundStyle(.secondary)
            Button("查看读取范围") { rangePresented = true }.buttonStyle(BridgeButtonStyle(secondary: true))
            Button("管理 Mac 分析授权") { accessPresented = true }.buttonStyle(BridgeButtonStyle(secondary: true))
        }
    }
    @ViewBuilder private func weekProgress(_ totals: DailyWeekTotals) -> some View {
        goal("睡眠达标", value: totals.sleep_nights, target: sleepGoal, unit: "天")
        goal("步数达标", value: totals.step_days, target: stepsGoal, unit: "天")
        goal("有氧运动", value: totals.zone_minutes, target: aerobicGoal, unit: "分钟")
        goal("力量训练", value: totals.strength_count, target: strengthGoal, unit: "次")
    }
    @ViewBuilder private func goal(_ name: String, value: Double?, target: Double, unit: String) -> some View {
        if let value {
            VStack(spacing: 8) {
                HStack { Text(name); Spacer(); Text(scoresHidden ? "\(display(value)) \(unit)" : "\(display(value)) / \(display(target)) \(unit)") }.font(.subheadline)
                if !scoresHidden { ProgressView(value: min(value, target), total: target).tint(.black) }
            }
        }
    }
    private func valueRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) { Text(label); Spacer(); Text(value).multilineTextAlignment(.trailing).foregroundStyle(.secondary) }.font(.subheadline).padding(.vertical, 8)
    }
    private func sectionTitle(_ title: String, subtitle: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline) { Text(title).font(.headline); Spacer(); if let subtitle { Text(subtitle).font(.caption2).foregroundStyle(.secondary) } }
    }
    private func display(_ value: Double?) -> String { value.map(DailyHealthKitReader.number) ?? "—" }
    private func macTime(_ day: DailyAnalysisDay) -> String {
        day.input_as_of.map { "Mac 分析截至 " + DailyHealthDates.display(Date(timeIntervalSince1970: $0), format: "M月d日 HH:mm") } ?? "Mac 暂无可用输入记录"
    }
    private func trendSummary(_ trends: [DailyTrend]) -> String {
        let improving = trends.filter { ["accelerating", "improving"].contains($0.direction ?? "") }.count
        let steady = trends.filter { $0.direction == "steady" }.count
        if improving + steady > 0 { return "\(improving) 项向好，\(steady) 项平稳" }
        return "查看各维度的变化"
    }
    private func title(_ route: DailyRoute) -> String {
        switch route {
        case .readiness: "准备度"
        case .advice: "每日建议"
        case .records(let group): group.displayName
        case .workout: "体能训练"
        case .timeline: "当日时间线"
        case .trends, .trend: "健康趋势"
        case .week: "每周进度"
        case .source: "数据来源"
        }
    }
}

private extension View {
    func dailyCard() -> some View {
        frame(maxWidth: .infinity, alignment: .leading).padding(20).background(.white, in: RoundedRectangle(cornerRadius: 22))
    }
}

private struct DailyLocalHistoryChart: View {
    struct Point: Identifiable {
        let date: Date
        let value: Double?
        var id: Date { date }
    }
    @ObservedObject var model: AppModel
    let date: Date
    let group: HealthDataGroup
    let metricID: String
    let title: String
    let unit: String
    let current: Double?
    @State private var points: [Point] = []
    @State private var selected: Date?
    @Environment(\.scenePhase) private var scenePhase
    private var request: String { "\(DailyHealthDates.key(date))|\(model.dailyCacheGeneration)|\(scenePhase == .active)" }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack { Text(title).font(.headline); Spacer(); Text("本机 · 近 7 天").font(.caption).foregroundStyle(.secondary) }
            HStack(alignment: .bottom, spacing: 8) {
                ForEach(points) { point in
                    let maximum = max(1, points.compactMap(\.value).max() ?? 1)
                    Button { selected = point.date } label: {
                        VStack(spacing: 9) {
                            RoundedRectangle(cornerRadius: 4).fill(point.date == selected ? Color.black : Color.black.opacity(0.2))
                                .frame(height: point.value.map { max(3, $0 / maximum * 72) } ?? 0)
                            Text(DailyHealthDates.display(point.date, format: "d")).font(.caption2)
                        }.frame(maxWidth: .infinity, minHeight: 96, alignment: .bottom).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("\(DailyHealthDates.display(point.date, format: "M月d日")) \(point.value.map(DailyHealthKitReader.number) ?? "无可见记录") \(unit)")
                }
            }.frame(height: 100)
            if let point = points.first(where: { $0.date == selected }) {
                HStack { Text(DailyHealthDates.display(point.date, format: "M月d日")); Spacer(); Text(point.value.map { DailyHealthKitReader.number($0) + " " + unit } ?? "暂无可见记录") }.font(.caption).foregroundStyle(.secondary)
            }
        }.dailyCard()
            .task(id: request) {
                points = []
                guard scenePhase == .active, model.dailyCanRead, model.selectedGroups.contains(group) else { return }
                let calendar = Calendar.current
                let earliest = calendar.date(byAdding: .day, value: -59, to: calendar.startOfDay(for: Date()))!
                var pending: [Point] = []
                for offset in -6...0 {
                    guard !Task.isCancelled, let day = calendar.date(byAdding: .day, value: offset, to: date), day >= earliest else { continue }
                    if offset == 0 { pending.append(.init(date: day, value: current)); continue }
                    do {
                        let records = try await model.readDailyLocal(date: day, groups: [group])
                        pending.append(.init(date: day, value: records.metrics[group]?.first(where: { $0.id == metricID })?.value))
                    } catch is CancellationError { return }
                    catch { pending.append(.init(date: day, value: nil)) }
                }
                guard !Task.isCancelled else { return }
                points = pending
                selected = date
            }
            .onChange(of: scenePhase) { _, phase in if phase != .active { points = []; selected = nil } }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in points = []; selected = nil }
    }
}
