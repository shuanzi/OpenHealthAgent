import SwiftUI

struct PairingView: View {
    @ObservedObject var model: AppModel
    var isOnboarding = false
    @State private var serverURL: String
    @State private var deviceID: String
    @State private var secret = ""
    @FocusState private var focused: Field?
    @Environment(\.dismiss) private var dismiss
    private enum Field: Hashable { case server, device, secret }

    init(model: AppModel, isOnboarding: Bool = false) {
        self.model = model
        self.isOnboarding = isOnboarding
        _serverURL = State(initialValue: model.pairingConfiguration?.serverURL.absoluteString ?? "")
        _deviceID = State(initialValue: model.pairingConfiguration?.deviceID ?? "")
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    BridgeHeader(title: "连接本地服务", help: BridgeHelp.pairing, identifier: "pairing-title")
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
                    if let message = model.pairingValidationMessage {
                        BridgeError(message: message, identifier: "pairing-validation-message")
                    }
                    if model.requiresRemovalRetry {
                        BridgeError(message: "本机清理尚未完成，请从本机数据管理重试。", identifier: "pairing-removal-error")
                    }
                }.padding(20)
            }
            .scrollDismissesKeyboard(.interactively)
            Button {
                focused = nil
                let submittedSecret = secret
                secret = ""
                Task {
                    await model.savePairing(serverURL: serverURL, deviceID: deviceID, secret: submittedSecret)
                    if model.syncState.isPaired && model.pairingValidationMessage == nil && !isOnboarding { dismiss() }
                }
            } label: {
                if model.pairingOperationActive { ProgressView("正在验证连接…").tint(.white) }
                else { Label("验证并保存", systemImage: "link") }
            }
            .buttonStyle(BridgeButtonStyle())
            .disabled(model.isBusy || model.requiresRemovalRetry || serverURL.isEmpty || deviceID.isEmpty || secret.isEmpty)
            .accessibilityIdentifier("save-pairing-button")
            .padding(20).background(BridgeStyle.background)
        }
        .toolbar {
            if !isOnboarding {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(model.isBusy) }
            }
        }
        .interactiveDismissDisabled(model.isBusy)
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
