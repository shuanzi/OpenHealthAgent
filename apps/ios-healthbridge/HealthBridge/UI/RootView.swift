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
        } else {
            OnboardingView(model: model)
        }
    }
}
