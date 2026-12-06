import SwiftUI

struct HealthDataView: View {
    @ObservedObject var model: AppModel
    @State private var selectionPresented = false
    @State private var enhancedSelectionFailed = false
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                BridgeHeader(title: "健康数据", help: BridgeHelp.reading, identifier: "health-data-title")
                VStack(spacing: 0) {
                    ForEach(HealthDataGroup.displayOrder, id: \.self) { group in
                        HStack(spacing: 14) {
                            BridgeIcon(name: group.systemImage)
                            VStack(alignment: .leading, spacing: 6) {
                                Text(group.displayName).font(.headline)
                                Text(model.selectedGroups.contains(group)
                                     ? (model.syncState.authorizationStates[group] ?? .notRequested).displayName : "未选择")
                                    .font(.subheadline).foregroundStyle(BridgeStyle.secondary)
                                    .accessibilityIdentifier("data-state-\(group.rawValue)")
                            }
                            Spacer(minLength: 0)
                        }.padding(.vertical, 18)
                        if group != HealthDataGroup.displayOrder.last { Divider().overlay(BridgeStyle.line) }
                    }
                }
                if model.supportsOptionalEnhancedRead {
                    optionalEnhancedSection
                }
                if model.syncState.errorCategory == .healthData {
                    BridgeError(message: SyncErrorCategory.healthData.userMessage, identifier: "health-read-error")
                }
            }.padding(20)
        }
        .safeAreaInset(edge: .bottom) {
            Button("调整读取范围") { selectionPresented = true }
                .buttonStyle(BridgeButtonStyle(secondary: true))
                .disabled(model.isBusy || model.requiresRemovalRetry)
                .accessibilityIdentifier("adjust-health-selection")
                .padding(20).background(BridgeStyle.background)
        }
        .sheet(isPresented: $selectionPresented) {
            NavigationStack { HealthSelectionView(model: model) }
        }
    }

    private var optionalEnhancedSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(
                get: { model.selectedGroups.contains(.optionalEnhanced) },
                set: { enabled in
                    Task {
                        enhancedSelectionFailed = false
                        let saved = await model.setOptionalEnhancedEnabled(enabled)
                        enhancedSelectionFailed = !saved
                    }
                }
            )) {
                HStack(spacing: 14) {
                    BridgeIcon(name: HealthDataGroup.optionalEnhanced.systemImage)
                    Text(HealthDataGroup.optionalEnhanced.displayName).font(.headline)
                }
            }
            .tint(.black)
            .disabled(model.isBusy || model.requiresRemovalRetry)
            .accessibilityIdentifier("select-optional-enhanced")
            Text("家庭配对可选读夜间体征、长辈机能、运动努力度和生活记录。核心数据可独立授权与同步。")
                .font(.subheadline).foregroundStyle(BridgeStyle.secondary)
            if enhancedSelectionFailed {
                BridgeError(message: "未能更新可选增强指标的读取范围，请重试。", identifier: "optional-enhanced-error")
            }
        }
    }
}

extension AuthorizationGroupState {
    var displayName: String {
        switch self {
        case .notRequested: "未请求读取"
        case .requested: "已请求读取"
        case .dataAvailable: "有可见数据"
        case .noVisibleDataOrCheckSettings: "暂无可见数据"
        case .error: "读取失败"
        }
    }
}
