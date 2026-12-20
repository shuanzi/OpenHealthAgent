import SwiftUI

struct RootView: View {
    @ObservedObject private var model: AppModel
    @State private var coreWasReached: Bool

    @MainActor
    init(model: AppModel) {
        self.model = model
        _coreWasReached = State(initialValue: model.isOnboardingComplete)
    }

    @MainActor
    init(isOnboardingComplete: Bool) {
        self.init(model: .uiTest(stateName: isOnboardingComplete ? "status" : "onboarding"))
    }

    var body: some View {
        Group {
            if model.isPreparingStorage {
                StoragePreparingView()
            } else if !model.isAvailable {
                StorageUnavailableView()
            } else if model.isOnboardingComplete || (coreWasReached && model.syncState.isPaired) {
                CoreTabsView(model: model)
            } else {
                OnboardingView(model: model)
            }
        }
        .background(BridgeStyle.background)
        .foregroundStyle(BridgeStyle.ink)
        .tint(BridgeStyle.ink)
        .preferredColorScheme(.light)
        .onChange(of: model.isOnboardingComplete) { _, complete in
            if complete { coreWasReached = true }
        }
        .onChange(of: model.syncState.isPaired) { _, paired in
            if !paired { coreWasReached = false }
        }
    }
}

private struct StoragePreparingView: View {
    var body: some View {
        VStack(spacing: 16) {
            ProgressView()
            Text("正在准备本地健康存储…").font(.headline)
            Text("首次升级可能需要几秒，请保持屏幕解锁，现有数据会自动保留。")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.padding(32)
    }
}

private enum CoreTab: String, CaseIterable {
    case sync = "同步", data = "数据", settings = "设置"
    var icon: String {
        switch self {
        case .sync: "arrow.up.arrow.down"
        case .data: "heart"
        case .settings: "slider.horizontal.3"
        }
    }
    var identifier: String {
        switch self {
        case .sync: "tab-sync"
        case .data: "tab-data"
        case .settings: "tab-settings"
        }
    }
}

private struct CoreTabsView: View {
    @ObservedObject var model: AppModel
    @State private var tab: CoreTab = .sync
    @State private var dailySelection = DailyDateSelection()
    @State private var readingRange = false

    var body: some View {
        ZStack {
            switch tab {
            case .sync:
                SyncStatusView(model: model) {
                    if model.supportsDailyPage { readingRange = true }
                    else { tab = .data }
                }
                .sheet(isPresented: $readingRange) { HealthReadingRange(model: model) }
            case .data:
                if model.supportsDailyPage { DailyHealthView(model: model, selection: $dailySelection) }
                else { HealthDataView(model: model) }
            case .settings: SettingsView(model: model)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack(spacing: 0) {
                ForEach(CoreTab.allCases, id: \.self) { item in
                    let title = model.supportsDailyPage && item == .data ? "每日" : item.rawValue
                    Button { tab = item } label: {
                        VStack(spacing: 5) {
                            Image(systemName: item.icon).font(.system(size: 21))
                                .foregroundStyle(tab == item ? .white : Color(white: 0.627))
                            Text(title).font(.caption2.weight(.semibold))
                                .foregroundStyle(tab == item ? BridgeStyle.selected : Color(white: 0.627))
                        }
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .padding(.vertical, 8).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(title)
                    .accessibilityAddTraits(tab == item ? .isSelected : [])
                    .accessibilityIdentifier(item.identifier)
                }
            }
            .background(.black, in: RoundedRectangle(cornerRadius: 34))
            .padding(.horizontal, 16).padding(.bottom, 8)
            .background(BridgeStyle.background)
        }
    }
}

struct HealthReadingRange: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            HealthDataView(model: model)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                            .accessibilityIdentifier("dismiss-reading-range")
                    }
                }
        }
    }
}

private struct StorageUnavailableView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                BridgeHeader(title: "暂时无法使用", help: "受保护的本地存储无法打开。恢复前不能授权、连接或同步。请保留现有数据；若重开 App 后仍未恢复，检查设备状态后再试。", identifier: "storage-unavailable-title")
                VStack(alignment: .leading, spacing: 24) {
                    Image(systemName: "lock").font(.largeTitle).accessibilityHidden(true)
                    Text("本地存储不可用").font(.title.weight(.semibold))
                    Text("采集与上传已停止").font(.subheadline)
                        .foregroundStyle(BridgeStyle.secondary)
                        .accessibilityIdentifier("production-unavailable-message")
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(24)
                .background(BridgeStyle.surface, in: RoundedRectangle(cornerRadius: 24))
                Text("重新打开 App 后重试。\n请保留现有数据。")
                    .font(.subheadline).foregroundStyle(BridgeStyle.secondary)
            }.padding(20)
        }
    }
}
