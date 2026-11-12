import SwiftUI

/// Only observed state determines the result. A status fetch or an empty queue alone is not an upload.
enum SyncPresentation: Equatable {
    case syncing, paused, failed(SyncErrorCategory), pending, processing, uploaded, ready

    init(state: SyncViewState) {
        if state.isSyncing { self = .syncing }
        else if state.isPaused { self = .paused }
        else if let error = state.errorCategory { self = .failed(error) }
        else if state.localPendingCount > 0 { self = .pending }
        else if state.serverStatusIsCurrent && state.serverProcessingBacklogCount > 0 { self = .processing }
        else if state.serverStatusIsCurrent && state.lastSuccessAt != nil { self = .uploaded }
        else { self = .ready }
    }

    var title: String {
        switch self {
        case .syncing: "正在同步"
        case .paused: "同步已暂停"
        case .failed(.network): "连接中断"
        case .failed(.timeout): "连接超时"
        case .failed(.server): "服务暂不可用"
        case .failed(.healthData): "读取未完成"
        case .failed(.pairing): "需要更新连接"
        case .failed(.contract): "数据格式不兼容"
        case .failed(.conflict): "批次冲突"
        case .failed(.unknown): "同步未完成"
        case .pending: "等待上传"
        case .processing: "服务处理中"
        case .uploaded: "上传完成"
        case .ready: "可以同步"
        }
    }

    var icon: String {
        switch self {
        case .syncing: "arrow.triangle.2.circlepath"
        case .paused: "pause"
        case .failed(.network), .failed(.timeout): "wifi.slash"
        case .failed: "exclamationmark.circle"
        case .pending: "arrow.up"
        case .processing: "clock"
        case .uploaded: "checkmark"
        case .ready: "arrow.up.arrow.down"
        }
    }
}

struct SyncStatusView: View {
    @ObservedObject var model: AppModel
    var showData: () -> Void = {}
    @State private var selectionPresented = false
    @Environment(\.dynamicTypeSize) private var typeSize
    private var phase: SyncPresentation { SyncPresentation(state: model.syncState) }
    private var displayedTitle: String {
        let state = model.syncState
        guard state.isRelay, !state.isSyncing, !state.isPaused, state.errorCategory == nil else { return phase.title }
        if state.relayNeedsAttention > 0 || state.relayLocalIssue != nil { return "需处理" }
        if state.relayPendingUpload > 0 { return "待上传" }
        if state.relayAwaitingMac > 0 { return "云端已收件，等待 Mac" }
        return state.lastSuccessAt == nil ? "可以同步" : "Mac 已入库"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                BridgeHeader(title: "同步", help: BridgeHelp.sync, identifier: "sync-status-title")
                VStack(alignment: .leading, spacing: 18) {
                    if phase == .syncing {
                        ProgressView().controlSize(.large).frame(width: 58, height: 58)
                    } else {
                        Image(systemName: phase.icon).font(.title)
                            .frame(width: 58, height: 58)
                            .background(BridgeStyle.disabled, in: Circle()).accessibilityHidden(true)
                    }
                    Text(model.hasRequestedAllSelectedGroups ? displayedTitle : "确认读取权限")
                        .font(.title.weight(.semibold))
                        .accessibilityIdentifier("sync-result-title")
                    if phase == .paused || phase == .failed(.network) {
                        Text("待上传数据保留在本机").font(.subheadline)
                            .foregroundStyle(BridgeStyle.secondary)
                    } else if let date = model.syncState.lastSuccessAt {
                        Text(date.formatted(date: .abbreviated, time: .shortened))
                            .font(.subheadline).foregroundStyle(BridgeStyle.secondary)
                            .accessibilityLabel("上次上传成功：\(date.formatted())")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(24)
                .background(phase == .paused || model.syncState.errorCategory != nil
                            ? BridgeStyle.surface : BridgeStyle.background,
                            in: RoundedRectangle(cornerRadius: 24))
                if model.syncState.isRelay {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("密文中转 · 仅合成数据").font(.headline)
                        Text("待上传：\(model.syncState.relayPendingUpload)").accessibilityIdentifier("relay-pending-count")
                        Text("云端已收件，等待 Mac：\(model.syncState.relayAwaitingMac)").accessibilityIdentifier("relay-awaiting-count")
                        Text("需处理：\(model.syncState.relayNeedsAttention)").accessibilityIdentifier("relay-attention-count")
                        Text("分析更新时间：暂不可用").foregroundStyle(BridgeStyle.secondary)
                        Text("Mac 入库回执不代表分析已完成。未确认批次保留在本机。")
                            .font(.caption).foregroundStyle(BridgeStyle.secondary)
                    }.accessibilityElement(children: .contain).accessibilityIdentifier("relay-queue-state")
                } else { queueSummary }
                if let issue = model.syncState.relayLocalIssue {
                    BridgeError(message: issue, identifier: "relay-local-issue")
                }
                if let error = model.syncState.errorText {
                    BridgeError(message: error, identifier: "sync-error-text")
                }
                Button(action: showData) {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack {
                            Text("读取范围").font(.headline)
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(BridgeStyle.secondary)
                        }
                        if !typeSize.isAccessibilitySize {
                            HStack {
                                ForEach(HealthDataGroup.displayOrder.filter { model.selectedGroups.contains($0) }, id: \.self) { group in
                                    VStack(spacing: 7) {
                                        BridgeIcon(name: group.systemImage)
                                        Text(group.shortName).font(.caption).foregroundStyle(BridgeStyle.secondary)
                                    }.frame(maxWidth: .infinity)
                                }
                            }
                        }
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityIdentifier("sync-data-entry")
            }.padding(20)
        }
        .safeAreaInset(edge: .bottom) { primaryAction.padding(20).background(BridgeStyle.background) }
        .sheet(isPresented: $selectionPresented) {
            NavigationStack { HealthSelectionView(model: model) }
        }
    }

    private var queueSummary: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 24))
                                                : AnyLayout(HStackLayout(alignment: .top, spacing: 24))
        return layout {
            queue("本地待上传", value: "\(model.syncState.localPendingCount)", identifier: "local-pending-value")
            queue("服务待处理", value: model.syncState.serverStatusIsCurrent && !model.syncState.isPaused
                  ? "\(model.syncState.serverProcessingBacklogCount)" : "—", identifier: "server-backlog-value")
        }.padding(.horizontal, 20)
    }

    private func queue(_ title: String, value: String, identifier: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline).foregroundStyle(BridgeStyle.secondary)
            Text(value).font(.largeTitle.weight(.medium)).monospacedDigit()
                .accessibilityIdentifier(identifier)
                .accessibilityLabel(value == "—" ? "状态未更新" : value)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var primaryAction: some View {
        if phase == .paused {
            Button { model.setPaused(false) } label: { Label("恢复同步", systemImage: "play") }
                .buttonStyle(BridgeButtonStyle()).disabled(model.isBusy || model.requiresRemovalRetry)
                .accessibilityIdentifier("resume-sync-button")
        } else if !model.hasRequestedAllSelectedGroups || model.syncState.errorCategory == .healthData {
            Button("确认读取权限") { selectionPresented = true }
                .buttonStyle(BridgeButtonStyle()).disabled(model.isBusy || model.requiresRemovalRetry)
                .accessibilityIdentifier("review-authorization-button")
        } else {
            let retry = model.syncState.errorCategory != nil || model.syncState.relayNeedsAttention > 0
            let needsRemediation = model.syncState.errorCategory == .contract || model.syncState.errorCategory == .conflict
            HStack(spacing: 12) {
                Button { Task { if retry { await model.retryFailed() } else { await model.syncNow() } } } label: {
                    if model.syncState.isSyncing { ProgressView("正在同步…").tint(.white) }
                    else { Label(needsRemediation ? "修复后重试" : (retry ? "重试失败项" : "立即同步"), systemImage: "arrow.triangle.2.circlepath") }
                }
                .buttonStyle(BridgeButtonStyle()).disabled(model.isBusy || model.requiresRemovalRetry)
                .accessibilityIdentifier(retry ? "retry-failed-button" : "manual-sync-button")
                if needsRemediation {
                    BridgeInfoButton(title: "处理同步问题", text: "已停止自动重试。请先修复本地服务版本、配置或批次冲突，再点“修复后重试”。修复前保留队列，不要更换设备标识。", identifier: "sync-recovery-info")
                }
            }
        }
    }
}
