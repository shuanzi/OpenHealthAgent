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
    @State private var confirmReset = false

    var body: some View {
        if let response = model.familyResponse {
            Text("在 Mac 扫描设备回码，核对两台设备显示的六位短码后确认配对。")
                .font(.subheadline)
            if let image = qrImage(response.json) {
                Image(decorative: image, scale: 1)
                    .interpolation(.none).resizable().scaledToFit()
                    .padding(16).frame(maxWidth: 320)
                    .background(.white)
                    .accessibilityLabel("设备回码二维码")
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("配对短码").font(.subheadline)
                Text(response.confirmationCode)
                    .font(.system(.largeTitle, design: .monospaced).weight(.semibold))
                    .accessibilityIdentifier("family-confirmation-code")
            }
            Button(copied ? "已复制设备回码" : "复制设备回码") {
                UIPasteboard.general.setItems(
                    [["public.utf8-plain-text": response.json]],
                    options: [.expirationDate: Date().addingTimeInterval(600)]
                )
                copied = true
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
        } else {
            Text(model.hasRetainedFamilyOwner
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
        if let count = model.familyReplacementCount {
            if count > 0 {
                Text("旧配对仍有 \(count) 批未获 Mac 入库确认。")
                    .font(.subheadline).foregroundStyle(BridgeStyle.secondary)
            }
            Button("清除旧配对…", role: .destructive) { confirmReset = true }
                .disabled(model.isBusy || model.requiresRemovalRetry)
        }
        Color.clear.frame(height: 0)
            .accessibilityHidden(true)
            .alert("清除旧配对？", isPresented: $confirmReset) {
                Button("取消", role: .cancel) {}
                Button("清除旧配对", role: .destructive) {
                    Task { await model.removeLocalData(.deleteLocal) }
                }
            } message: {
                Text("将删除旧配对凭据、本机读取位置和所有未确认批次。Apple 健康、云端和 Mac 仓库中的数据仍保留。")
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

    private func prepare(_ invite: String) {
        cameraMessage = nil
        copied = false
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

