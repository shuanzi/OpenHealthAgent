import AppKit
@preconcurrency import AVFoundation
import SwiftUI
import Vision

@MainActor struct MacQRScannerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var authorized = false
    @State private var error: MacQRScannerError?
    @State private var isActive = false
    let onScan: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("扫描手机配对回码").font(.title2.weight(.semibold))
                Spacer()
                Button("关闭", action: close).keyboardShortcut(.cancelAction)
            }
            if let error {
                Label(error.localizedDescription, systemImage: "video.slash")
                    .fixedSize(horizontal: false, vertical: true)
                Button("返回并粘贴回码", action: close).buttonStyle(.borderedProminent)
            } else if authorized {
                Text("将手机上的回码二维码对准摄像头。").font(.callout).foregroundStyle(.secondary)
                CameraPreview { result in
                    guard isActive else { return }
                    switch result {
                    case .success(let payload):
                        isActive = false
                        onScan(payload)
                        dismiss()
                    case .failure(let failure):
                        error = failure
                    }
                }
                .frame(height: 300)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .accessibilityLabel("摄像头预览")
            } else {
                ProgressView("正在检查摄像头权限…").controlSize(.small)
            }
        }
        .padding(24).frame(width: 480)
        .onAppear { isActive = true }
        .onDisappear { isActive = false }
        .task {
            guard !Task.isCancelled, isActive else { return }
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized: authorized = true
            case .notDetermined:
                guard AVCaptureDevice.default(for: .video) != nil else { error = .noCamera; return }
                let granted = await AVCaptureDevice.requestAccess(for: .video)
                guard !Task.isCancelled, isActive else { return }
                if granted { authorized = true }
                else { error = .accessDenied }
            default: error = .accessDenied
            }
        }
    }

    private func close() {
        isActive = false
        dismiss()
    }
}

private enum MacQRScannerError: LocalizedError, Sendable {
    case noCamera, accessDenied, unavailable

    var errorDescription: String? {
        switch self {
        case .noCamera: "这台 Mac 当前没有可用摄像头。请将手机回码发送到 Mac 后粘贴。"
        case .accessDenied: "请在「系统设置 → 隐私与安全性 → 摄像头」允许 OpenHealth Mac，或返回粘贴手机回码。"
        case .unavailable: "摄像头暂时无法启动。请检查摄像头是否被占用，或返回粘贴手机回码。"
        }
    }
}

private struct CameraPreview: NSViewRepresentable {
    let handle: @MainActor @Sendable (Result<String, MacQRScannerError>) -> Void

    func makeCoordinator() -> QRVideoCapture { QRVideoCapture(handle: handle) }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = AVCaptureVideoPreviewLayer(session: context.coordinator.session)
        layer.videoGravity = .resizeAspectFill
        layer.backgroundColor = NSColor.black.cgColor
        view.wantsLayer = true
        view.layer = layer
        context.coordinator.start()
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}

    static func dismantleNSView(_ view: NSView, coordinator: QRVideoCapture) {
        coordinator.stop()
    }
}

// All capture mutations and frame callbacks run on the same serial queue.
private final class QRVideoCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "local.openhealth.mac.qr")
    private let handle: @MainActor @Sendable (Result<String, MacQRScannerError>) -> Void
    private var finished = false

    init(handle: @escaping @MainActor @Sendable (Result<String, MacQRScannerError>) -> Void) {
        self.handle = handle
    }

    func start() {
        queue.async { [self] in
            guard let camera = AVCaptureDevice.default(for: .video) else { finish(.failure(.noCamera)); return }
            guard let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) else {
                finish(.failure(.unavailable))
                return
            }
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: queue)
            guard session.canAddOutput(output) else { finish(.failure(.unavailable)); return }
            session.beginConfiguration()
            session.addInput(input)
            session.addOutput(output)
            session.commitConfiguration()
            session.startRunning()
            if !session.isRunning { finish(.failure(.unavailable)) }
        }
    }

    func stop() {
        queue.async { [self] in
            finished = true
            if session.isRunning { session.stopRunning() }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard !finished, let image = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        let detector = VNImageRequestHandler(cvPixelBuffer: image)
        guard (try? detector.perform([request])) != nil,
              let text = request.results?.first?.payloadStringValue else { return }
        finish(.success(text))
    }

    private func finish(_ result: Result<String, MacQRScannerError>) {
        guard !finished else { return }
        finished = true
        Task { @MainActor [handle] in handle(result) }
    }
}
