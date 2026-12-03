import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import RelayPhone
import SwiftUI
import UIKit

struct FamilyPairingControls: View {
    @ObservedObject var model: AppModel
    let finish: () -> Void
    @State private var scannerPresented = false
    @State private var cameraMessage: String?
    @State private var copied = false
    @State private var showOffline = false
    @State private var retry = 0
    @ScaledMetric(relativeTo: .largeTitle) private var codeSize = 54.0
    @Environment(\.scenePhase) private var scenePhase

    private struct MailboxTaskID: Equatable {
        let mailboxID: String
        let retry: Int
    }

    private var mailboxTaskID: MailboxTaskID? {
        guard scenePhase == .active, let id = model.familyMailboxID else { return nil }
        return MailboxTaskID(mailboxID: id, retry: retry)
    }

    var body: some View {
        if model.syncState.isPaired {
            Text("请先在设置中点「断开同步」，再扫描或粘贴新邀请。读取位置会保留。")
                .font(.subheadline)
        } else if let response = model.familyResponse {
            confirmationCode(response)
            if model.familyMailboxID != nil {
                onlineStatus
                DisclosureGroup("Mac 未自动弹出短码？使用离线回码或隔空投送", isExpanded: $showOffline) {
                    offlineControls(response, shareTitle: "隔空投送 / 分享回码给机主")
                        .padding(.top, 16)
                }
            } else {
                offlineControls(response, shareTitle: "隔空投送 / 分享设备回码")
            }
        } else {
            Text(model.hasRetainedPersonalOwner
                 ? "请让机主在 Mac 撤销旧配对并为原设备选择「重新配对」，再扫描或粘贴新邀请。"
                 : "在 Mac 为家庭成员生成邀请码，再在这部 iPhone 扫码或粘贴。")
                .font(.subheadline)
            Button("扫描 Mac 邀请码", systemImage: "qrcode.viewfinder") {
                Task { await openScanner() }
            }
            .buttonStyle(BridgeButtonStyle())
            .disabled(model.isBusy || model.requiresRemovalRetry)
            .accessibilityIdentifier("scan-family-invite")
            PasteButton(payloadType: String.self) { items in
                if let invite = items.first { prepare(invite) }
            }
            .labelStyle(.titleAndIcon)
            .disabled(model.isBusy || model.requiresRemovalRetry)
            .accessibilityLabel("粘贴 Mac 邀请码")
            .accessibilityIdentifier("paste-family-invite")
            if let cameraMessage {
                Text(cameraMessage).font(.subheadline).foregroundStyle(BridgeStyle.secondary)
            }
        }
        if model.hasPendingFamilyDraft {
            Button("放弃当前邀请并重新扫码") {
                Task {
                    if await model.discardFamilyDraft() {
                        copied = false
                        await openScanner()
                    }
                }
            }
            .disabled(model.isBusy || model.requiresRemovalRetry)
            .accessibilityIdentifier("discard-family-invite")
        }
        Color.clear.frame(height: 0)
            .accessibilityHidden(true)
            .task(id: mailboxTaskID) {
                guard let id = mailboxTaskID else { return }
                if await model.monitorFamilyMailbox(id: id.mailboxID) { finish() }
            }
            .onChange(of: model.familyMailboxState, initial: true) { _, state in
                if state == .unavailable || state == .expired { showOffline = true }
            }
            .sheet(isPresented: $scannerPresented) {
                NavigationStack {
                    FamilyQRScanner(onCode: { invite in
                        scannerPresented = false
                        prepare(invite)
                    }, onUnavailable: {
                        scannerPresented = false
                        cameraMessage = "相机暂不可用，请粘贴 Mac 邀请码。"
                    })
                    .navigationTitle("扫描 Mac 邀请码")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { scannerPresented = false } } }
                }
            }
    }

    private func confirmationCode(_ response: PhoneFamilyResponse) -> some View {
        VStack(spacing: 8) {
            Text("配对短码").font(.subheadline)
            let code = response.confirmationCode
            Text("\(code.prefix(3)) \(code.suffix(3))")
                .font(.system(size: codeSize, weight: .semibold, design: .monospaced))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .accessibilityLabel(code.map(String.init).joined(separator: " "))
                .accessibilityIdentifier("family-confirmation-code")
            Text("请让机主在 Mac 上核对这 6 位数字并点击确认")
                .font(.subheadline)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(16)
        .background(BridgeStyle.surface, in: RoundedRectangle(cornerRadius: 20))
    }

    @ViewBuilder private var onlineStatus: some View {
        switch model.familyMailboxState {
        case nil, .sending:
            ProgressView("正在向中转加密发送回码…")
                .accessibilityIdentifier("family-mailbox-sending")
        case .waiting:
            Label("已送达，正在等待 Mac 确认…", systemImage: "checkmark.circle")
                .accessibilityIdentifier("family-mailbox-waiting")
        case .unavailable:
            Text("暂时无法通过网络确认回码。可以重试，或把离线回码给机主。")
                .font(.subheadline)
                .accessibilityIdentifier("family-mailbox-unavailable")
            Button("重试在线发送") { retry += 1 }
                .frame(minHeight: 44)
                .accessibilityIdentifier("retry-family-mailbox")
        case .expired:
            Text("这个邀请码已过期。若机主尚未确认，请在 Mac 生成新邀请码。")
                .font(.subheadline)
                .accessibilityIdentifier("family-mailbox-expired")
        }
    }

    private func offlineControls(_ response: PhoneFamilyResponse, shareTitle: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("请机主扫描或接收设备回码，在 Mac 上核对短码后确认。").font(.subheadline)
            if let image = qrImage(response.json) {
                Image(image, scale: 1, label: Text("设备回码二维码"))
                    .interpolation(.none).resizable().scaledToFit()
                    .padding(16).frame(maxWidth: 320)
                    .background(.white)
                    .accessibilityIdentifier("family-response-qr")
            }
            ShareLink(item: response.json) {
                Label(shareTitle, systemImage: "square.and.arrow.up").frame(minHeight: 44)
            }
            .accessibilityIdentifier("share-family-response")
            Button {
                UIPasteboard.general.setItems(
                    [["public.utf8-plain-text": response.json]],
                    options: [.expirationDate: Date().addingTimeInterval(600)]
                )
                copied = true
            } label: {
                Text(copied ? "已复制设备回码" : "复制设备回码").frame(minHeight: 44)
            }
            Button {
                Task { if await model.activateFamilyPairing() { finish() } }
            } label: {
                if model.pairingOperationActive { ProgressView("正在准备同步…").tint(.white) }
                else { Text("Mac 已确认，开始同步") }
            }
            .buttonStyle(BridgeButtonStyle())
            .disabled(model.isBusy || model.requiresRemovalRetry || !model.hasRequestedAllSelectedGroups)
            .accessibilityIdentifier("confirm-family-pairing")
        }
    }

    private func prepare(_ invite: String) {
        cameraMessage = nil
        copied = false
        showOffline = false
        Task { await model.prepareFamilyPairing(invitation: invite) }
    }

    private func openScanner() async {
        guard AVCaptureDevice.default(for: .video) != nil else {
            cameraMessage = "这部设备没有可用相机，请粘贴 Mac 邀请码。"
            return
        }
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            cameraMessage = "相机权限未开启，请粘贴 Mac 邀请码。"
            return
        }
        scannerPresented = true
    }

    private func qrImage(_ json: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(json.utf8)
        filter.correctionLevel = "M"
        guard let image = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        return CIContext().createCGImage(image, from: image.extent)
    }
}

private struct FamilyQRScanner: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    let onUnavailable: () -> Void

    func makeCoordinator() -> Capture { Capture(onCode: onCode, onUnavailable: onUnavailable) }

    func makeUIViewController(context: Context) -> ScannerViewController {
        let controller = ScannerViewController()
        controller.preview.session = context.coordinator.session
        context.coordinator.start()
        return controller
    }

    func updateUIViewController(_ controller: ScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ controller: ScannerViewController, coordinator: Capture) {
        coordinator.stop()
    }

    final class ScannerViewController: UIViewController {
        let preview = AVCaptureVideoPreviewLayer()

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            preview.videoGravity = .resizeAspectFill
            view.layer.addSublayer(preview)
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            preview.frame = view.bounds
        }
    }

    final class Capture: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        let session = AVCaptureSession()
        private let queue = DispatchQueue(label: "HealthBridge.familyQR")
        private let onCode: (String) -> Void
        private let onUnavailable: () -> Void
        // Read and written on the main queue, including the metadata delegate.
        private var finished = false

        init(onCode: @escaping (String) -> Void, onUnavailable: @escaping () -> Void) {
            self.onCode = onCode
            self.onUnavailable = onUnavailable
        }

        func start() {
            queue.async { [self] in
                if configure() {
                    session.startRunning()
                } else {
                    DispatchQueue.main.async { [self] in
                        if !finished { finished = true; onUnavailable() }
                    }
                }
            }
        }

        private func configure() -> Bool {
            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device) else { return false }
            let output = AVCaptureMetadataOutput()
            session.beginConfiguration()
            defer { session.commitConfiguration() }
            guard session.canAddInput(input) else { return false }
            session.addInput(input)
            guard session.canAddOutput(output) else { return false }
            session.addOutput(output)
            guard output.availableMetadataObjectTypes.contains(.qr) else { return false }
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            return true
        }

        func stop() {
            finished = true
            queue.async { [session] in
                if session.isRunning { session.stopRunning() }
            }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                            from connection: AVCaptureConnection) {
            guard !finished,
                  let code = objects.compactMap({ ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }).first else { return }
            stop()
            onCode(code)
        }
    }
}
