import SwiftUI
import UIKit

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @State private var pairingPresented = false
    @State private var macCodePresented = false
    @State private var shortcutsPresented = false
    @State private var journalPresented = false
    @State private var historicalConfirmation: HistoricalConfirmation?

    private enum HistoricalConfirmation {
        case backfill(HistoricalBackfillWindow), rescan
        var title: String {
            switch self {
            case .backfill: "补同步历史数据？"
            case .rescan: "重新扫描当前窗口？"
            }
        }
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                BridgeHeader(title: "设置", help: BridgeHelp.about, identifier: "settings-title")
                HStack(spacing: 4) {
                    Toggle("暂停同步", isOn: Binding(get: { model.syncState.isPaused }, set: model.setPaused))
                        .font(.headline).tint(.black)
                        .disabled(model.removalActive || model.requiresRemovalRetry)
                        .accessibilityIdentifier("pause-sync-toggle")
                    BridgeInfoButton(title: "暂停同步", text: BridgeHelp.pause, identifier: "pause-info")
                }
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 14) {
                        BridgeIcon(name: "laptopcomputer")
                        VStack(alignment: .leading, spacing: 6) {
                            Text(model.isFamilyRelay ? "家庭健康仓库" : "本地健康服务").font(.headline)
                            Text(model.isFamilyRelay && model.syncState.isPaired && model.syncState.relayCommittedCount == 0
                                 ? "等待首次 Mac 入库确认" : (model.syncState.isPaired ? "已配对" : "未配对"))
                                .font(.subheadline).foregroundStyle(BridgeStyle.secondary)
                        }
                    }
                    Divider().overlay(BridgeStyle.line)
                    Button { pairingPresented = true } label: {
                        HStack {
                            Text("更新连接信息")
                            Spacer()
                            Image(systemName: "chevron.right").accessibilityHidden(true)
                        }.frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(model.isBusy || model.requiresRemovalRetry)
                    .accessibilityIdentifier("update-pairing")
                    if model.isRelayMode && model.syncState.relayDataMode == .personal {
                        Button("扫描 Mac 连接或授权码", systemImage: "qrcode.viewfinder") { macCodePresented = true }
                            .accessibilityIdentifier("mac-code-entry")
                    }
                }
                VStack(alignment: .leading, spacing: 18) {
                    Text("数据与隐私").font(.headline).accessibilityAddTraits(.isHeader)
                    Label("只读 Apple 健康", systemImage: "heart")
                    Label("密钥保存在本机", systemImage: "lock")
                    Label(model.isFamilyRelay ? "支持「同步健康数据」快捷指令" : "前台与手动同步",
                          systemImage: "arrow.up.arrow.down")
                    if model.isFamilyRelay {
                        Button { shortcutsPresented = true } label: {
                            HStack {
                                Text("自动同步快捷指令指引")
                                Spacer()
                                Image(systemName: "chevron.right").accessibilityHidden(true)
                            }.frame(minHeight: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("shortcuts-guide-settings")
                    }
                    if model.isRelayMode, model.syncState.relayDataMode == .personal, model.syncJournal != nil {
                        Button { journalPresented = true } label: {
                            HStack {
                                Text("同步记录")
                                Spacer()
                                Image(systemName: "chevron.right").accessibilityHidden(true)
                            }.frame(minHeight: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("sync-journal-settings")
                    }
                }
                if model.isRelayMode && model.syncState.relayDataMode == .personal && model.syncState.isPaired {
                    historicalBackfillSection
                }
                BridgePrivacyControls(model: model)
            }.padding(20)
        }
        .sheet(isPresented: $macCodePresented) { DailyAccessView(model: model) }
        .sheet(isPresented: $pairingPresented) { NavigationStack { PairingView(model: model) } }
        .sheet(isPresented: $journalPresented) {
            if let journal = model.syncJournal { SyncJournalView(journal: journal) }
        }
        .task { model.scheduleHistoricalAccessRestrictionRefresh() }
        .alert(historicalConfirmation?.title ?? "补同步历史数据？", isPresented: Binding(
            get: { historicalConfirmation != nil }, set: { if !$0 { historicalConfirmation = nil } }
        ), presenting: historicalConfirmation) { confirmation in
            switch confirmation {
            case .backfill(let window):
                Button(backfillConfirmationTitle(window)) {
                    historicalConfirmation = nil
                    Task { await model.startHistoricalBackfill(window) }
                }
                .accessibilityIdentifier("confirm-historical-backfill")
            case .rescan:
                Button("重新扫描") {
                    historicalConfirmation = nil
                    Task { await model.rescanHistoricalWindow() }
                }
                .accessibilityIdentifier("confirm-rescan-historical-window")
            }
            Button("取消", role: .cancel) { historicalConfirmation = nil }
        } message: { confirmation in
            switch confirmation {
            case .backfill(let window): Text(backfillConfirmationMessage(window))
            case .rescan:
                Text("适用于在系统「健康」改为「所有已记录的数据」后，补读当前窗口（\(model.historicalSyncCutoff.map { RelaySyncDateFormat.cutoff($0) } ?? "当前起点") 起）的更早记录。不解绑、不删本机队列，已同步记录自动跳过不重复上传；中断后可继续。")
            }
        }
        .sheet(isPresented: $shortcutsPresented) {
            NavigationStack {
                ScrollView {
                    ShortcutsOnboardingCard(onClose: { shortcutsPresented = false }).padding(20)
                }
                .navigationTitle("自动同步快捷指令指引")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("关闭") { shortcutsPresented = false } } }
            }
        }
    }

    private var historicalBackfillSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("补同步历史数据").font(.headline).accessibilityAddTraits(.isHeader)
            if let cutoff = model.historicalSyncCutoff {
                Text("当前最早回溯起点：\(RelaySyncDateFormat.cutoff(cutoff))")
                    .font(.subheadline).accessibilityIdentifier("historical-sync-cutoff")
            }
            Text("无需解绑或清除本机数据，可断点续传。已同步记录会自动跳过或按身份去重。")
                .font(.subheadline).foregroundStyle(BridgeStyle.secondary)
            if let restriction = model.limitedHistoricalAccess {
                Text(model.isCurrentHistoricalWindowRestricted
                     ? "当前窗口（\(model.historicalSyncCutoff.map { RelaySyncDateFormat.cutoff($0) } ?? "当前起点") 起）受系统权限限制。\(model.historicalAccessRecoveryText ?? "")"
                     : "系统当前限制 \(restriction.restrictedTypeCount) 项健康数据的历史读取（起点：\(restriction.formattedDates)）。补同步更早历史前，请先在系统「健康 → 头像 → App → HealthBridge」改为「所有已记录的数据」。")
                    .font(.subheadline).foregroundStyle(BridgeStyle.secondary)
                    .accessibilityIdentifier("historical-access-restriction-notice")
            }
            ForEach(HistoricalBackfillWindow.allCases) { window in
                Button { historicalConfirmation = .backfill(window) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(window.title).font(.subheadline.weight(.semibold))
                        Text(backfillWindowSubtitle(window)).font(.caption).foregroundStyle(BridgeStyle.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(model.isBusy || model.syncState.isPaused || model.requiresRemovalRetry
                          || !model.hasRequestedAllSelectedGroups)
                .accessibilityIdentifier("backfill-\(window.rawValue)d")
            }
            if model.historicalSyncCutoff != nil {
                Button("重新扫描当前窗口") { historicalConfirmation = .rescan }
                    .buttonStyle(.plain)
                    .frame(minHeight: 44)
                    .disabled(model.isBusy || model.syncState.isPaused || model.requiresRemovalRetry
                              || !model.hasRequestedAllSelectedGroups)
                    .accessibilityIdentifier("rescan-historical-window")
            }
            if let status = model.historicalBackfillStatusText {
                Text(status)
                    .font(.subheadline).foregroundStyle(BridgeStyle.secondary)
                    .accessibilityIdentifier("historical-backfill-status")
            }
            if let message = model.historicalBackfillMessage {
                Text(message).font(.subheadline).foregroundStyle(BridgeStyle.secondary)
                    .accessibilityIdentifier("historical-backfill-message")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("historical-backfill-section")
    }

    private func backfillWindowSubtitle(_ window: HistoricalBackfillWindow) -> String {
        switch model.historicalBackfillDisposition(for: window) {
        case .started: window.subtitle
        case .resumedExisting: "继续当前回补，保留已有读取进度"
        case .alreadyCovered:
            if model.isWindowRestrictedBySystem(window), let restriction = model.limitedHistoricalAccess {
                "系统读取起点：\(restriction.formattedDates)。请先在「健康」改为「所有已记录的数据」，再重新扫描当前窗口。"
            } else { "已覆盖此范围，无需重新读取" }
        }
    }

    private func backfillConfirmationTitle(_ window: HistoricalBackfillWindow) -> String {
        switch model.historicalBackfillDisposition(for: window) {
        case .started: "开始补同步"
        case .resumedExisting: "继续当前回补"
        case .alreadyCovered: "确定"
        }
    }

    private func backfillConfirmationMessage(_ window: HistoricalBackfillWindow) -> String {
        switch model.historicalBackfillDisposition(for: window) {
        case .started:
            "将补同步\(window.title)的可读取数据。无需解绑或清除本机数据。已同步记录会自动跳过或按身份去重；中断后可继续。"
        case .resumedExisting(let cutoff):
            "\(window.title)已包含在当前回补范围，将从已有位置继续，回溯起点为 \(RelaySyncDateFormat.cutoff(cutoff))，不会重置读取进度。已同步记录会自动跳过或按身份去重。"
        case .alreadyCovered(let cutoff):
            model.isWindowRestrictedBySystem(window) ? (model.historicalAccessRecoveryText ?? "")
                : "\(window.title)已覆盖，当前回溯起点为 \(RelaySyncDateFormat.cutoff(cutoff))，无需重新读取。已同步记录会自动跳过或按身份去重。"
        }
    }
}

private struct SyncJournalView: View {
    let journal: SyncJournal
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var entries: [SyncLogEntry] = []
    @State private var readFailed = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if readFailed {
                        Text("暂时无法读取，请解锁后重试。")
                    } else if entries.isEmpty {
                        Text("暂无同步记录")
                    }
                    ForEach(entries, id: \.id) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            Text("\(item.source.label) · \(item.status.label)").font(.headline)
                            Text("\(item.startedAt.formatted(date: .abbreviated, time: .standard)) · \(item.startedInForeground ? "前台" : "非前台") · \(item.elapsedMS) 毫秒")
                                .font(.caption).foregroundStyle(.secondary)
                            if let mounted = item.mountedObservers, let registered = item.registered {
                                Text("监听中 \(mounted) 项 · 本进程已注册 \(registered) 项")
                            } else if let installed = item.refreshRegistered {
                                Text(installed ? "后台刷新处理器已注册" : "后台刷新处理器注册失败")
                            } else if item.source == .refreshRequest {
                                Text(item.status == .completed ? "已交给系统择机执行" : "系统未接受申请")
                            } else if let registered = item.registered, let failures = item.registrationFailures {
                                Text("已注册 \(registered) · 失败 \(failures)")
                                ForEach(item.registrationErrors ?? [], id: \.self) { error in
                                    Text(error.label).foregroundStyle(.secondary)
                                }
                            } else if item.source != .processLaunch {
                                if let count = item.observerCallbacks { Text("合并健康通知 \(count) 次") }
                                if let owner = item.busySource { Text("正在执行：\(owner.label)") }
                                Text("上传请求 \(item.uploads) · 查回执 \(item.requests - item.uploads)")
                                Text("中转收件 \(item.accepted) · 确认入库 \(item.confirmed)")
                            }
                            if let state = item.appState, let seen = item.foregroundSeen {
                                Text("\(state.label) · \(seen ? "进程已进过前台" : "进程尚未进过前台")")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if let lowPower = item.lowPowerMode, let refresh = item.refreshAvailable,
                               let unlocked = item.protectedDataAvailable {
                                Text("\(lowPower ? "低电量模式开" : "低电量模式关") · \(refresh ? "后台刷新可用" : "后台刷新不可用") · \(unlocked ? "受保护数据可用" : "受保护数据不可用")")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if let pending = item.pending, let awaiting = item.awaiting, let attention = item.attention {
                                Text("待传 \(pending) · 待确认 \(awaiting) · 需处理 \(attention)").foregroundStyle(.secondary)
                            }
                        }.font(.subheadline).padding(.vertical, 4)
                    }
                } footer: {
                    Text("仅保存在这台 iPhone 上，最多 100 条。确认入库按本次收到的 Mac 回执计数，可能来自以前的上传。")
                }
            }
            .privacySensitive()
            .navigationTitle("同步记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("关闭") { dismiss() } } }
            .refreshable { reload() }
            .onChange(of: phase, initial: true) { _, _ in reload() }
        }
    }

    private func reload() {
        entries = []
        readFailed = false
        guard phase == .active, UIApplication.shared.isProtectedDataAvailable else { return }
        do { entries = try journal.read().reversed() }
        catch { readFailed = true }
    }
}

private extension SyncLogEntry.Source {
    var label: String {
        switch self {
        case .healthKitObserver: "健康数据更新"
        case .shortcut: "快捷指令"
        case .foreground: "打开 App"
        case .manual: "手动同步"
        case .networkRestored: "网络恢复"
        case .receiptPoll: "查询回执"
        case .retry: "重试读取"
        case .refreshRequest: "申请后台补传"
        case .backgroundAppRefresh: "后台刷新"
        case .sceneBackground: "转入后台"
        case .processLaunch: "进程启动"
        case .registration: "后台订阅"
        case .unlockRecovery: "解锁补传"
        }
    }
}

private extension SyncLogEntry.AppState {
    var label: String {
        switch self {
        case .active: "应用活跃"
        case .inactive: "应用非活跃"
        case .background: "应用在后台"
        case .unknown: "应用状态未知"
        }
    }
}

private extension SyncLogEntry.RegistrationError {
    var label: String {
        switch self {
        case .authorization: "未获授权"
        case .locked: "数据库受保护"
        case .unavailable: "健康数据不可用"
        case .other: "其他注册错误"
        }
    }
}

private extension SyncLogEntry.Status {
    var label: String {
        switch self {
        case .completed: "本轮完成"
        case .skippedLocked: "锁屏跳过"
        case .skippedBusy: "已有任务运行"
        case .skippedIneligible: "未满足同步条件"
        case .interrupted: "已中断"
        case .failed: "未成功"
        case .paused: "已暂停"
        case .rateLimited: "中转限流"
        case .paced: "等待请求额度"
        }
    }
}

enum ShortcutsGuideStatus: String {
    case pending, configured, dismissed
}

struct ShortcutsOnboardingCard: View {
    static let storageKey = "family.shortcutsGuideStatus"

    var onClose: () -> Void = {}
    @AppStorage(Self.storageKey) private var status: ShortcutsGuideStatus = .pending
    @State private var trigger: Trigger = .charger

    private enum Trigger: String, CaseIterable, Identifiable {
        case charger, alarm, openApp
        var id: Self { self }
        var title: String {
            switch self {
            case .charger: "🔌 连接充电器时（推荐）"
            case .alarm: "⏰ 起床闹钟停止时"
            case .openApp: "📱 打开常用 App 时（如微信，推荐避开锁屏）"
            }
        }
        var instruction: String {
            switch self {
            case .charger: "选「充电器」和「已连接」，设为「立即运行」。"
            case .alarm: "选「闹钟」和「停止时」，指定起床闹钟，设为「立即运行」。"
            case .openApp: "选「App」和「打开时」，选微信等每天必开 App，设为「立即运行」。"
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("再花 30 秒，开启每天自动同步")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text("设置一次后，每天无需手动打开 HealthBridge。手机锁定时若无法读取，请解锁后再同步。日常切回桌面即可，请勿上滑关闭 HealthBridge，以便系统自动同步。")
                .font(.subheadline).foregroundStyle(BridgeStyle.secondary)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Trigger.allCases) { option in
                    Button { trigger = option } label: {
                        Label(option.title, systemImage: trigger == option ? "checkmark.circle.fill" : "circle")
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(trigger == option ? .isSelected : [])
                }
            }
            Text("1. 打开「快捷指令」，进入「自动化」，新建个人自动化。")
            Text("2. \(trigger.instruction)")
            Text("3. 搜索 HealthBridge，选择「同步健康数据」。")
            Button("打开快捷指令 App", systemImage: "arrow.up.right") {
                if let url = URL(string: "shortcuts://") { UIApplication.shared.open(url) }
            }
            .buttonStyle(BridgeButtonStyle())
            Button("我已设置好自动同步") {
                status = .configured
                onClose()
            }
            .frame(minHeight: 44)
            .accessibilityIdentifier("complete-shortcuts-guide")
            Button("稍后再说") {
                if status == .pending { status = .dismissed }
                onClose()
            }
            .frame(minHeight: 44)
            .foregroundStyle(BridgeStyle.secondary)
            .accessibilityIdentifier("dismiss-shortcuts-guide")
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .background(BridgeStyle.surface, in: RoundedRectangle(cornerRadius: 20))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("family-shortcuts-guide")
    }
}

struct BridgePrivacyControls: View {
    @ObservedObject var model: AppModel
    @State private var action: BridgeRemovalAction?
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Divider().overlay(BridgeStyle.line)
            Button { action = .disconnect } label: {
                Text("断开同步").frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }.accessibilityIdentifier("disconnect-sync")
            Button(role: .destructive) { action = .deleteLocal } label: {
                Text("删除本机数据").frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }.accessibilityIdentifier("delete-local-data")
            if model.removalActive { ProgressView("正在清理…") }
            if let message = model.removalMessage {
                BridgeError(message: message, identifier: "removal-message")
            }
        }
        .buttonStyle(.plain)
        .disabled(model.removalActive)
        .alert(
            action == .deleteLocal ? "删除本机数据？" : "断开同步？",
            isPresented: Binding(get: { action != nil }, set: { if !$0 { action = nil } }),
            presenting: action
        ) { selected in
            Button(selected == .deleteLocal ? "删除本机数据" : "断开同步", role: .destructive) {
                Task { await model.removeLocalData(selected) }
                action = nil
            }
            .accessibilityIdentifier("confirm-local-removal")
            Button("取消", role: .cancel) { action = nil }.accessibilityIdentifier("cancel-local-removal")
        } message: { selected in
            Text(selected == .deleteLocal
                 ? (model.isRelayMode
                    ? "将清除本机配对、凭据、缓存和所有未获 Mac 入库回执的批次（包括云端已收件），这些本机数据将丢失且可能无法补回。不会删除 Apple 健康、云端或 Mac 仓库数据。"
                    : "将清除本机配对、凭据、缓存及所有待上传和失败队列，未上传数据会丢失。不会删除 Apple 健康或服务端数据。")
                 : (model.isFamilyRelay
                    ? "将停止同步并移除本机上传凭据，保留读取位置和未确认批次。恢复时请让机主在 Mac 撤销旧配对，并为原设备选择「重新配对」。"
                    : (model.isRelayMode && model.syncState.relayDataMode == .personal
                       ? "将停止同步并移除本机上传凭据，保留读取位置和未确认批次。切换家庭配对前，请确认旧批次已全部收到 Mac 入库回执。"
                       : "将停止同步并移除活动传输凭据，保留未确认队列及其签名身份。云端和 Mac 数据保留，远端凭据需另行撤销。")))
        }
    }
}
