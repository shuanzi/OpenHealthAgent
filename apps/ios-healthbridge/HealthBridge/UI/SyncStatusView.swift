import SwiftUI

struct SyncStatusView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        NavigationStack {
            List {
                Section("同步队列") {
                    LabeledContent("本地待上传") {
                        Text("\(model.syncState.localPendingCount)")
                            .accessibilityIdentifier("local-pending-value")
                    }
                    LabeledContent("Server 待处理") {
                        Text("\(model.syncState.serverProcessingBacklogCount)")
                            .accessibilityIdentifier("server-backlog-value")
                    }
                }

                Section("状态") {
                    LabeledContent("配对", value: model.syncState.isPaired ? "已配对" : "未配对")
                    LabeledContent("Server", value: model.syncState.serverStatus ?? "未知")
                    LabeledContent("上次成功", value: lastSuccessText)
                    if model.syncState.isPaused {
                        Text("同步已暂停")
                            .foregroundStyle(.orange)
                    }
                    if let errorText = model.syncState.errorText {
                        Text(errorText)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("sync-error-text")
                    }
                }

                Section("HealthKit 读取请求") {
                    ForEach(HealthDataGroup.allCases, id: \.self) { group in
                        LabeledContent(
                            group.displayName,
                            value: authorizationText(for: group)
                        )
                    }
                }

                Section("控制") {
                    Toggle(
                        "暂停同步",
                        isOn: Binding(
                            get: { model.syncState.isPaused },
                            set: model.setPaused
                        )
                    )
                    .accessibilityIdentifier("pause-sync-toggle")
                    Text(model.syncState.isPaused ? "同步已暂停" : "同步运行中")
                        .accessibilityIdentifier("pause-sync-state")
                    Button("立即同步") {
                        Task { await model.syncNow() }
                    }
                    .disabled(model.syncState.isPaused || model.syncState.isSyncing)
                    .accessibilityIdentifier("manual-sync-button")
                    Button("重试失败项") {
                        Task { await model.retryFailed() }
                    }
                    .disabled(model.syncState.isPaused || model.syncState.isSyncing)
                    .accessibilityIdentifier("retry-failed-button")
                }

                Section("本地 Server 配对") {
                    DisclosureGroup("更新配对") {
                        PairingView(model: model)
                    }
                }

                Section {
                    Text("HealthBridge 用于 wellness / 自我管理，不提供医疗诊断。数据仅同步到你配置的本地 Server。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("同步状态")
            .accessibilityIdentifier("sync-status-title")
        }
    }

    private var lastSuccessText: String {
        guard let date = model.syncState.lastSuccessAt else { return "尚无" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    private func authorizationText(for group: HealthDataGroup) -> String {
        switch model.syncState.authorizationStates[group] ?? .notRequested {
        case .notRequested: "未请求"
        case .requested: "已请求"
        case .dataAvailable: "数据可用"
        case .noVisibleDataOrCheckSettings: "需检查 Health 设置或暂无数据"
        case .error: "读取错误"
        }
    }
}
