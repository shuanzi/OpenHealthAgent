import SwiftUI

struct OnboardingView: View {
    @ObservedObject var model: AppModel
    @State private var step: Step
    @State private var sheet: Sheet?
    @State private var familySetup = false
    private enum Step { case welcome, selection, pairing }
    private enum Sheet: Hashable, Identifiable {
        case management
        case connections(UUID)
        var id: Self { self }
    }

    init(model: AppModel) {
        self.model = model
        _familySetup = State(initialValue: model.isFamilyOnboarding)
        _step = State(initialValue: model.hasRequestedAllSelectedGroups ? .pairing
                       : (model.syncState.isPaired || model.isFamilyOnboarding ? .selection : .welcome))
    }

    var body: some View {
        NavigationStack {
            Group {
                switch step {
                case .welcome: welcome
                case .selection:
                    HealthSelectionView(model: model, familyOnboarding: familySetup, onNext: { step = .pairing })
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
                    Button { sheet = .management } label: { Image(systemName: "ellipsis.circle") }
                        .frame(minWidth: 44, minHeight: 44)
                        .accessibilityLabel("本机数据管理")
                        .accessibilityIdentifier("onboarding-data-management")
                }
            }
            .sheet(item: $sheet) { destination in
                NavigationStack {
                    Group {
                        switch destination {
                        case .management:
                            ScrollView { BridgePrivacyControls(model: model).padding(20) }
                                .navigationTitle("本机数据")
                        case .connections:
                            connectionOptions(from: destination)
                                .navigationTitle("其他连接方式")
                        }
                    }
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { sheet = nil }
                                .disabled(destination != .management && model.isBusy)
                        }
                    }
                }
                .interactiveDismissDisabled(model.pairingOperationActive)
            }
        }
        .onChange(of: model.syncState.isPaired) { _, paired in
            if !paired { step = model.hasRequestedAllSelectedGroups ? .pairing : .welcome }
        }
        .onChange(of: model.localDataResetVersion) { _, _ in
            step = .welcome
            familySetup = false
            sheet = nil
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
                    Text("iPhone → 家庭加密健康库").font(.subheadline)
                }
                .frame(maxWidth: .infinity).padding(28)
                .background(BridgeStyle.surface, in: RoundedRectangle(cornerRadius: 24))
                Label("只读 Apple 健康", systemImage: "heart").font(.headline)
                Label("端到端加密传输", systemImage: "checkmark.shield").font(.headline)
                Label("随时暂停或断开", systemImage: "hand.raised").font(.headline)
                if let message = model.pairingValidationMessage {
                    BridgeError(message: message, identifier: "onboarding-mode-error")
                }
                if model.requiresRemovalRetry, let message = model.removalMessage {
                    BridgeError(message: message, identifier: "onboarding-removal-error")
                }
            }.padding(20)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 4) {
                Button("扫码加入家庭健康仓库", systemImage: "qrcode.viewfinder") {
                    Task {
                        if await model.startRelaySetup(mode: .personal, familyOnboarding: true) {
                            familySetup = true
                            step = .selection
                        }
                    }
                }
                .buttonStyle(BridgeButtonStyle()).disabled(model.isBusy || model.requiresRemovalRetry)
                .accessibilityIdentifier("start-family-relay")
                Button { sheet = .connections(UUID()) } label: {
                    Text("其他连接方式")
                        .font(.subheadline)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(BridgeStyle.secondary)
                .accessibilityIdentifier("other-connection-methods")
            }
            .padding(.horizontal, 20).padding(.top, 12)
            .background(BridgeStyle.background)
        }
    }

    private func connectionOptions(from destination: Sheet) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Button("配置个人密文中转（只读 Apple 健康）") {
                    Task {
                        if await model.startRelaySetup(mode: .personal) {
                            finishConnectionOption(at: .selection, from: destination)
                        }
                    }
                }
                .accessibilityIdentifier("start-personal-relay")
                Button("连接局域网本地服务（直连调试）") {
                    if model.startDirectSetup() { finishConnectionOption(at: .selection, from: destination) }
                }
                .accessibilityIdentifier("start-setup")
                Button("配置密文中转（仅合成数据）") {
                    Task {
                        if await model.startRelaySetup(mode: .synthetic) {
                            finishConnectionOption(at: .pairing, from: destination)
                        }
                    }
                }
                .accessibilityIdentifier("start-synthetic-relay")
                #if DEBUG
                .accessibilityValue(AppModel.rm5BuildObservation ?? "")
                #endif
                if let message = model.pairingValidationMessage {
                    BridgeError(message: message, identifier: "connection-option-error")
                }
            }.padding(20)
            .buttonStyle(BridgeButtonStyle(secondary: true))
            .disabled(model.isBusy || model.requiresRemovalRetry)
        }
    }

    private func finishConnectionOption(at nextStep: Step, from destination: Sheet) {
        guard sheet == destination, step == .welcome else { return }
        familySetup = false
        step = nextStep
        sheet = nil
    }
}

struct HealthSelectionView: View {
    @ObservedObject var model: AppModel
    var onNext: (() -> Void)?
    private let familyOnboarding: Bool
    @State private var groups: Set<HealthDataGroup>
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, familyOnboarding: Bool = false, onNext: (() -> Void)? = nil) {
        self.model = model
        self.onNext = onNext
        self.familyOnboarding = familyOnboarding
        _groups = State(initialValue: model.selectedGroups.intersection(HealthDataGroup.coreGroups))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if familyOnboarding {
                    Text("第 1/3 步 · 选择并授权只读数据")
                        .font(.subheadline.weight(.semibold))
                        .accessibilityIdentifier("family-onboarding-step-1")
                }
                BridgeHeader(title: "选择读取范围", help: BridgeHelp.selection, identifier: "selection-title")
                if familyOnboarding {
                    Text("仅读取所选健康指标，绝不修改或写入系统健康数据。")
                        .font(.subheadline)
                        .foregroundStyle(BridgeStyle.secondary)
                }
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
                else if familyOnboarding { Label("允许读取 Apple 健康", systemImage: "arrow.up.right") }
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
        case .optionalEnhanced: "可选增强指标（P1）"
        }
    }
    var shortName: String {
        switch self {
        case .activity: "活动"
        case .sleep: "睡眠"
        case .heart: "心率"
        case .body: "身体"
        case .optionalEnhanced: "可选增强"
        }
    }
    var systemImage: String {
        switch self {
        case .activity: "figure.walk"
        case .sleep: "moon"
        case .heart: "heart"
        case .body: "scalemass"
        case .optionalEnhanced: "waveform.path"
        }
    }
}
