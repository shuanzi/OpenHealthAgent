import SwiftUI
import AppKit
import OpenHealthMacCore

@main struct OpenHealthMacApp: App {
    @State private var model = WorkspaceModel()
    var body: some Scene {
        Window("OpenHealth Mac", id: WorkspaceMenu.windowId) { rootContent }
            .defaultSize(width: 1280, height: 800)
            .windowResizability(.contentMinSize)
            .commands {
                CommandMenu("工作台") {
                    ForEach(DesktopSection.allCases) { section in
                        Button(section.rawValue) { model.section = section }
                            .keyboardShortcut(KeyEquivalent(Character(section.shortcut)), modifiers: .command)
                            .disabled(model.isSubmittingFamilyChange)
                    }
                    Divider()
                    Button("刷新只读数据") { model.requestRefresh() }.keyboardShortcut("r", modifiers: .command)
                }
            }
        MenuBarExtra {
            WorkspaceMenu(model: model)
        } label: {
            Image(nsImage: StillChamberBrandMark.menuBarImage)
                .renderingMode(.template)
                .accessibilityLabel("OpenHealth")
        }.menuBarExtraStyle(.window)
    }
    @ViewBuilder private var rootContent: some View {
        #if DEBUG
        // Process-local visual acceptance only. Release builds have no acceptance switches.
        if CommandLine.arguments.contains("--acceptance-narrow-light") {
            RootShellView(model: model, contrastOverride: .increased)
                .preferredColorScheme(.light)
                .onAppear {
                    DispatchQueue.main.async {
                        NSApplication.shared.windows.first?.setContentSize(NSSize(width: 960, height: 640))
                    }
                }
        } else { RootShellView(model: model) }
        #else
        RootShellView(model: model)
        #endif
    }
}

struct RootShellView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Bindable var model: WorkspaceModel
    @State private var welcomeProgress = WelcomeSetupProgress.idle
    @State private var externalSetupDeadline: ContinuousClock.Instant?
    var contrastOverride: ColorSchemeContrast? = nil
    var body: some View {
        let style = MacBridgeStyle(scheme: scheme, contrast: contrastOverride ?? contrast)
        let watchesSetup = shouldWatchExternalSetup
        let showsWelcome = model.isPresentingSetupWizard || welcomeProgress.showsWelcome(for: model.phase)
        let pollMember = scenePhase != .background && !showsWelcome ? model.firstDataPollMemberId : nil
        Group {
            if showsWelcome {
                WelcomeSetupWizardView(model: model, bootstrap: model.wizardBootstrapController, progress: $welcomeProgress)
            } else {
                GeometryReader { geometry in
                    let compact = geometry.size.width < 1040
                    NavigationSplitView {
                        sidebar(style: style)
                            .navigationSplitViewColumnWidth(min: 196, ideal: compact ? 196 : 226, max: compact ? 196 : 226)
                    } detail: {
                        detail(style: style, compact: compact)
                    }
                }
            }
        }
        .background(style.canvas)
        .environment(\.palette, style).foregroundStyle(style.ink).tint(style.ink).monospacedDigit()
        .frame(minWidth: 960, minHeight: 640)
        .task(id: model.loadKey) {
            if !welcomeProgress.isRunning { await model.refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in model.refreshPresentationDate() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.refreshPresentationDate() }
        }
        .onChange(of: model.phase) { previous, current in
            if previous == .unconfiguredFirstRun && current == .runtimeOffline,
               case .idle = welcomeProgress {
                externalSetupDeadline = ContinuousClock.now.advanced(by: .seconds(40))
            } else if current != .runtimeOffline {
                externalSetupDeadline = nil
            }
        }
        .task(id: watchesSetup) {
            guard watchesSetup else { return }
            while !Task.isCancelled && shouldWatchExternalSetup {
                do { try await Task.sleep(for: .seconds(2)) }
                catch { return }
                if !model.isLoading && shouldWatchExternalSetup {
                    await Task { await model.refreshFully() }.value
                }
            }
        }
        .task(id: pollMember) {
            if let pollMember { await model.pollForFirstData(memberId: pollMember) }
        }
    }

    private var shouldWatchExternalSetup: Bool {
        guard !model.isPresentingSetupWizard else { return false }
        if welcomeProgress.watchesForExternalSetup(in: model.phase) { return true }
        if case .idle = welcomeProgress, model.phase == .runtimeOffline, let externalSetupDeadline {
            return ContinuousClock.now < externalSetupDeadline
        }
        return false
    }

    private func detail(style: MacBridgeStyle, compact: Bool) -> some View {
        VStack(spacing: 0) {
            SystemStatusBannerBar(model: model)
            Divider().overlay(style.line)
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        if case .ready = model.phase {
                            let showsEmptyWarehouse = model.isEmptyWarehouse
                                && [.overview, .daily, .metrics, .sleep, .workouts].contains(model.section)
                            if model.section == .overview || showsEmptyWarehouse {
                                SetupChecklistCard(model: model, bootstrap: model.bootstrapController())
                            }
                            if let notice = model.processorRestrictionNotice {
                                Card(secondary: true) {
                                    Label(notice, systemImage: "exclamationmark.triangle").font(.callout)
                                }
                            }
                            SigningWarningView(profiles: model.status?.signingProfiles ?? [])
                            if showsEmptyWarehouse { EmptyWarehouseView(model: model) }
                            else { sectionView(compact: compact, scroll: scroll) }
                        } else if model.phase == .connecting {
                            ProgressView("正在检测本机只读服务…").frame(maxWidth: .infinity, minHeight: 400)
                        } else { RecoveryView(model: model) }
                    }.padding(compact ? 16 : 24).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }.background(style.canvas)
    }

    private func sidebar(style: MacBridgeStyle) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 6) {
                Text("OpenHealth").font(.system(size: 23, weight: .semibold))
                Text("Mac · 本地工作台").font(.caption).foregroundStyle(style.secondary)
            }.padding(.horizontal, 12).padding(.top, 20)
            VStack(spacing: 6) {
                ForEach(DesktopSection.allCases) { section in
                    let selected = model.section == section
                    Button { model.section = section } label: {
                        HStack(spacing: 10) {
                            Image(systemName: section.symbol).frame(width: 18).foregroundStyle(selected ? .white : style.secondary)
                            Text(section.rawValue).foregroundStyle(selected ? .white : style.ink)
                            if section == .agentRecords && model.pendingMemoryProposalCount > 0 {
                                let count = model.pendingMemoryProposalCount
                                Text(count.formatted()).font(.caption2).monospacedDigit()
                                    .foregroundStyle(selected ? .white : style.secondary)
                                    .accessibilityLabel("待确认记忆提议 \(count) 项")
                            }
                            Spacer(minLength: 0)
                            Text("⌘\(section.shortcut)").font(.caption2).foregroundStyle(selected ? .white.opacity(0.65) : style.tertiary)
                        }.padding(.horizontal, 12).frame(height: 40)
                            .background(selected ? style.selected : .clear, in: RoundedRectangle(cornerRadius: 10))
                            .overlay(alignment: .leading) {
                                if selected && style.dark { RoundedRectangle(cornerRadius: 1).fill(style.volt).frame(width: 2, height: 20).padding(.leading, 2) }
                            }
                    }.buttonStyle(.plain).disabled(model.isSubmittingFamilyChange).accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            Spacer()
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("本机仓库", systemImage: "lock.shield").font(.caption)
                    Spacer(minLength: 0)
                    InfoButton(title: "窗口与后台运行", text: "关闭窗口不影响后台同步与处理。后台服务由系统独立托管，工作台连接本机服务，后台进程继续独立运行。")
                }
                Text("关闭窗口不影响后台同步与处理").font(.caption).foregroundStyle(style.secondary).fixedSize(horizontal: false, vertical: true)
            }.padding(.horizontal, 8).padding(.bottom, 16)
        }.padding(.horizontal, 12).background(style.sidebar)
    }
    @ViewBuilder private func sectionView(compact: Bool, scroll: ScrollViewProxy) -> some View {
        switch model.section {
        case .overview: OverviewDashboardView(model: model, compact: compact)
        case .longevity: LongevityAndExperimentsView(model: model, compact: compact).id(model.selectedMemberId)
        case .daily: DailyTrendsView(model: model, compact: compact)
        case .metrics: MetricsExplorerView(model: model, compact: compact)
        case .sleep: SleepStagesView(model: model, compact: compact)
        case .workouts: WorkoutsView(model: model, compact: compact)
        case .syncAudit: SyncAuditCenterView(model: model, compact: compact)
        case .agentRecords: AgentRecordsView(model: model, compact: compact).id(model.selectedMemberId)
        case .familyControl: FamilyControlView(model: model, scroll: scroll)
        }
    }
}

struct SystemStatusBannerBar: View {
    let model: WorkspaceModel
    var body: some View {
        HStack(spacing: 8) {
            StatusBadge(text: model.runtimeLabel, tone: model.phase == .connecting ? .neutral : model.runtimeOnline ? .healthy : .danger)
            StatusBadge(text: model.phase == .authInvalid ? "桌面只读授权失效" : model.phase == .pausedKey ? "密钥访问已暂停" : "Worker \(model.runtimeOnline ? model.status?.processorStatus.label ?? "状态未知" : "状态未知")", tone: model.phase == .authInvalid || model.phase == .pausedKey ? .danger : model.processorRestrictionNotice != nil ? .warning : .neutral)
            if !model.members.isEmpty {
                Picker("查看成员", selection: Binding(get: { model.selectedMemberId ?? "" }, set: model.selectMember)) {
                    ForEach(model.members) { member in
                        Text(verbatim: member.displayName).tag(member.id)
                    }
                }
                .labelsHidden().frame(maxWidth: 150)
                .accessibilityLabel("当前查看成员")
                .disabled(model.isSubmittingFamilyChange)
            }
            Spacer(minLength: 0)
            if model.canUpgradeLegacyWarehouse {
                Button("一键升级为家庭健康仓库…") { model.presentSetupWizard(mode: .upgrade) }
                    .buttonStyle(.borderedProminent)
            }
            if case .ready = model.phase {
                let profiles = model.status?.signingProfiles ?? []
                let remaining = profiles.compactMap(\.daysRemaining).min()
                let expired = profiles.contains(where: \.isExpired)
                let label = expired ? "签名已过期" : remaining.map { $0 == 0 ? "签名不足 1 天" : "签名 \($0) 天" } ?? "签名待核验"
                StatusBadge(text: label,
                            tone: expired ? .danger : remaining.map { $0 <= 3 ? .warning : .neutral } ?? .neutral)
                    .help(signingSummary(profiles))
                InfoButton(title: "签名有效期", text: signingSummary(profiles))
            }
            Text(model.canManageFamily ? "本机管理已启用" : "本地只读 · 零模型调用").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Button { model.requestRefresh() } label: {
                if model.isLoading { ProgressView().controlSize(.small).frame(width: 28, height: 28) }
                else { Image(systemName: "arrow.clockwise").frame(width: 28, height: 28) }
            }.buttonStyle(.plain).accessibilityLabel("刷新只读数据，Command R").disabled(model.isLoading)
        }.padding(.horizontal, 16).frame(minHeight: 44)
    }
}
private struct WorkspaceMenu: View {
    static let windowId = "workspace"
    @Environment(\.openWindow) private var openWindow
    let model: WorkspaceModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(model.runtimeLabel, systemImage: model.runtimeOnline ? "checkmark.circle" : "circle.dashed")
                .font(.headline)
            Text("当前成员　\(model.selectedMember?.displayName ?? "机主")")
            Text("最近入库　\(model.lastIngestedAt.map { DesktopDisplay.localTime($0) } ?? "暂无")")
            let warnings = (model.status?.signingProfiles ?? []).filter(\.needsAttention)
            if !warnings.isEmpty {
                Label(warnings.map { "\($0.displayName)\($0.remainingLabel)" }.joined(separator: " · "),
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(warnings.contains(where: \.isExpired) ? Color.red : Color.orange)
            }
            Divider()
            HStack {
                Button("显示主窗口") {
                    openWindow(id: Self.windowId)
                    NSApp.activate(ignoringOtherApps: true)
                }
                Button("立即刷新") {
                    Task { await model.refreshFully() }
                }.disabled(model.isLoading || model.isSubmittingFamilyChange)
            }
        }
        .font(.callout).padding(16).frame(minWidth: 270, idealWidth: 300, maxWidth: 340)
        .task {
            if !model.isSubmittingFamilyChange { await model.refresh() }
        }
    }
}
private func signingSummary(_ profiles: [SigningProfileStatus]) -> String {
    if profiles.isEmpty { return "到期时间待核验。请按项目续签指引核对 Mac 与 iPhone 签名。" }
    return profiles.map { profile in
        "\(profile.displayName)：\(profile.remainingLabel)\n到期（本地时间）：\(DesktopDisplay.localTime(profile.expiresAt, seconds: true))\n核验：\(DesktopDisplay.localTime(profile.observedAt, seconds: true))"
    }.joined(separator: "\n\n")
}
struct SigningWarningView: View {
    let profiles: [SigningProfileStatus]
    @State private var expanded = false
    var body: some View {
        let warnings = profiles.filter(\.needsAttention)
        if !warnings.isEmpty {
            let expired = warnings.contains(where: \.isExpired)
            Card(secondary: true, verticalPadding: expanded ? 12 : 3) {
                DisclosureGroup(isExpanded: $expanded) {
                    Text(signingSummary(warnings)).font(.caption).padding(.top, 8)
                } label: {
                    HStack {
                        Image(systemName: "exclamationmark.triangle")
                        StatusBadge(text: expired ? "签名已过期" : "签名即将到期", tone: expired ? .danger : .warning)
                        Text(warnings.map { "\($0.displayName)\($0.remainingLabel)" }.joined(separator: " · ")).lineLimit(1)
                        Spacer()
                        InfoButton(title: "查看续签指引", text: "1. 确认 Mac 与 iPhone 已解锁。\n2. 按项目续签指引，在 Xcode 中重新签名 Mac 密钥桥、后台处理程序与 HealthBridge。\n3. 等待后台自动恢复，再点击刷新。\n\n此处仅核对状态，不修改签名或后台进程；已有健康记录完整保留。")
                    }
                }
            }
        }
    }
}
struct RecoveryView: View {
    @Environment(\.palette) private var style
    let model: WorkspaceModel
    private var title: String {
        switch model.phase { case .runtimeOffline: "无法连接到本机健康服务"; case .authInvalid: "桌面只读授权已失效或被撤销"; case .pausedKey: "本机加密仓库访问已暂停"; case .configurationInvalid: "本机桌面只读配置无效"; default: "本机只读数据暂时不可用" }
    }
    private var detail: String {
        switch model.phase {
        case .runtimeOffline: "本机仓库数据安全保存在加密目录中，后台服务当前未响应。\n请检查 Mac 后台健康服务是否已启动，再重新检测连接。"
        case .authInvalid: "本机服务在线，但当前桌面窗口没有读取权限。\n请按桌面只读授权签发流程更新本机配置，然后重新检测。"
        case .pausedKey: "1. 确认 Mac 已解锁，系统钥匙串可用。\n2. 按续签指引重新签名 Mac 密钥桥与后台处理程序，等待自动恢复。\n\n已入库数据完整保留，不会被删除。"
        case .configurationInvalid: "请核对只读凭据文件的格式、所有者和 0600 权限，然后重新检测。"
        default: model.error?.localizedDescription ?? "请稍后刷新。"
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            StatusBadge(text: title, tone: .danger)
            Card(secondary: true, radius: 20) {
                VStack(alignment: .leading, spacing: 20) {
                    Image(systemName: model.phase == .pausedKey ? "lock.shield" : "exclamationmark.circle").font(.system(size: 34))
                    Text(title).font(.title.weight(.semibold))
                    Text(detail).lineSpacing(6).fixedSize(horizontal: false, vertical: true)
                    if model.phase == .requestFailed && model.section == .sleep {
                        SleepDateControls(model: model, compact: true)
                    }
                    HStack {
                        Button(model.phase == .requestFailed ? "重试当前查询" : "重新检测连接") { model.requestRefresh() }
                        if let recovery = model.requestRecovery {
                            Button(recovery.rawValue) { model.resetFailedRequest() }
                        }
                        if model.canOpenSetupWizardFromRecovery {
                            Button("打开初始化与升级向导…") { model.presentSetupWizard() }
                                .buttonStyle(.borderedProminent)
                        }
                    }.controlSize(.large).disabled(model.isLoading)
                    if model.phase == .pausedKey {
                        DisclosureGroup("技术状态摘要") { Text("paused_key").font(.caption) }
                    }
                }.padding(12)
            }.overlay(RoundedRectangle(cornerRadius: 20).stroke(Color(hex: style.dark ? 0xF87171 : 0xB42318), lineWidth: style.borderWidth))
        }.padding(.top, 36)
    }
}
struct EmptyWarehouseView: View {
    let model: WorkspaceModel
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            PageHeader(title: model.section.rawValue, subtitle: "本机已入库数据")
            Card(secondary: true, radius: 20) {
                VStack(alignment: .leading, spacing: 20) {
                    Image(systemName: "tray").font(.system(size: 38))
                    if let member = model.selectedMember {
                        Text("\(member.displayName)尚无入库数据").font(.title2.weight(.semibold))
                        Text("配对 HealthBridge 并在手机上授权数据组，再点立即同步。").lineSpacing(8)
                        Button("前往家庭与管控") { model.section = .familyControl }
                    } else {
                        Text("本机健康仓库尚未收到数据").font(.title2.weight(.semibold))
                        Text("1. 确认 iPhone HealthBridge 已配对。\n2. 确认已授权所需数据组，并在手机上点击立即同步。\n3. 等待 Mac 后台入库后点击刷新。").lineSpacing(8)
                        Button("查看同步与审计") { model.section = .syncAudit }
                    }
                }.padding(.vertical, 24)
            }
        }
    }
}
struct PageHeader: View {
    let title: String
    var subtitle = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 26, weight: .semibold)).accessibilityAddTraits(.isHeader)
            if !subtitle.isEmpty { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
        }
    }
}
struct RangePicker: View {
    let model: WorkspaceModel
    var body: some View {
        Picker("时间范围", selection: Binding(get: { model.range }, set: model.setRange)) {
            ForEach(TimeRange.allCases) { Text($0.rawValue).tag($0) }
        }.pickerStyle(.segmented).frame(maxWidth: 360).controlSize(.regular)
    }
}
