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
        if model.isOnboardingComplete {
            SyncStatusView(model: model)
        } else {
            OnboardingView(model: model)
        }
    }
}
