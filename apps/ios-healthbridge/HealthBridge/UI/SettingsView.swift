import SwiftUI

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @State private var pairingPresented = false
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
                }
                BridgePrivacyControls(model: model)
            }.padding(20)
        }
        .sheet(isPresented: $pairingPresented) { NavigationStack { PairingView(model: model) } }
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
