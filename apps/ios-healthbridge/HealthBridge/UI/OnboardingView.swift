import SwiftUI

struct OnboardingView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Text("HealthBridge")
                        .font(.largeTitle.bold())
                        .accessibilityIdentifier("onboarding-title")

                    onboardingStep(
                        title: "1. 本地优先",
                        text: "健康数据仅在这台 iPhone 与你配置的本地 Server 之间同步。用于 wellness / 自我管理，不提供诊断。",
                        identifier: "onboarding-value-step"
                    )

                    VStack(alignment: .leading, spacing: 12) {
                        Text("2. 选择核心读取权限")
                            .font(.headline)
                            .accessibilityIdentifier("onboarding-authorization-step")
                        Text("HealthBridge 只读取所选数据，不会写入 HealthKit。")
                        if model.syncState.isPaired {
                            Text("本地 Server 已配对，请先请求所选核心读取权限。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("paired-awaiting-authorization")
                        }
                        ForEach(HealthDataGroup.allCases, id: \.self) { group in
                            Toggle(
                                isOn: Binding(
                                    get: { model.selectedGroups.contains(group) },
                                    set: { isSelected in
                                        model.setGroup(group, selected: isSelected)
                                    }
                                )
                            ) {
                                Label(group.displayName, systemImage: group.systemImage)
                            }
                        }
                        Button("请求所选核心读取权限") {
                            Task { await model.requestAuthorization() }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.selectedGroups.isEmpty)
                        .accessibilityIdentifier("request-health-authorization")
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        Text("3. 配对与同步状态")
                            .font(.headline)
                            .accessibilityIdentifier("onboarding-pairing-step")
                        Text("保存本地 Server 配对后进入同步状态，查看本地队列与 Server 处理进度。")
                        PairingView(model: model)
                    }
                }
                .padding()
            }
        }
    }

    private func onboardingStep(
        title: String,
        text: String,
        identifier: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            Text(text)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }
}

extension HealthDataGroup {
    var displayName: String {
        switch self {
        case .activity: "活动与运动"
        case .sleep: "睡眠"
        case .heart: "心率与体能"
        case .body: "身体指标"
        }
    }

    var systemImage: String {
        switch self {
        case .activity: "figure.walk"
        case .sleep: "bed.double"
        case .heart: "heart"
        case .body: "scalemass"
        }
    }
}
