import SwiftUI

struct PairingView: View {
    @ObservedObject var model: AppModel
    var isOnboarding = false
    private let preferFamily: Bool
    private let initialInvitation: String?
    @State private var serverURL: String
    @State private var deviceID: String
    @State private var secret = ""
    @State private var relayMode: Bool
    @State private var familyMode: Bool
    @State private var offer = ""
    @State private var verified = false
    @State private var fingerprintVerified = false
    @FocusState private var focused: Field?
    @Environment(\.dismiss) private var dismiss
    private enum Field: Hashable { case server, device, secret }

    init(model: AppModel, isOnboarding: Bool = false, forceRelay: Bool = false, preferFamily: Bool = false, initialInvitation: String? = nil) {
        self.model = model
        self.isOnboarding = isOnboarding
        self.preferFamily = preferFamily
        self.initialInvitation = initialInvitation
        _relayMode = State(initialValue: forceRelay || model.isRelayMode)
        _familyMode = State(initialValue: preferFamily || model.isFamilyRelay || model.hasRetainedPersonalOwner)
        _serverURL = State(initialValue: model.pairingConfiguration?.serverURL.absoluteString ?? "")
        _deviceID = State(initialValue: model.pairingConfiguration?.deviceID ?? "")
    }

    private var showsFamily: Bool { relayMode && (familyMode || model.isFamilyRelay) }
    private var guidesFamily: Bool { showsFamily && isOnboarding && preferFamily }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if guidesFamily {
                        Text("第 2/3 步 · 扫描 Mac 邀请码")
                            .font(.subheadline.weight(.semibold))
                            .accessibilityIdentifier("family-onboarding-step-2")
                    }
                    BridgeHeader(title: showsFamily ? "家庭配对" : (relayMode ? "连接密文中转" : "连接本地服务"),
                                 help: showsFamily ? "请与 Mac 机主当面核对家庭配对短码。" : BridgeHelp.pairing,
                                 identifier: "pairing-title")
                    if !guidesFamily {
                        Picker("连接方式", selection: $relayMode) {
                            Text("本地直连").tag(false)
                            Text("密文中转").tag(true)
                        }.pickerStyle(.segmented).disabled(model.isBusy)
                            .accessibilityIdentifier("pairing-connection-type")
                    }
                    if showsFamily {
                        FamilyPairingControls(model: model, finish: dismissAfterPairing, initialInvitation: initialInvitation)
                        if !guidesFamily && !model.isFamilyRelay {
                            Button("使用个人配对文件") { familyMode = false }.disabled(model.isBusy)
                        }
                    } else if relayMode {
                        if model.syncState.relayDataMode == .personal {
                            Button("使用家庭邀请码") {
                                secret = ""; familyMode = true
                                model.previewRelayPairing(offerText: "")
                            }.disabled(model.isBusy)
                        }
                        Text(model.syncState.relayDataMode == .personal
                             ? "个人真实数据模式（只读 Apple 健康，首次同步默认拉取近 14 天）。请从可信本地通道取得个人 Mac 配对文件，并核对指纹。"
                             : "仅用于本轮合成验收。请从可信本地通道取得 Mac 配对文件，并核对指纹。")
                            .font(.subheadline)
                        field("Mac 配对文件") {
                            TextField("粘贴规范 JSON", text: $offer, axis: .vertical)
                                .accessibilityIdentifier("relay-offer")
                        }
                        Button("查看配对指纹") { model.previewRelayPairing(offerText: offer) }
                            .buttonStyle(BridgeButtonStyle()).disabled(offer.isEmpty || model.isBusy)
                        if let fingerprint = model.relayFingerprint {
                            Text("Mac 配对指纹：\(fingerprint)").font(.caption.monospaced()).textSelection(.enabled)
                            Toggle(model.syncState.relayDataMode == .personal
                                   ? "已在 Mac 核对个人仓库指纹（非合成测试仓库）" : "已在 Mac 核对以上指纹", isOn: $fingerprintVerified)
                            Button("准备本机身份") {
                                verified = false
                                Task { await model.prepareRelayPairing(offerText: offer, fingerprintVerified: fingerprintVerified) }
                            }.buttonStyle(BridgeButtonStyle()).disabled(!fingerprintVerified || model.isBusy)
                        }
                        if let enrollment = model.relayEnrollment {
                            Text("将下列公开身份通过可信本地通道登记到 Mac 和中转服务：").font(.subheadline)
                            Text(enrollment).font(.caption.monospaced()).textSelection(.enabled)
                            Button("更新上传凭据登记") {
                                verified = false; secret = ""
                                Task { await model.renewRelayTransportRegistration() }
                            }.disabled(model.isBusy)
                            Text("上传凭据被撤销时，先断开同步，再更新登记；保留原队列和签名身份。")
                                .font(.caption).foregroundStyle(BridgeStyle.secondary)
                            Toggle("已完成 Mac 与中转服务的身份登记", isOn: $verified)
                            #if DEBUG
                            if model.syncState.relayDataMode == .synthetic && model.rm5USBCredential != nil {
                                Button("接收本次合成验收密钥") {
                                    Task {
                                        if await model.importRM5USBCredential(locallyVerified: verified) {
                                            dismissAfterPairing()
                                        }
                                    }
                                }
                                .accessibilityIdentifier("rm5-usb-credential")
                                .accessibilityValue(model.rm5USBRecipient ?? "")
                                .disabled(model.isBusy || !verified || model.rm5USBRecipient == nil)
                                if let status = model.rm5USBStatus {
                                    Text(status).accessibilityIdentifier("rm5-usb-credential-status")
                                }
                            }
                            #endif
                        }
                        field("上传密钥（base64url）") {
                            SecureField("只存入本机钥匙串", text: $secret)
                        }
                    } else {
                    field("服务地址") {
                        TextField("http://Mac.local:8000", text: $serverURL)
                            .keyboardType(.URL).focused($focused, equals: .server)
                            .submitLabel(.next).onSubmit { focused = .device }
                            .accessibilityIdentifier("pairing-server-url")
                    }
                    field("设备标识") {
                        TextField("例如 iphone-main", text: $deviceID)
                            .focused($focused, equals: .device)
                            .submitLabel(.next).onSubmit { focused = .secret }
                            .accessibilityIdentifier("pairing-device-id")
                    }
                    field("配对密钥") {
                        SecureField("输入密钥", text: $secret)
                            .focused($focused, equals: .secret)
                            .submitLabel(.done).onSubmit { focused = nil }
                            .accessibilityIdentifier("pairing-secret")
                    }
                    }
                    if let message = model.pairingValidationMessage {
                        BridgeError(message: message, identifier: "pairing-validation-message")
                    }
                    if model.requiresRemovalRetry {
                        BridgeError(message: "本机清理尚未完成，请从本机数据管理重试。", identifier: "pairing-removal-error")
                    }
                }.padding(20)
            }
            .scrollDismissesKeyboard(.interactively)
            if !showsFamily {
            Button {
                focused = nil
                let submittedSecret = secret
                secret = ""
                Task {
                    if relayMode {
                        await model.activateRelayPairing(uploadKey: submittedSecret, locallyVerified: verified)
                    } else {
                        await model.savePairing(serverURL: serverURL, deviceID: deviceID, secret: submittedSecret)
                    }
                    dismissAfterPairing()
                }
            } label: {
                if model.pairingOperationActive { ProgressView("正在验证连接…").tint(.white) }
                else { Label(relayMode ? "确认登记并保存" : "验证并保存", systemImage: "link") }
            }
            .buttonStyle(BridgeButtonStyle())
            .disabled(model.isBusy || model.requiresRemovalRetry || secret.isEmpty || (relayMode ? (!verified || model.relayEnrollment == nil) : (serverURL.isEmpty || deviceID.isEmpty)))
            .accessibilityIdentifier("save-pairing-button")
            .padding(20).background(BridgeStyle.background)
            }
        }
        .onChange(of: offer) { _, _ in verified = false; fingerprintVerified = false; model.previewRelayPairing(offerText: offer) }
        .onChange(of: relayMode) { _, relay in
            secret = ""; verified = false
            guard !model.removalActive else { return }
            if !relay && !model.startDirectSetup() { relayMode = true }
            if relay && !model.isRelayMode {
                Task { if !(await model.startRelaySetup(mode: model.syncState.relayDataMode)) { relayMode = false } }
            }
        }
        .onChange(of: model.localDataResetVersion) { _, _ in
            serverURL = ""; deviceID = ""; secret = ""; offer = ""
            verified = false; fingerprintVerified = false; focused = nil
            relayMode = model.isRelayMode
            familyMode = false
            if !isOnboarding { dismiss() }
        }
        #if DEBUG
        .onChange(of: verified) { _, confirmed in
            if confirmed { model.prepareRM5USBCredential() }
            else { model.invalidateRM5USBCredential() }
        }
        .onDisappear { model.invalidateRM5USBCredential() }
        #endif
        .toolbar {
            if !isOnboarding {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(model.isBusy) }
            }
        }
        .interactiveDismissDisabled(model.isBusy)
    }

    private func dismissAfterPairing() {
        if model.syncState.isPaired && model.pairingValidationMessage == nil && !isOnboarding { dismiss() }
    }

    private func field<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label).font(.subheadline.weight(.semibold))
            content()
                .font(.body)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .padding(16).frame(minHeight: 54)
                .overlay(RoundedRectangle(cornerRadius: 15).stroke(BridgeStyle.controlBorder, lineWidth: 1))
                .disabled(model.isBusy || model.requiresRemovalRetry)
                .accessibilityLabel(label)
        }
    }
}
