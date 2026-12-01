import SwiftUI

struct OnboardingView: View {
    @ObservedObject var model: AppModel
    @State private var step: Step
    @State private var managementPresented = false
    @State private var familySetup = false
    private enum Step { case welcome, selection, pairing }

    init(model: AppModel) {
        self.model = model
        _step = State(initialValue: model.hasRequestedAllSelectedGroups ? .pairing
                       : (model.syncState.isPaired ? .selection : .welcome))
    }

    var body: some View {
        NavigationStack {
            Group {
                switch step {
                case .welcome: welcome
                case .selection:
                    HealthSelectionView(model: model, onNext: { step = .pairing })
                case .pairing:
                    PairingView(model: model, isOnboarding: true, forceRelay: model.isRelayMode, preferFamily: familySetup)
                }
            }
            .toolbar {
                if step != .welcome {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            if model.isRelayMode && model.syncState.relayDataMode == .synthetic { step = .welcome }
                            else { step = step == .pairing ? .selection : .welcome }
                        } label: {
                            Label("返回", systemImage: "chevron.left")
                        }.disabled(model.isBusy)
                            .accessibilityIdentifier("onboarding-back")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { managementPresented = true } label: { Image(systemName: "ellipsis.circle") }
                        .frame(minWidth: 44, minHeight: 44)
                        .accessibilityLabel("本机数据管理")
                        .accessibilityIdentifier("onboarding-data-management")
                }
            }
            .sheet(isPresented: $managementPresented) {
                NavigationStack {
                    ScrollView { BridgePrivacyControls(model: model).padding(20) }
                        .navigationTitle("本机数据")
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { managementPresented = false } } }
                }
            }
        }
        .onChange(of: model.syncState.isPaired) { _, paired in
            if !paired { step = model.hasRequestedAllSelectedGroups ? .pairing : .welcome }
        }
        .onChange(of: model.localDataResetVersion) { _, _ in
            step = .welcome
            familySetup = false
            managementPresented = false
        }
    }

    private var welcome: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                BridgeHeader(title: "HealthBridge", help: BridgeHelp.about, identifier: "onboarding-title")
                VStack(spacing: 20) {
                    HStack(spacing: 28) {
                        Image(systemName: "iphone").font(.largeTitle)
                        Image(systemName: "arrow.right")
                        Image(systemName: "laptopcomputer").font(.largeTitle)
                    }.accessibilityHidden(true)
                    Text("iPhone → 本地服务").font(.subheadline)
                }
                .frame(maxWidth: .infinity).padding(28)
                .background(BridgeStyle.surface, in: RoundedRectangle(cornerRadius: 24))
                Label("只读 Apple 健康", systemImage: "heart").font(.headline)
                Label("连接本地服务", systemImage: "checkmark.shield").font(.headline)
                Label("随时暂停", systemImage: "hand.raised").font(.headline)
                Button("连接家庭健康仓库") {
                    Task {
                        if await model.startRelaySetup(mode: .personal) {
                            familySetup = true
                            step = .selection
                        }
                    }
                }
                .buttonStyle(BridgeButtonStyle()).disabled(model.isBusy || model.requiresRemovalRetry)
                .accessibilityIdentifier("start-family-relay")
                Button("配置个人密文中转（只读 Apple 健康）") {
                    Task { if await model.startRelaySetup(mode: .personal) { familySetup = false; step = .selection } }
                }
                    .buttonStyle(BridgeButtonStyle()).disabled(model.isBusy || model.requiresRemovalRetry)
                    .accessibilityIdentifier("start-personal-relay")
                Button("配置密文中转（仅合成数据）") {
                    Task { if await model.startRelaySetup(mode: .synthetic) { familySetup = false; step = .pairing } }
                }
                    .buttonStyle(BridgeButtonStyle()).disabled(model.isBusy || model.requiresRemovalRetry)
                    .accessibilityIdentifier("start-synthetic-relay")
                    #if DEBUG
                    .accessibilityValue(AppModel.rm5BuildObservation ?? "")
                    #endif
                if let message = model.pairingValidationMessage {
                    BridgeError(message: message, identifier: "onboarding-mode-error")
                }
                if model.requiresRemovalRetry, let message = model.removalMessage {
                    BridgeError(message: message, identifier: "onboarding-removal-error")
                }
            }.padding(20)
        }
        .safeAreaInset(edge: .bottom) {
            Button { if model.startDirectSetup() { familySetup = false; step = .selection } } label: { Label("开始设置", systemImage: "arrow.right") }
                .buttonStyle(BridgeButtonStyle())
                .disabled(model.isBusy || model.requiresRemovalRetry)
                .accessibilityIdentifier("start-setup")
                .padding(20).background(BridgeStyle.background)
        }
    }
}

struct HealthSelectionView: View {
    @ObservedObject var model: AppModel
    var onNext: (() -> Void)?
    @State private var groups: Set<HealthDataGroup>
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, onNext: (() -> Void)? = nil) {
        self.model = model
        self.onNext = onNext
        _groups = State(initialValue: model.selectedGroups)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                BridgeHeader(title: "选择读取范围", help: BridgeHelp.selection, identifier: "selection-title")
                ForEach(HealthDataGroup.displayOrder, id: \.self) { group in
                    Toggle(isOn: Binding(
                        get: { groups.contains(group) },
                        set: { if $0 { groups.insert(group) } else { groups.remove(group) } }
                    )) {
                        HStack(spacing: 14) {
                            BridgeIcon(name: group.systemImage)
                            Text(group.displayName).font(.headline)
                        }
                    }
                    .tint(.black)
                    .disabled(model.isBusy || model.requiresRemovalRetry || (groups.count == 1 && groups.contains(group)))
                    .accessibilityIdentifier("select-\(group.rawValue)")
                    if group != HealthDataGroup.displayOrder.last { Divider().overlay(BridgeStyle.line) }
                }
                if model.syncState.isPaired && !model.hasRequestedAllSelectedGroups {
                    Text("已配对，尚需确认读取权限").font(.subheadline)
                        .accessibilityIdentifier("paired-awaiting-authorization")
                }
                if model.syncState.errorCategory == .healthData || model.syncState.errorCategory == .unknown {
                    BridgeError(message: model.syncState.errorText ?? "读取请求未完成", identifier: "authorization-error")
                }
            }.padding(20)
        }
        .safeAreaInset(edge: .bottom) {
            Button {
                Task {
                    guard model.updateSelection(groups) else { return }
                    await model.requestAuthorization()
                    guard model.hasRequestedAllSelectedGroups, model.syncState.errorCategory != .healthData else { return }
                    if let onNext { onNext() } else { dismiss() }
                }
            } label: {
                if model.authorizationOperationActive { ProgressView("正在请求…").tint(.white) }
                else { Label(model.isRelayMode && model.syncState.relayDataMode == .synthetic
                             ? "保存合成数据范围" : (onNext == nil ? "保存读取范围" : "前往系统授权"), systemImage: "arrow.up.right") }
            }
            .buttonStyle(BridgeButtonStyle())
            .disabled(groups.isEmpty || model.isBusy || model.requiresRemovalRetry)
            .accessibilityIdentifier("request-health-authorization")
            .padding(20).background(BridgeStyle.background)
        }
        .toolbar {
            if onNext == nil {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(model.isBusy) }
            }
        }
        .interactiveDismissDisabled(model.isBusy)
    }
}

extension HealthDataGroup {
    static let displayOrder: [HealthDataGroup] = [.activity, .sleep, .heart, .body]
    var displayName: String {
        switch self {
        case .activity: "活动与运动"
        case .sleep: "睡眠"
        case .heart: "心率与体能"
        case .body: "身体指标"
        }
    }
    var shortName: String {
        switch self {
        case .activity: "活动"
        case .sleep: "睡眠"
        case .heart: "心率"
        case .body: "身体"
        }
    }
    var systemImage: String {
        switch self {
        case .activity: "figure.walk"
        case .sleep: "moon"
        case .heart: "heart"
        case .body: "scalemass"
        }
    }
}
