import SwiftUI
import UIKit

private enum DailyRoute: Hashable {
    case readiness, advice, records(HealthDataGroup), workout(String), timeline, trends, trend(String), week, source
}

struct DailyHealthView: View {
    @ObservedObject var model: AppModel
    @StateObject private var data = DailyViewModel()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    private var large: Bool { typeSize.isAccessibilitySize }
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
                VStack(alignment: .leading, spacing: 8) {
                    header
                    weekStrip
                    if scenePhase == .active && model.dailyCanRead {
                        if let local = data.local, local.isSynthetic {
                            Label("合成数据 · 仅用于演示", systemImage: "testtube.2")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        readinessCard
                        adviceCard
                        trendsBentoSection
                        weekCompactCard
                        recordsLedgerCard
                        sourceFooterLink
                    } else {
                        Label("解锁并打开 App 后查看健康记录", systemImage: "lock")
                            .foregroundStyle(.secondary).dailyCard()
                    }
                }.padding(.horizontal, 16).padding(.vertical, 8).monospacedDigit().privacySensitive()
            }
            .background(background)
            .navigationBarHidden(true)
            .navigationDestination(for: DailyRoute.self) { route in
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) { destination(route) }.padding(16).monospacedDigit().privacySensitive()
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
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                Text("每日健康").font(.system(size: 27, weight: .bold)).accessibilityIdentifier("daily-title")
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
                    VStack(spacing: 1) {
                        Text(["一", "二", "三", "四", "五", "六", "日"][index]).font(.caption2)
                        Text(DailyHealthDates.display(date, format: "d")).font(.subheadline.weight(.semibold))
                    }.frame(maxWidth: .infinity).padding(.vertical, 8).frame(minHeight: 44)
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
            adaptiveRow {
                VStack(alignment: .leading, spacing: 3) {
                    Text(today ? "今日准备度" : "当日准备度").font(.caption)
                    Text(day?.readiness?.action_label ?? readinessMessage).font(large ? .title.bold() : .system(size: 23, weight: .bold))
                    Text(day?.readiness != nil ? "与自己的近期记录比较" : availabilityMessage)
                        .font(.caption).foregroundStyle(DailyInk.heroSecondary)
                    if let day { Text(macTime(day)).font(.caption2).foregroundStyle(DailyInk.heroSecondary) }
                }.frame(maxWidth: .infinity, alignment: .leading)
                if let score = day?.readiness?.score, !scoresHidden {
                    if large {
                        Text(display(score) + " / 10").font(.title2.bold())
                    } else {
                        ZStack {
                            Circle().stroke(.black.opacity(0.08), lineWidth: 6)
                            Circle().trim(from: 0, to: min(1, max(0, score / 10)))
                                .stroke(.black, style: StrokeStyle(lineWidth: 6, lineCap: .round)).rotationEffect(.degrees(-90))
                            VStack(spacing: 0) {
                                Text(display(score)).font(.system(size: 22, weight: .bold))
                                Text("/ 10").font(.system(size: 10.5, weight: .medium))
                            }
                        }.frame(width: 62, height: 62).padding(4).accessibilityElement(children: .combine)
                    }
                } else { Image(systemName: "leaf").font(.system(size: 36, weight: .light)).padding(6) }
            }.padding(.horizontal, 18).padding(.vertical, 13)
                .background(BridgeStyle.selected.opacity(0.7), in: RoundedRectangle(cornerRadius: 22))
        }.buttonStyle(.plain).accessibilityIdentifier("daily-readiness")
    }
    private var readinessMessage: String {
        if !model.selectedGroups.isSuperset(of: [.sleep, .heart]) { return "调整读取范围" }
        if day != nil && day?.readiness == nil { return "调整读取范围" }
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
        if day != nil && day?.readiness == nil { return "当前读取范围未覆盖该综合分析所需的全部分组" }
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
                    HStack(spacing: 10) {
                        RoundedRectangle(cornerRadius: 2).frame(width: 3)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Label(brief.heading, systemImage: "sparkles")
                                Spacer()
                                Text("归档 " + DailyHealthDates.display(Date(timeIntervalSince1970: brief.archived_at), format: "HH:mm"))
                                Image(systemName: "chevron.right")
                            }.font(.caption2).foregroundStyle(DailyInk.muted)
                            Text(brief.title).font(.subheadline.bold()).lineLimit(1)
                            Text(brief.excerpt).font(.caption).lineLimit(2).foregroundStyle(DailyInk.secondary)
                        }
                    }.padding(12).background(.white, in: RoundedRectangle(cornerRadius: 18))
                }.buttonStyle(.plain)
            case .bedtime(let bedtime):
                adviceLink(.advice, title: "参考入睡 \(bedtime)", workout: false)
            case .workout(let id):
                adviceLink(.workout(id), title: workoutTitle(id), workout: true)
            case nil: EmptyView()
            }
        }
    }

    private func matchedWorkout(_ id: String) -> DailyWorkoutAnalysis? {
        guard model.selectedGroups.contains(.heart), let uuid = UUID(uuidString: id) else { return nil }
        return day?.workouts.first { UUID(uuidString: $0.external_uuid) == uuid }
    }

    private func workoutTitle(_ id: String) -> String {
        guard let workout = matchedWorkout(id) else { return "查看训练详情" }
        guard let event = data.local?.events.first(where: { $0.id == id && $0.group == .activity }),
              !event.title.isEmpty else { return workout.updateCaption }
        let duration = event.durationMinutes.map { " \(display($0.rounded())) 分钟" } ?? ""
        return event.title + duration + " · " + workout.updateCaption
    }

    private func adviceLink(_ route: DailyRoute, title: String, workout: Bool) -> some View {
        NavigationLink(value: route) {
            HStack(spacing: 7) {
                Image(systemName: workout ? "figure.run" : "moon.fill")
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(workout ? BridgeStyle.selected : .black)
                    .accessibilityHidden(true)
                    .frame(width: 26, height: 26).background(workout ? .black : DailyInk.subtle, in: Circle())
                Text(title).font(.caption.weight(.semibold)).lineLimit(large ? nil : 1).minimumScaleFactor(0.8)
                Spacer(minLength: 0)
                Text(workout ? "训练分析 ›" : "Mac 作息 ›").font(.caption2).foregroundStyle(DailyInk.secondary)
                    .fixedSize(horizontal: !large, vertical: true)
            }.padding(.horizontal, 12).padding(.vertical, 8)
                .background(.white, in: RoundedRectangle(cornerRadius: 22))
        }.buttonStyle(.plain)
    }

    private var dayName: String { today ? "今日" : "当日" }
    private var weekName: String { today ? "本周" : "该周" }
    private var readTime: String? { data.local.map { DailyHealthDates.display($0.readAt, format: "HH:mm") } }

    private var recordsLedgerCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle(dayName + "完整记录", subtitle: "本机 Apple 健康" + (readTime.map { " · " + $0 } ?? ""))
            if data.loading && data.local == nil { ProgressView("正在读取可见记录…").padding(.vertical, 12) }
            if data.localFailed { Label("读取暂未完成，下拉重试", systemImage: "exclamationmark.circle").font(.footnote) }
            VStack(spacing: 0) {
                ForEach(HealthDataGroup.displayOrder.filter { model.selectedGroups.contains($0) }, id: \.self) { group in
                    NavigationLink(value: DailyRoute.records(group)) {
                        HStack(spacing: 12) {
                            Image(systemName: group.systemImage).frame(width: 30).font(.title3)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(group.displayName).font(.subheadline.weight(.semibold))
                                Text(groupSummary(group)).font(.caption).foregroundStyle(DailyInk.secondary)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 12)
                        .padding(.horizontal, 16)
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityIdentifier("daily-group-\(group.rawValue)")
                    Divider().padding(.horizontal, 16)
                }
                if model.selectedGroups.isEmpty {
                    Text("可从读取范围选择需要查看的数据。").font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 16)
                }
                NavigationLink(value: DailyRoute.timeline) {
                    Label("查看当日时间线", systemImage: "clock").font(.footnote).frame(maxWidth: .infinity, minHeight: 46)
                        .padding(.horizontal, 16).contentShape(Rectangle())
                }.accessibilityIdentifier("daily-timeline")
            }.background(.white, in: RoundedRectangle(cornerRadius: 18))
        }.padding(.top, 10)
    }

    private func groupSummary(_ group: HealthDataGroup) -> String {
        guard let local = data.local, !data.localFailed else { return localRead.notice(group) ?? "等待可见记录" }
        if local.restrictedGroups.contains(group) { return "部分历史记录受系统读取范围限制" }
        if local.failedGroups.contains(group) { return "部分数据读取失败，可下拉重试" }
        if group == .sleep, let minutes = localRead.value(.sleep, "sleep_minutes") { return "实际睡眠 " + DailyFormatters.duration(minutes) }
        let visible = local.metrics[group, default: []].filter { $0.value != nil }.prefix(2)
        return visible.isEmpty ? "暂无可见记录" : visible.map { "\($0.title) \(display($0.value)) \($0.unit)" }.joined(separator: " · ")
    }

    private var localRead: DailyLocalPresentation {
        DailyLocalPresentation(records: data.local, loading: data.loading, failed: data.localFailed)
    }

    private var sourceFooterLink: some View {
        NavigationLink(value: DailyRoute.source) {
            Label("记录和分析来自哪里？", systemImage: "info.circle")
                .font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity)
        }.padding(.vertical, 8)
    }

    @ViewBuilder private var trendsBentoSection: some View {
        if let day {
            VStack(alignment: .leading, spacing: 10) {
                let aligned = model.selectedGroups.isSuperset(of: HealthDataGroup.coreGroups)
                adaptiveRow {
                    Text("健康趋势").font(.headline)
                    if !day.trends.isEmpty {
                        if !large { Spacer(minLength: 0) }
                        NavigationLink(value: DailyRoute.trends) {
                            TrendSummary(trends: day.trends, chevron: true)
                        }.buttonStyle(.plain).accessibilityIdentifier("daily-trends")
                    }
                }
                if day.trends.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(aligned ? "当前本机读取范围与 Mac 分析范围未完全对齐，综合趋势已按隐私规则收起" :
                            "开启活动、睡眠、心率与身体四项读取范围后可查看六维健康趋势")
                        adaptiveRow {
                            Button("读取范围") { rangePresented = true }
                            if aligned { Button("Mac 分析授权") { accessPresented = true } }
                        }.buttonStyle(.bordered)
                    }.font(.subheadline).dailyCard()
                } else {
                    let main = ["sleep_rhythm", "daily_activity", "resting_cardiovascular", "aerobic_fitness"]
                    let slow = ["strength_maintenance", "body_composition"]
                    let primary = main.compactMap { key in day.trends.first { $0.key == key } }
                    let secondary = slow.compactMap { key in day.trends.first { $0.key == key } }
                    matrix(primary) { trend in
                        NavigationLink(value: DailyRoute.trend(trend.key)) {
                            DailyBentoTrendTile(trend: trend, tile: tile(trend), hidden: scoresHidden)
                        }.buttonStyle(.plain).accessibilityIdentifier("daily-trend-card-\(trend.key)")
                    }
                    if !secondary.isEmpty {
                        VStack(spacing: 0) {
                            ForEach(secondary) { trend in
                                if trend.key != secondary.first?.key { Divider() }
                                NavigationLink(value: DailyRoute.trend(trend.key)) {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Label(trend.label, systemImage: trend.icon).font(.subheadline.weight(.semibold))
                                            Text(slowSummary(trend)).font(.caption2).foregroundStyle(DailyInk.secondary)
                                                .minimumScaleFactor(0.9)
                                        }
                                        Spacer(minLength: 0)
                                        DirectionPill(trend: trend)
                                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(DailyInk.muted)
                                    }.padding(.vertical, 11)
                                }.buttonStyle(.plain).accessibilityIdentifier("daily-trend-card-\(trend.key)")
                            }
                        }.padding(.horizontal, 14).background(.white, in: RoundedRectangle(cornerRadius: 18))
                    }
                    Text((readTime.map { "本机实况读取于 \($0) · " } ?? "") + macTime(day))
                        .font(.caption2).foregroundStyle(DailyInk.muted).frame(maxWidth: .infinity)
                }
            }.padding(.top, 6)
        }
    }

    private func slowSummary(_ trend: DailyTrend) -> String {
        let current: String
        if trend.key == "strength_maintenance" {
            if let count = day?.week?.current.strength_count {
                current = scoresHidden ? "\(weekName)已记录 \(display(count)) 次" : "\(weekName) \(display(count))/\(display(strengthGoal)) 次"
            } else { current = weekName + "暂无记录" }
        } else {
            current = localRead.weightSummary(day: dayName)
        }
        return scoresHidden ? current : current + " · " + trend.footer
    }

    private var sleepFactor: DailyFactor? { day?.readiness?.factors.first { $0.key == "sleep" } }
    private var restingFactor: DailyFactor? {
        day?.readiness?.factors.first { ["resting_hr", "resting_heart_rate_bpm"].contains($0.key) }
    }
    private var nightFactor: DailyFactor? {
        day?.readiness?.factors.first { ["night_hrv", "night_hrv_ms"].contains($0.key) }
    }

    private func tile(_ trend: DailyTrend) -> DailyTile {
        switch trend.key {
        case "sleep_rhythm":
            if let notice = localRead.notice(.sleep) { return .unavailable(notice) }
            let minutes = localRead.value(.sleep, "sleep_minutes")
            let gauge = sleepFactor?.gauge(local: minutes.map { $0 / 60 })
            return DailyTile(parts: minutes.map(DailyFormatters.durationParts) ?? [("—", "")],
                             caption: dayName + "实际睡眠", context: minutes == nil ? dayName + "暂无睡眠" : "基线校准中",
                             baseline: gauge)
        case "resting_cardiovascular":
            if let notice = localRead.notice(.heart) { return .unavailable(notice) }
            let bpm = localRead.value(.heart, "resting_heart_rate_bpm")
            if bpm == nil, let hrv = localRead.value(.heart, "hrv_ms") {
                return DailyTile(parts: [(display(hrv), "ms")], caption: "全天 HRV", context: "全天 HRV")
            }
            return DailyTile(parts: [(display(bpm), bpm == nil ? "" : "次/分")], caption: dayName + "静息心率",
                             context: bpm == nil ? dayName + "暂无静息心率" : "基线校准中", baseline: restingFactor?.gauge(local: bpm))
        case "daily_activity":
            if let notice = localRead.notice(.activity) { return .unavailable(notice) }
            let steps = localRead.value(.activity, "steps")
            let reference = trend.activityStepReference(target: day?.week?.steps_target)
            let goal = DailyGoalProgress(value: steps, target: reference?.value)
            return DailyTile(parts: [(display(steps?.rounded()), steps == nil ? "" : "步")], caption: dayName + "步数",
                             context: steps == nil ? dayName + "暂无步数" : (reference?.label ?? "暂无步数目标"),
                             goal: goal)
        default:
            if let minutes = day?.week?.current.zone_minutes {
                return DailyTile(parts: [(display(minutes), "分钟")], caption: weekName + "有氧累计",
                                 context: (today ? "周目标 " : "该周 ") + display(aerobicGoal),
                                 goal: DailyGoalProgress(value: minutes, target: aerobicGoal))
            }
            let activityNotice = localRead.notice(.activity)
            let heartNotice = localRead.notice(.heart)
            if activityNotice == nil, let exercise = localRead.value(.activity, "exercise_minutes"), exercise > 0 {
                return DailyTile(parts: [(display(exercise), "分钟")], caption: dayName + "锻炼时长", context: dayName + "锻炼时长")
            }
            if heartNotice == nil, let vo2 = localRead.value(.heart, "vo2_max_ml_kg_min") {
                return DailyTile(parts: [(display(vo2), "ml/kg/min")], caption: dayName + "有氧适能",
                                 context: dayName + "有氧适能")
            }
            if let notice = activityNotice ?? heartNotice { return .unavailable(notice) }
            return DailyTile(parts: [("—", "")], caption: weekName + "有氧累计", context: weekName + "暂无有氧记录")
        }
    }

    private func adaptiveRow<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        let layout = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        return layout { content() }
    }

    private func matrix<Item: Identifiable, Cell: View>(_ items: [Item], @ViewBuilder cell: @escaping (Item) -> Cell) -> some View {
        let columns = large ? 1 : 2
        return Grid(horizontalSpacing: 10, verticalSpacing: 10) {
            ForEach(Array(stride(from: 0, to: items.count, by: columns)), id: \.self) { start in
                GridRow {
                    ForEach(items.dropFirst(start).prefix(columns)) { item in cell(item) }
                }
            }
        }
    }

    @ViewBuilder private var weekCompactCard: some View {
        if let week = day?.week {
            let goals = weekGoals(week.current)
            if !goals.isEmpty {
                NavigationLink(value: DailyRoute.week) {
                    VStack(alignment: .leading, spacing: 10) {
                        sectionTitle(weekName + "进度", subtitle: "Mac 分析 ›")
                        matrix(goals) { goal in
                            goalCell(goal).padding(.vertical, 4)
                        }.padding(14).background(.white, in: RoundedRectangle(cornerRadius: 18))
                    }
                }.buttonStyle(.plain).accessibilityIdentifier("daily-week").padding(.top, 10)
            }
        }
    }

    private func weekGoals(_ totals: DailyWeekTotals) -> [DailyWeekGoal] {
        let groups = model.selectedGroups
        var goals: [DailyWeekGoal] = []
        if groups.contains(.sleep) { goals.append(.init(name: "睡眠达标", value: totals.sleep_nights, target: sleepGoal, unit: "天")) }
        if groups.contains(.activity) {
            goals.append(.init(name: "步数达标", value: totals.step_days, target: stepsGoal, unit: "天"))
            if groups.contains(.heart) { goals.append(.init(name: "有氧运动", value: totals.zone_minutes, target: aerobicGoal, unit: "分钟")) }
            goals.append(.init(name: "力量训练", value: totals.strength_count, target: strengthGoal, unit: "次"))
        }
        return goals
    }

    private func goalCell(_ goal: DailyWeekGoal) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            adaptiveRow {
                Text(goal.name).foregroundStyle(DailyInk.secondary)
                if !large { Spacer(minLength: 0) }
                if let value = goal.value {
                    Text(display(value) + (scoresHidden ? "" : " / " + display(goal.target)) + " " + goal.unit)
                        .fontWeight(.semibold)
                } else { Text("—") }
            }.font(.caption).minimumScaleFactor(0.85)
            if !scoresHidden, let progress = DailyGoalProgress(value: goal.value, target: goal.target) {
                GoalProgressTrack(progress: progress)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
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
            Text(day.flatMap { $0.readiness == nil ? nil : macTime($0) } ?? availabilityMessage).font(.footnote).foregroundStyle(.secondary)
            if let readiness = day?.readiness {
                if let score = readiness.score, !scoresHidden { Text("\(display(score)) / 10").font(.system(size: 44, weight: .semibold)) }
                if !scoresHidden {
                    sectionTitle("主要影响因素")
                    ForEach(readiness.factors) { factor in
                        VStack(alignment: .leading, spacing: 10) {
                            HStack { Text(factor.label).font(.headline); Spacer(); Text("\(display(factor.displayValue)) \(factor.displayUnit)") }
                            HStack { Text("平时 \(display(factor.displayBaseline)) \(factor.displayUnit)"); Spacer(); Text(factor.detailBand) }.font(.caption).foregroundStyle(.secondary)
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
                        Text(brief.heading).font(.caption).foregroundStyle(.secondary)
                        Text(brief.title).font(.title2.weight(.semibold))
                        Text(brief.excerpt)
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
                    if let value = sleep.bedtime, !scoresHidden { valueRow("建议入睡窗", value) }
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
                if let workout = matchedWorkout(id), workout.hasZones || (!scoresHidden && workout.hasLoad) {
                    sectionTitle("Mac 训练分析")
                    if workout.hasZones, let zones = workout.zones {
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
        VStack(alignment: .leading, spacing: 14) {
            Text("近 30 天与此前 90 天相比").font(.title2.weight(.semibold))
            if let trends = day?.trends, !trends.isEmpty {
                TrendSummary(trends: trends, chevron: false)
                ForEach(trends) { trend in
                    NavigationLink(value: DailyRoute.trend(trend.key)) {
                        comparisonCard(trend, linked: true)
                    }.buttonStyle(.plain)
                }
            } else { Text("当前暂无可见趋势") }
            Text("由 Mac 按所选日期计算。仅与自己的历史记录比较，缺失数据不计为零。").font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func comparisonCard(_ trend: DailyTrend, linked: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(trend.label, systemImage: trend.icon).font(.headline)
                Spacer(minLength: 0)
                DirectionPill(trend: trend)
                if linked { Image(systemName: "chevron.right").font(.caption2) }
            }
            if !scoresHidden {
                if let metric = trend.comparisonName { Text(metric).font(.caption).foregroundStyle(DailyInk.secondary) }
                let widths = trend.comparisonWidths
                comparisonRow("近 30 天", trend, trend.recent, width: widths?.recent, color: .black)
                comparisonRow("此前 90 天", trend, trend.previous, width: widths?.previous, color: DailyInk.muted)
            }
            Text("有效记录 · 近期 \(display(trend.recent_days)) 天，此前 \(display(trend.previous_days)) 天")
                .font(.caption).foregroundStyle(DailyInk.muted)
            if !linked {
                Text([trend.level, trend.direction == nil ? nil : trend.directionLabel].compactMap { $0 }.joined(separator: " · "))
                    .font(.subheadline)
            }
        }.dailyCard()
    }

    private func comparisonRow(_ title: String, _ trend: DailyTrend, _ amount: Double?, width: Double?, color: Color) -> some View {
        VStack(spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                Text(amount == nil ? "—" : "\(trend.amount(amount)) \(trend.displayUnit)").fontWeight(.medium)
            }.font(.subheadline)
            if let width {
                GeometryReader { proxy in
                    Capsule().fill(color).frame(width: proxy.size.width * width)
                }.frame(height: 6).background(DailyInk.track, in: Capsule()).accessibilityHidden(true)
            }
        }
    }

    private func trendDetails(_ trend: DailyTrend) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            comparisonCard(trend, linked: false)
            if let group = trend.recordsGroup, model.selectedGroups.contains(group) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(dayName + "关联实况").font(.headline)
                    relatedRecords(trend)
                    NavigationLink(value: DailyRoute.records(group)) {
                        HStack { Text("查看\(group.displayName)记录"); Spacer(); Image(systemName: "chevron.right") }
                            .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
                    }.accessibilityIdentifier("daily-trend-records-\(group.rawValue)")
                }.dailyCard()
            }
            if let day { Text(macTime(day)).font(.caption).foregroundStyle(DailyInk.muted) }
        }
    }

    @ViewBuilder private func relatedRecords(_ trend: DailyTrend) -> some View {
        switch trend.key {
        case "sleep_rhythm":
            valueRow("实际睡眠", localRead.notice(.sleep) ?? localRead.value(.sleep, "sleep_minutes").map(DailyFormatters.duration) ?? "—")
            if !scoresHidden {
                if let base = sleepFactor?.displayBaseline { valueRow("平时基线", "\(display(base)) 小时") }
                if let debt = day?.sleep?.debt_hours { valueRow("近 7 天累计欠眠", "\(display(debt)) 小时") }
                if let efficiency = day?.sleep?.efficiency { valueRow("睡眠效率", "\(display(efficiency))%") }
                if let bedtime = day?.sleep?.bedtime { valueRow("参考入睡", bedtime) }
            }
        case "daily_activity":
            metricRow("步数", localRead.value(.activity, "steps")?.rounded(), "步", group: .activity)
            if !scoresHidden, let target = day?.week?.steps_target { metricRow("参考目标", target, "步") }
            metricRow("活动能量", localRead.value(.activity, "active_energy_kcal"), "千卡", group: .activity)
        case "resting_cardiovascular":
            let bpm = localRead.value(.heart, "resting_heart_rate_bpm")
            metricRow("静息心率", bpm, "次/分", group: .heart)
            if !scoresHidden, localRead.notice(.heart) == nil, let gauge = restingFactor?.gauge(local: bpm) {
                Text([gauge.reference, gauge.caption].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption)
            }
            if !scoresHidden, let night = nightFactor {
                metricRow("夜间 HRV", night.value, "ms")
                if let baseline = night.baseline {
                    Text("平时 \(display(baseline)) ms · \(night.detailBand)").font(.caption)
                }
            }
            metricRow("全天 HRV", localRead.value(.heart, "hrv_ms"), "ms", group: .heart)
        case "aerobic_fitness":
            metricRow(weekName + "有氧心率区间（Z2–Z5）累计", day?.week?.current.zone_minutes, "分钟")
            metricRow(dayName + "锻炼", localRead.value(.activity, "exercise_minutes"), "分钟", group: .activity)
            metricRow(dayName + " VO₂max", localRead.value(.heart, "vo2_max_ml_kg_min"), "ml/kg/min", group: .heart)
            if !scoresHidden && trend.unit == "ml/kg/min" {
                Text("双窗对比为 VO₂max（ml/kg/min），周累计按有氧心率区间的分钟数统计。")
                    .font(.caption).foregroundStyle(DailyInk.secondary)
            }
        case "strength_maintenance":
            metricRow(weekName + "力量训练", day?.week?.current.strength_count, "次")
        case "body_composition":
            metricRow(dayName + "本机体重", localRead.value(.body, "body_mass_kg"), "kg", group: .body)
            metricRow(dayName + "本机体脂率", localRead.value(.body, "body_fat_percentage"), "%", group: .body)
        default: EmptyView()
        }
    }

    private func metricRow(_ label: String, _ value: Double?, _ unit: String, group: HealthDataGroup? = nil) -> some View {
        valueRow(label, group.flatMap(localRead.notice) ?? value.map { "\(display($0)) \(unit)" } ?? "—")
    }

    private var weekDetails: some View {
        VStack(alignment: .leading, spacing: 24) {
            if let week = day?.week {
                sectionTitle(weekName + "截至所选日")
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
                if !scoresHidden, let sleep = week.sleep_target_minutes { Text("睡眠达标参考每晚 \(display(sleep)) 分钟").font(.caption).foregroundStyle(.secondary) }
                if !scoresHidden, let steps = week.steps_target { Text("步数达标参考每日 \(display(steps)) 步").font(.caption).foregroundStyle(.secondary) }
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
    private func weekProgress(_ totals: DailyWeekTotals) -> some View {
        ForEach(weekGoals(totals)) { goal in goalCell(goal) }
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

private enum DailyInk {
    static let heroSecondary = Color(red: 0.29, green: 0.294, blue: 0.231)
    static let secondary = Color(red: 0.333, green: 0.333, blue: 0.306)
    static let muted = Color(red: 0.4, green: 0.4, blue: 0.369)
    static let subtle = Color(red: 0.957, green: 0.957, blue: 0.933)
    static let track = Color(red: 0.937, green: 0.937, blue: 0.914)
    static let zone = Color(red: 0.875, green: 0.875, blue: 0.843)
}

private extension DailyTone {
    var title: String {
        switch self {
        case .up: "向好"
        case .steady: "平稳"
        case .down: "回落"
        case .neutral: "积累中"
        }
    }
    var foreground: Color {
        switch self {
        case .up: Color(red: 30/255, green: 86/255, blue: 36/255)
        case .down: Color(red: 140/255, green: 67/255, blue: 12/255)
        case .steady, .neutral: DailyInk.secondary
        }
    }
    var fill: Color {
        switch self {
        case .up: Color(red: 232/255, green: 243/255, blue: 229/255)
        case .down: Color(red: 252/255, green: 238/255, blue: 224/255)
        case .steady: DailyInk.track
        case .neutral: DailyInk.subtle
        }
    }
    var dot: Color {
        switch self {
        case .up: Color(red: 43/255, green: 114/255, blue: 50/255)
        case .down: Color(red: 194/255, green: 94/255, blue: 20/255)
        default: DailyInk.muted
        }
    }
}

private extension DailyBrief {
    var heading: String { slot == "morning_outlook" ? "晨间展望 · 摘要" : "晚间复盘 · 摘要" }
    var excerpt: String { summary.hasPrefix("摘要 ") ? String(summary.dropFirst(3)) : summary }
}

private extension DailyTrend {
    var icon: String {
        switch key {
        case "sleep_rhythm": "moon"
        case "daily_activity": "figure.walk"
        case "resting_cardiovascular": "heart"
        case "aerobic_fitness": "lungs"
        case "strength_maintenance": "dumbbell"
        default: "scalemass"
        }
    }
    var comparisonName: String? {
        if let bodyMetric { return bodyMetric }
        return switch unit {
        case "min": "睡眠节律偏差"
        case "h/day": "日均站立时间"
        case "ml/kg/min": "最大摄氧量 VO₂max"
        case "min/day": "日均锻炼时间"
        case "min/week": key == "strength_maintenance" ? "每周力量训练" : "每周有氧区间"
        case "ms": "夜间 HRV"
        case "bpm": "静息心率"
        default: nil
        }
    }
    var recordsGroup: HealthDataGroup? {
        switch key {
        case "sleep_rhythm": .sleep
        case "daily_activity", "strength_maintenance", "aerobic_fitness": .activity
        case "resting_cardiovascular": .heart
        case "body_composition": .body
        default: nil
        }
    }
}

private struct DirectionPill: View {
    let trend: DailyTrend
    var body: some View {
        let tone = trend.tone
        HStack(spacing: 2) {
            if tone != .neutral {
                Image(systemName: tone == .up ? "arrow.up.right" : tone == .down ? "arrow.down.right" : "arrow.right")
                    .imageScale(.small).accessibilityHidden(true)
            }
            Text(tone == .neutral && trend.level?.contains("仅观察体重") == true ? "仅观察体重" : tone.title)
        }.font(.caption2.weight(.semibold)).foregroundStyle(tone.foreground)
            .padding(.horizontal, 6).padding(.vertical, 3).background(tone.fill, in: Capsule())
    }
}

private struct TrendSummary: View {
    let trends: [DailyTrend]
    let chevron: Bool
    var body: some View {
        let counts = DailyFormatters.summary(trends)
        HStack(spacing: 8) {
            if counts.isEmpty { Text("长期趋势积累中") }
            ForEach(counts, id: \.tone) { item in
                HStack(spacing: 3) {
                    Circle().fill(item.tone.dot).frame(width: 6, height: 6)
                    Text("\(item.count) " + item.tone.title)
                }
            }
            if chevron { Image(systemName: "chevron.right").imageScale(.small) }
        }.font(.caption.weight(.medium)).minimumScaleFactor(0.8)
            .padding(.horizontal, 12).padding(.vertical, 8).background(.white, in: Capsule())
    }
}

private struct DailyWeekGoal: Identifiable {
    let name: String
    let value: Double?
    let target: Double
    let unit: String
    var id: String { name }
}

private struct DailyTile {
    let parts: [(String, String)]
    let caption: String
    let context: String
    var baseline: DailyBaseline?
    var goal: DailyGoalProgress?

    static func unavailable(_ notice: String) -> DailyTile {
        DailyTile(parts: [("—", "")], caption: notice, context: notice)
    }

    var right: String {
        if let goal { return DailyFormatters.number((goal.ratio * 100).rounded()) + "%" }
        return baseline?.caption ?? ""
    }
}

private struct DailyBentoTrendTile: View {
    let trend: DailyTrend
    let tile: DailyTile
    let hidden: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .caption2) private var footerSize = 10.0

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Image(systemName: trend.icon).accessibilityHidden(true)
                Text(trend.label)
                Spacer(minLength: 0)
                DirectionPill(trend: trend)
            }.font(.caption.weight(.semibold)).minimumScaleFactor(0.75)
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
            HStack(alignment: .firstTextBaseline, spacing: 1.5) {
                ForEach(tile.parts.indices, id: \.self) { index in
                    Text(tile.parts[index].0).font(.title2.bold()).tracking(-0.5)
                        .padding(.leading, index == 0 ? 0 : 1.5)
                    Text(tile.parts[index].1).font(.caption.weight(.semibold)).foregroundStyle(DailyInk.secondary)
                }
            }.minimumScaleFactor(0.75)
            if hidden {
                Text(tile.caption).font(.caption2).foregroundStyle(DailyInk.muted)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(tile.baseline?.reference ?? tile.context)
                    Spacer(minLength: 0)
                    if !tile.right.isEmpty {
                        Text(tile.right).fontWeight(.semibold).foregroundStyle(tile.baseline?.tone.foreground ?? DailyInk.secondary)
                    }
                }.font(.caption2.weight(.medium)).foregroundStyle(DailyInk.secondary).minimumScaleFactor(0.85)
                if let baseline = tile.baseline {
                    BaselineBandGauge(baseline: baseline)
                } else if let progress = tile.goal {
                    GoalProgressTrack(progress: progress)
                }
                Spacer(minLength: 0)
                Text(trend.footer).font(.system(size: footerSize)).foregroundStyle(DailyInk.muted)
                    .minimumScaleFactor(typeSize > .large ? 0.65 : 0.9)
                    .lineLimit(1)
            }
        }.lineLimit(typeSize.isAccessibilitySize ? nil : 1).padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(.white, in: RoundedRectangle(cornerRadius: 18))
    }
}

private struct BaselineBandGauge: View {
    let baseline: DailyBaseline

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            if baseline.calibrating {
                HStack(spacing: 4) {
                    ForEach(0..<3) { _ in Capsule().fill(DailyInk.track) }
                }
            } else {
                ZStack {
                    Capsule().fill(DailyInk.track).frame(height: 6)
                    if let position = baseline.position {
                        Capsule().fill(DailyInk.zone).frame(width: width * 0.32, height: 6)
                        Circle().fill(baseline.tone == .steady ? .black : baseline.tone.dot)
                            .frame(width: 9, height: 9).overlay(Circle().stroke(.white, lineWidth: 1))
                            .offset(x: width * (position - 0.5)).zIndex(1)
                    }
                    Rectangle().fill(DailyInk.muted).frame(width: 1, height: 10)
                }.frame(height: 6)
            }
        }.frame(height: 6).accessibilityHidden(true)
    }
}

private struct GoalProgressTrack: View {
    let progress: DailyGoalProgress
    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            if let cut = progress.cut {
                ZStack(alignment: .leading) {
                    DailyTone.up.dot
                    Color.black.frame(width: width * cut)
                    Color.white.frame(width: 2).offset(x: width * cut - 1)
                }
            } else {
                Capsule().fill(progress.ratio < 1 ? .black : DailyTone.up.dot)
                    .frame(width: width * min(1, progress.ratio))
            }
        }.frame(height: 6).background(DailyInk.track).clipShape(Capsule()).accessibilityHidden(true)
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
