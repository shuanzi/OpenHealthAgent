import SwiftUI

struct PairingView: View {
    @ObservedObject var model: AppModel
    @State private var serverURL = ""
    @State private var deviceID = ""
    @State private var secret = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("http://Mac.local:8000", text: $serverURL)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                .accessibilityIdentifier("pairing-server-url")
            TextField("device ID", text: $deviceID)
                .textInputAutocapitalization(.never)
                .accessibilityIdentifier("pairing-device-id")
            SecureField("secret", text: $secret)
                .textInputAutocapitalization(.never)
                .accessibilityIdentifier("pairing-secret")
            Text("Secret 仅存入本机 Keychain，保存后不会回显。")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let message = model.pairingValidationMessage {
                Text(message)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("pairing-validation-message")
            }
            Button("保存配对") {
                let submittedSecret = secret
                secret = ""
                Task {
                    await model.savePairing(
                        serverURL: serverURL,
                        deviceID: deviceID,
                        secret: submittedSecret
                    )
                }
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("save-pairing-button")
        }
        .textFieldStyle(.roundedBorder)
    }
}
