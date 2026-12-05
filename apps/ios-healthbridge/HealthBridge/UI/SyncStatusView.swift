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
    @State private var resultsPresented = false
    @AppStorage(ShortcutsOnboardingCard.storageKey) private var shortcutsStatus: ShortcutsGuideStatus = .pending
    @Environment(\.dynamicTypeSize) private var typeSize
    private var phase: SyncPresentation { SyncPresentation(state: model.syncState) }
    private var displayedTitle: String {
        let state = model.syncState
        guard state.isRelay, !state.isSyncing, !state.isPaused, state.errorCategory == nil else { return phase.title }
        if state.relayNeedsAttention > 0 || state.relayLocalIssue != nil { return "需处理" }
        if state.relayPendingUpload > 0 { return "待上传" }
        if state.relayAwaitingMac > 0 { return model.isFamilyRelay ? "已加密发送，等待家人 Mac" : "云端已收件，等待 Mac" }
        if model.historicalBackfillPending { return "历史回补待继续" }
        if model.isFamilyRelay {
            if model.familyCollectionResult == .queriedSelectedTypes(hasNewData: false) { return "本次没有可见的新数据" }
            return state.relayCommittedCount > 0 ? "家人 Mac 已收妥" : "等待首次同步"
        }
        return state.lastSuccessAt == nil ? "可以同步" : "Mac 已入库"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                BridgeHeader(title: "同步", help: BridgeHelp.sync, identifier: "sync-status-title")
                VStack(alignment: .leading, spacing: 18) {
                    if model.isFamilyOnboarding && model.syncState.relayCommittedCount == 0 {
                        Text("第 3/3 步 · 首次同步")
                            .font(.subheadline.weight(.semibold))
                            .accessibilityIdentifier("family-onboarding-step-3")
                    }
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
                    } else if !model.isFamilyRelay, let date = model.syncState.lastSuccessAt {
                        Text(date.formatted(date: .abbreviated, time: .shortened))
                            .font(.subheadline).foregroundStyle(BridgeStyle.secondary)
                            .accessibilityLabel(model.syncState.isRelay ? "上次入库确认：\(date.formatted())" : "上次上传成功：\(date.formatted())")
                    }
                    if model.isFamilyRelay { familySyncProgress }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(24)
                .background(phase == .paused || model.syncState.errorCategory != nil
                            ? BridgeStyle.surface : BridgeStyle.background,
                            in: RoundedRectangle(cornerRadius: 24))
                if model.isFamilyRelay {
                    DisclosureGroup("同步技术详情") { relayQueueDetails.padding(.top, 12) }
                        .accessibilityIdentifier("family-sync-technical-details")
                    if shortcutsStatus == .pending && showsShortcutsGuide {
                        ShortcutsOnboardingCard()
                    }
                } else if model.syncState.isRelay {
                    relayQueueDetails
                } else { queueSummary }
                if model.canViewResults {
                    Button { resultsPresented = true } label: {
                        HStack {
                            Text("查看处理结果").font(.headline)
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(BridgeStyle.secondary)
                        }
                        .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("relay-results-entry")
                }
                if let issue = model.syncState.relayLocalIssue {
                    BridgeError(message: issue, identifier: "relay-local-issue")
                }
                if let status = model.historicalBackfillStatusText, !model.isCollectingBackfill {
                    Text(status)
                        .font(.subheadline).foregroundStyle(BridgeStyle.secondary)
                        .accessibilityIdentifier("historical-backfill-pending")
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
        .sheet(isPresented: $resultsPresented, onDismiss: model.hideProcessingResults) {
            NavigationStack { RelayResultsView(model: model) }
        }
        .onChange(of: model.canViewResults) { _, available in
            if !available { resultsPresented = false }
        }
    }

    private var showsShortcutsGuide: Bool {
        let state = model.syncState
        return state.relayCommittedCount > 0 || (!state.isSyncing && state.errorCategory == nil
            && state.localPendingCount == 0 && model.familyCollectionResult == .queriedSelectedTypes(hasNewData: false))
    }

    private var familySyncProgress: some View {
        let state = model.syncState
        let reading = state.isSyncing && model.syncOperationActive && model.familyCollectionResult == nil
        let read = state.localPendingCount > 0 || state.relayLastSyncedAt != nil
            || model.familyCollectionResult == .queriedSelectedTypes(hasNewData: true)
            || model.familyCollectionResult == .queriedSelectedTypes(hasNewData: false)
        let sent = state.relayPendingUpload == 0 && state.relayNeedsAttention == 0
            && (state.relayAwaitingMac > 0 || state.relayCommittedCount > 0)
        let received = sent && state.relayAwaitingMac == 0 && state.relayCommittedCount > 0
        let checkedWithoutData = model.familyCollectionResult == .queriedSelectedTypes(hasNewData: false)
            && state.localPendingCount == 0
        let sendStatus: String
        if reading { sendStatus = "待读取" }
        else if state.relayNeedsAttention > 0 { sendStatus = "需处理" }
        else if checkedWithoutData { sendStatus = "暂无新数据" }
        else if sent { sendStatus = "已发送" }
        else if state.isSyncing && state.relayPendingUpload > 0 { sendStatus = "正在发送" }
        else { sendStatus = "待发送" }
        return VStack(alignment: .leading, spacing: 14) {
            syncStep("读取 Apple 健康", status: reading ? "正在读取" : (read ? "已读取" : "待开始"),
                     completed: read && !reading)
            syncStep("加密发送至中转", status: sendStatus, completed: sent && !reading && !checkedWithoutData)
            syncStep("家人 Mac 已收妥", status: reading ? "待读取" : (received ? "已收妥" : (state.relayAwaitingMac > 0
                ? "等待 Mac 收取" : "待确认")), completed: received && !reading)
        }
        .accessibilityIdentifier("family-sync-progress")
    }

    private func syncStep(_ title: String, status: String, completed: Bool) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(status).font(.caption).foregroundStyle(BridgeStyle.secondary)
            }
        } icon: {
            Image(systemName: completed ? "checkmark.circle.fill" : "circle")
        }
        .accessibilityElement(children: .combine)
    }

    private var relayQueueDetails: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.historicalBackfillPending {
                Text("以下为已提交批次的上传和 Mac 确认状态；历史读取进度见回补提示。")
                    .font(.caption).foregroundStyle(BridgeStyle.secondary)
                    .accessibilityIdentifier("historical-backfill-batch-status")
            }
            Text(model.isFamilyRelay ? "家庭健康仓库 · 只读采集" : model.syncState.relayDataMode == .personal
                 ? "密文中转 · 个人健康数据（只读）" : "密文中转 · 仅合成数据").font(.headline)
                .accessibilityIdentifier("relay-mode-badge")
            Text("待上传：\(model.syncState.relayPendingUpload)").accessibilityIdentifier("relay-pending-count")
            Text(model.isFamilyRelay ? "云端已收件（A1），等待 Mac：\(model.syncState.relayAwaitingMac)"
                 : "云端已收件，等待 Mac：\(model.syncState.relayAwaitingMac)")
                .accessibilityIdentifier("relay-awaiting-count")
            Text("需处理：\(model.syncState.relayNeedsAttention)").accessibilityIdentifier("relay-attention-count")
            if model.isFamilyRelay {
                Text("Mac 已可靠入库（A2）：\(model.syncState.relayCommittedCount) 批")
                    .accessibilityIdentifier("relay-committed-count")
                let date = model.syncState.relayLastSyncedAt ?? model.syncState.lastSuccessAt
                Text("最近同步：\(date?.formatted(date: .abbreviated, time: .shortened) ?? "尚未同步")")
                    .foregroundStyle(BridgeStyle.secondary)
                    .accessibilityIdentifier("relay-last-sync")
            } else {
                if !model.canViewResults {
                    Text("分析更新时间：暂不可用").foregroundStyle(BridgeStyle.secondary)
                }
                Text("Mac 入库回执不代表分析已完成。未确认批次保留在本机。")
                    .font(.caption).foregroundStyle(BridgeStyle.secondary)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("relay-queue-state")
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
                    else {
                        Label(needsRemediation ? "修复后重试" : (retry ? "重试失败项" : "立即同步"),
                              systemImage: "arrow.triangle.2.circlepath")
                    }
                }
                .buttonStyle(BridgeButtonStyle()).disabled(model.isBusy || model.requiresRemovalRetry)
                .accessibilityIdentifier(retry && !model.isFamilyRelay ? "retry-failed-button" : "manual-sync-button")
                if needsRemediation {
                    BridgeInfoButton(title: "处理同步问题", text: "已停止自动重试。请先修复本地服务版本、配置或批次冲突，再点“修复后重试”。修复前保留队列，不要更换设备标识。", identifier: "sync-recovery-info")
                }
            }
        }
    }
}

private struct RelayResultsView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    private var status: String {
        if model.resultLoadFailed { return "暂时无法获取处理结果" }
        switch model.resultSnapshot?.availability {
        case .authorizationDenied: return "无法验证当前配对授权"
        case .unavailable: return "暂时无法获取新结果"
        case .waiting: return "已入库，尚未收到处理结果"
        case .ready:
            return model.resultSnapshot?.waitingForMoreRecent == true
                ? "较近批次已入库，尚未收到结果" : "处理结果可查看"
        case .noResult: return "暂无可显示的处理结果"
        case nil: return model.resultRefreshing ? "正在读取处理结果" : "刷新以查看处理结果"
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text(status).font(.headline).accessibilityIdentifier("relay-results-status")
                    #if DEBUG
                    .accessibilityValue(model.rm5ResultEvidence)
                    #endif
                if model.resultRefreshing { ProgressView() }
                resultDetail
                Button("刷新处理结果", action: model.refreshProcessingResults)
                    .buttonStyle(BridgeButtonStyle())
                    .disabled(model.resultRefreshing || !model.canViewResults)
                    .accessibilityIdentifier("relay-results-refresh")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
        .background(BridgeStyle.background)
        .navigationTitle("处理结果")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        .onAppear(perform: model.refreshProcessingResults)
    }

    @ViewBuilder private var resultDetail: some View {
        if let snapshot = model.resultSnapshot, let result = snapshot.latest {
            let isPrevious = snapshot.waitingForMoreRecent || snapshot.availability == .unavailable
            VStack(alignment: .leading, spacing: 12) {
                Text(isPrevious ? "上次验证的结果" : "最近有结果的已确认批次")
                    .font(.headline)
                Text("Mac 处理完成时间：\(Date(timeIntervalSince1970: Double(result.completedAt)).formatted())")
                    .font(.subheadline).foregroundStyle(BridgeStyle.secondary)
                    .accessibilityIdentifier("relay-results-completed-at")
                Text(model.syncState.relayDataMode == .personal ? "个人日汇总快照（步数与睡眠）" : "合成日汇总快照")
                    .font(.subheadline).foregroundStyle(BridgeStyle.secondary)
                if result.dailyMetrics.isEmpty {
                    Text("本次未生成步数或睡眠摘要")
                } else {
                    Text("覆盖日期").font(.headline)
                    ForEach(result.dailyMetrics) { day in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(day.date).font(.headline)
                            Text("步数：\(format(day.stepsX100, unit: "步"))")
                                .accessibilityIdentifier("relay-results-steps-\(day.date)")
                            Text("睡眠时长：\(format(day.sleepCentiHours, unit: "小时"))")
                                .accessibilityIdentifier("relay-results-sleep-\(day.date)")
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(BridgeStyle.surface, in: RoundedRectangle(cornerRadius: 16))
        }
    }

    private func format(_ value: Int64?, unit: String) -> String {
        guard let value else { return "暂无数据" }
        let count = Decimal(value) / 100
        return "\(count.formatted(.number.precision(.fractionLength(0...2)))) \(unit)"
    }
}
