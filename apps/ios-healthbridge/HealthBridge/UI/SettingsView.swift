import SwiftUI
import UIKit

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @State private var pairingPresented = false
    @State private var shortcutsPresented = false
    @State private var backfillWindow: HistoricalBackfillWindow?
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
                }
                if model.isRelayMode && model.syncState.relayDataMode == .personal && model.syncState.isPaired {
                    historicalBackfillSection
                }
                BridgePrivacyControls(model: model)
            }.padding(20)
        }
        .sheet(isPresented: $pairingPresented) { NavigationStack { PairingView(model: model) } }
        .alert("补同步历史数据？", isPresented: Binding(
            get: { backfillWindow != nil }, set: { if !$0 { backfillWindow = nil } }
        ), presenting: backfillWindow) { window in
            Button(backfillConfirmationTitle(window)) {
                backfillWindow = nil
                Task { await model.startHistoricalBackfill(window) }
            }
            .accessibilityIdentifier("confirm-historical-backfill")
            Button("取消", role: .cancel) { backfillWindow = nil }
        } message: { window in
            Text(backfillConfirmationMessage(window))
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
                Text("当前最早回溯起点：\(formattedCutoff(cutoff))")
                    .font(.subheadline).accessibilityIdentifier("historical-sync-cutoff")
            }
            Text("无需解绑或清除本机数据，可断点续传。已同步记录会自动跳过或按身份去重。")
                .font(.subheadline).foregroundStyle(BridgeStyle.secondary)
            ForEach(HistoricalBackfillWindow.allCases) { window in
                Button { backfillWindow = window } label: {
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
        case .alreadyCovered: "已覆盖此范围，无需重新读取"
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
            "\(window.title)已包含在当前回补范围，将从已有位置继续，回溯起点为 \(formattedCutoff(cutoff))，不会重置读取进度。已同步记录会自动跳过或按身份去重。"
        case .alreadyCovered(let cutoff):
            "\(window.title)已覆盖，当前回溯起点为 \(formattedCutoff(cutoff))，无需重新读取。已同步记录会自动跳过或按身份去重。"
        }
    }

    private func formattedCutoff(_ cutoff: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: cutoff)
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
        case charger, alarm
        var id: Self { self }
        var title: String {
            switch self {
            case .charger: "🔌 连接充电器时（推荐）"
            case .alarm: "⏰ 起床闹钟停止时"
            }
        }
        var instruction: String {
            switch self {
            case .charger: "选「充电器」和「已连接」，设为「立即运行」。"
            case .alarm: "选「闹钟」和「停止时」，指定起床闹钟，设为「立即运行」。"
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("再花 30 秒，开启每天自动同步")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text("设置一次后，每天无需手动打开 HealthBridge。手机锁定时若无法读取，请解锁后再同步。")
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
