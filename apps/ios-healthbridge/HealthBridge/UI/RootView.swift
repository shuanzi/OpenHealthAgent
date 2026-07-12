import SwiftUI

struct RootView: View {
    let isOnboardingComplete: Bool
    var body: some View {
        Text(isOnboardingComplete ? "同步状态" : "HealthBridge")
            .accessibilityIdentifier(isOnboardingComplete ? "sync-status-title" : "onboarding-title")
    }
}
