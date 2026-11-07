import SwiftUI

struct RootView: View {
    @ObservedObject private var model: AppModel

    @MainActor
    init(model: AppModel) {
        self.model = model
    }

    @MainActor
    init(isOnboardingComplete: Bool) {
        model = .uiTest(stateName: isOnboardingComplete ? "status" : "onboarding")
    }

    var body: some View {
        if !model.isAvailable {
            VStack(spacing: 16) {
                Image(systemName: "lock.trianglebadge.exclamationmark")
                    .font(.largeTitle)
                Text("HealthBridge 暂不可用")
                    .font(.title2.bold())
                Text(model.unavailableMessage ?? "无法打开受保护的本地存储。")
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("production-unavailable-message")
            }
            .padding()
        } else if model.isOnboardingComplete {
            SyncStatusView(model: model)
                .safeAreaInset(edge: .bottom) { BridgePrivacyControls(model: model) }
        } else {
            OnboardingView(model: model)
                .safeAreaInset(edge: .bottom) { BridgePrivacyControls(model: model) }
        }
    }
}


private struct BridgePrivacyControls: View {
    @ObservedObject var model: AppModel
    @State private var action: BridgeRemovalAction?

    var body: some View {
        VStack {
            HStack {
                Button("断开同步") { action = .disconnect }
                Button("删除本机 bridge 数据", role: .destructive) { action = .deleteLocal }
            }
            .disabled(model.removalActive)
            if let message = model.removalMessage {
                Text(message).font(.footnote)
            }
        }
        .padding().background(.regularMaterial)
        .confirmationDialog(
            action == .deleteLocal ? "删除本机 bridge 数据？" : "断开同步？",
            isPresented: Binding(get: { action != nil }, set: { if !$0 { action = nil } }),
            titleVisibility: .visible
        ) {
            Button("确认", role: .destructive) {
                if let selected = action { Task { await model.removeLocalData(selected) } }
            }
            Button("取消", role: .cancel) { action = nil }
        } message: {
            Text(action == .deleteLocal
                 ? "将清除配对、凭据、缓存及所有待上传/失败队列，未上传数据会丢失。HealthKit 与云端数据保留。"
                 : "将停止同步并移除本机配对凭据，保留待上传队列和云端数据。远端凭据需另行撤销。")
        }
    }
}
