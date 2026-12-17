import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import RelayPhone
import SwiftUI
import UIKit

struct FamilyPairingControls: View {
    @ObservedObject var model: AppModel
    let finish: () -> Void
    var initialInvitation: String? = nil
    @AppStorage("daily.hide-scores") private var locallyHideScores = false
    @State private var reviewedText: String?
    @State private var dailyOffer: DailyScope?
    @State private var receiveAnalysis = true
    @State private var analysisGroups: Set<String> = []
    @State private var analysisDays = 60
    @State private var receiveBriefs = false
    @State private var dailyInvitation: String?
    @State private var showDaily = false
    @State private var manageConnection = false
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
            Text("本机已连接。若只需接收分析，请使用这部设备的分析授权码；家庭重配需先由机主撤销旧配对。")
                .font(.subheadline)
            Button("管理当前连接") { manageConnection = true }
                .accessibilityIdentifier("manage-existing-family-connection")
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
        } else if reviewedText != nil {
            connectionReview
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
            .onAppear {
                if let initialInvitation { prepare(initialInvitation) }
                #if DEBUG
                if initialInvitation == nil, ProcessInfo.processInfo.arguments.contains("family-one-scan"),
                        let text = ProcessInfo.processInfo.environment["HEALTHBRIDGE_UI_TEST_FAMILY_INVITE"] { prepare(text) }
                #endif
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { reviewedText = nil; dailyOffer = nil; scannerPresented = false }
            }
            .sheet(isPresented: $showDaily) { DailyAccessView(model: model, initialInvitation: dailyInvitation) }
            .sheet(isPresented: $manageConnection) {
                NavigationStack {
                    ScrollView { BridgePrivacyControls(model: model).padding(20) }
                        .navigationTitle("管理当前连接")
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { manageConnection = false } } }
                }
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

    private var canReceiveBriefs: Bool {
        dailyOffer?.briefs == true && dailyOffer?.hideScores == false && !locallyHideScores &&
        Set(HealthDataGroup.allCases.map(\.rawValue)).isSubset(of: analysisGroups) &&
        Set(HealthDataGroup.allCases).isSubset(of: model.selectedGroups)
    }

    @ViewBuilder private var connectionReview: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("确认连接这台 Mac").font(.title3.bold())
                .accessibilityIdentifier("family-connection-review")
            Text("健康数据将按本机读取范围加密同步到这台 Mac。请当面核对随后出现的六位短码。")
            if let dailyOffer {
                Toggle("同时接收本人分析", isOn: $receiveAnalysis)
                    .accessibilityIdentifier("family-receive-analysis")
                if receiveAnalysis {
                    ForEach(HealthDataGroup.displayOrder.filter { dailyOffer.groups.contains($0.rawValue) }, id: \.self) { group in
                        Toggle(group.displayName, isOn: Binding(get: { analysisGroups.contains(group.rawValue) }, set: { enabled in
                            if enabled { analysisGroups.insert(group.rawValue) } else { analysisGroups.remove(group.rawValue) }
                            if !canReceiveBriefs { receiveBriefs = false }
                        }))
                    }
                    Stepper("可回看 \(analysisDays) 天", value: $analysisDays, in: 1...dailyOffer.days)
                    Toggle("接收晨晚简报", isOn: $receiveBriefs).disabled(!canReceiveBriefs)
                        .accessibilityIdentifier("family-receive-briefs")
                    Text("简报默认关闭。仅在 Mac 和本机均允许、全部五组可见且未隐藏评分时接收。可缩小分析范围，或关闭本人分析以仅同步。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } else { Text("这份邀请仅开通健康数据同步。本人分析可在连接后单独开通。") }
            Button("确认连接并发送回码") {
                guard let text = reviewedText else { return }
                let scope = receiveAnalysis && dailyOffer != nil
                    ? DailyScope(groups: analysisGroups.sorted(), days: analysisDays, briefs: receiveBriefs && canReceiveBriefs,
                                 hideScores: locallyHideScores || dailyOffer?.hideScores == true) : nil
                Task {
                    await model.prepareFamilyPairing(invitation: text, dailyScope: scope)
                    if model.familyResponse != nil { reviewedText = nil; dailyOffer = nil }
                }
            }
            .buttonStyle(BridgeButtonStyle())
            .disabled(model.isBusy || (receiveAnalysis && dailyOffer != nil && analysisGroups.isEmpty))
            .accessibilityIdentifier("confirm-family-connection")
            Button("取消本次邀请") { reviewedText = nil; dailyOffer = nil }
                .accessibilityIdentifier("cancel-family-review")
        }.privacySensitive()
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
        do {
            switch try PhoneMacInvitationKind.identify(invite) {
            case .daily:
                dailyInvitation = invite
                showDaily = true
            case .family:
                let inspected = try PhoneFamilyInvite(text: invite)
                dailyOffer = inspected.dailyScope
                reviewedText = invite
                receiveAnalysis = inspected.dailyScope != nil
                analysisGroups = Set(inspected.dailyScope?.groups ?? []).intersection(Set(model.selectedGroups.map(\.rawValue)))
                analysisDays = inspected.dailyScope?.days ?? 60
                receiveBriefs = false
            }
        } catch { cameraMessage = "无法读取邀请，请在 Mac 生成新码后重试。" }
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

struct DailyAccessView: View {
    @ObservedObject var model: AppModel
    var initialInvitation: String? = nil
    @State private var familyInvitation: String?
    @State private var familyPresented = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("daily.hide-scores") private var locallyHideScores = false
    @State private var reviewed: (invitation: String, scope: DailyScope)?
    private var offer: DailyScope? { reviewed?.scope }
    @State private var selectedGroups: Set<String> = []
    @State private var days = 60
    @State private var briefs = false
    @State private var enrollment: DailyEnrollment?
    @State private var accessMessage: String?
    @State private var busy = false
    @State private var scanner = false
    @State private var removeConfirmation = false

    var body: some View {
        NavigationStack {
            Form {
                if case .received(let scope) = enrollment {
                    Section {
                        LabeledContent("回看范围", value: "最近 \(scope.days) 天")
                        LabeledContent("晨晚简报", value: scope.briefs ? "允许接收" : "关闭")
                        if scope.hideScores { Text("Mac 已要求隐藏评分") }
                        Text(HealthDataGroup.displayOrder.filter { scope.groups.contains($0.rawValue) }
                            .map(\.displayName).joined(separator: "、"))
                    } header: {
                        Text("本机已接收 Mac 分析")
                    } footer: {
                        Text("这里显示上次收到的授权范围。实际可见内容还取决于本机读取范围和隐藏评分设置。")
                    }
                } else if case .denied = enrollment {
                    Section("分析授权不可用") {
                        Text("请在 Mac 上核对授权状态。如需换用新授权码，请先关闭本机分析接收。")
                    }
                } else if case .pendingFamily(let scope) = enrollment {
                    Section("连接时已确认本人分析") {
                        Text("最近 \(scope.days) 天，等待 Mac 开通或发送分析。健康同步可继续。")
                        Text("若 Mac 暂时不可用，恢复后会自动重试，无需再次扫码。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } else if case .pending(let confirmation) = enrollment {
                    Section("请与 Mac 核对") {
                        Text(confirmation.code).font(.system(size: 40, weight: .semibold, design: .monospaced)).frame(maxWidth: .infinity)
                            .accessibilityIdentifier("daily-confirmation-code")
                        if let image = qr(confirmation.json) { Image(uiImage: image).interpolation(.none).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 250).accessibilityLabel("分析授权设备回码") }
                        ShareLink("分享设备回码给 Mac", item: confirmation.json)
                        Text("Mac 导入回码并核对短码后开通。收到首份有效摘要前会显示等待更新。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } else if let offer {
                    Section("接收范围") {
                        ForEach(HealthDataGroup.displayOrder.filter { offer.groups.contains($0.rawValue) }, id: \.self) { group in
                            Toggle(group.displayName, isOn: Binding(get: { selectedGroups.contains(group.rawValue) }, set: { enabled in
                                if enabled { selectedGroups.insert(group.rawValue) } else { selectedGroups.remove(group.rawValue) }
                                if !canReceiveBriefs { briefs = false }
                            }))
                        }
                        Stepper("可回看 \(days) 天", value: $days, in: 1...offer.days)
                        Toggle("接收晨晚简报", isOn: $briefs).disabled(!offer.briefs || !canReceiveBriefs)
                        Text("简报默认关闭。需选择全部读取组并关闭隐藏评分，才可接收简报。你可缩小 Mac 提供的范围。").font(.footnote).foregroundStyle(.secondary)
                        Button("确认并生成设备回码") { accept() }.disabled(selectedGroups.isEmpty || busy)
                    }
                } else {
                    Section("导入每日健康授权码") {
                        Text("在 Mac「家庭与管控」中找到已配对的这部 iPhone，点「每日健康」→「生成本人设备授权码」。已有配对请保留。")
                            .font(.subheadline)
                        Button("扫描 Mac 连接或授权码", systemImage: "qrcode.viewfinder") { openScanner() }
                            .accessibilityIdentifier("scan-mac-code")
                        PasteButton(payloadType: String.self) { values in if let value = values.first { inspect(value) } }
                            .accessibilityLabel("粘贴每日健康授权码")
                    }
                    .disabled(busy)
                }
                if enrollment != nil {
                    Section("导入 Mac 码") {
                        Button("扫描 Mac 连接或授权码", systemImage: "qrcode.viewfinder") { openScanner() }
                            .accessibilityIdentifier("scan-mac-code")
                        PasteButton(payloadType: String.self) { values in if let value = values.first { inspect(value) } }
                            .accessibilityLabel("粘贴每日健康授权码")
                    }.disabled(busy)
                }
                if familyInvitation != nil {
                    Section("家庭连接码") {
                        Text(model.syncState.isPaired
                             ? "本机已有连接。此次扫码保留原配对。如需重配，请先让机主撤销旧配对，再由你明确断开。"
                             : "这份码可同时完成家庭连接与本人分析选择。")
                        Button(model.syncState.isPaired ? "查看家庭连接" : "继续家庭连接") { familyPresented = true }
                            .accessibilityIdentifier("route-family-code")
                    }
                }
                if busy { ProgressView() }
                if let accessMessage { Section { Text(accessMessage).foregroundStyle(.red).font(.footnote) } }
                if enrollment != nil {
                    Section {
                        Button("关闭本机分析接收", role: .destructive) { removeConfirmation = true }
                            .disabled(busy)
                    } footer: { Text("关闭后会清除本机分析缓存与接收密钥。健康数据上传继续使用现有同步设置。") }
                }
            }.navigationTitle("Mac 分析授权").navigationBarTitleDisplayMode(.inline)
                .privacySensitive()
                .onChange(of: scenePhase) { _, phase in
                    if phase != .active { reviewed = nil; enrollment = nil; familyInvitation = nil; scanner = false }
                }
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
                .sheet(isPresented: $familyPresented) {
                    NavigationStack {
                        PairingView(model: model, forceRelay: true, preferFamily: true,
                                    initialInvitation: model.syncState.isPaired ? nil : familyInvitation)
                    }
                }
                .task(id: scenePhase) {
                    guard scenePhase == .active else { return }
                    if let initialInvitation { inspect(initialInvitation) }
                    #if DEBUG
                    if initialInvitation == nil, ProcessInfo.processInfo.arguments.contains("daily-family-route"),
                            let text = ProcessInfo.processInfo.environment["HEALTHBRIDGE_UI_TEST_FAMILY_INVITE"] { inspect(text) }
                    #endif
                    do {
                        let current = try await model.dailyEnrollment()
                        guard !Task.isCancelled else { return }
                        enrollment = current
                    } catch { self.accessMessage = model.dailyAccessSetupIssue ?? "暂时无法读取授权状态，请解锁后重试。" }
                }
                .confirmationDialog("关闭本机分析接收？", isPresented: $removeConfirmation, titleVisibility: .visible) {
                    Button("关闭并清除分析缓存", role: .destructive) {
                        Task {
                            do { try await model.removeDailyAccess(); dismiss() }
                            catch { self.accessMessage = "关闭未完成，请重试。" }
                        }
                    }
                }
                .sheet(isPresented: $scanner) {
                    NavigationStack {
                        FamilyQRScanner(onCode: { text in scanner = false; inspect(text) }, onUnavailable: { scanner = false; accessMessage = "相机暂不可用，可粘贴邀请。" })
                            .navigationTitle("扫描 Mac 连接或授权码")
                            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { scanner = false } } }
                    }
                }
        }
    }
    private var canReceiveBriefs: Bool {
        Set(HealthDataGroup.allCases.map(\.rawValue)).isSubset(of: selectedGroups) &&
        Set(HealthDataGroup.allCases).isSubset(of: model.selectedGroups) && !locallyHideScores && offer?.hideScores != true
    }

    // Only choose recovery instructions after normal verification has failed.
    // Never put a rejected code (which can contain upload credentials) in view state.
    static func rejectionMessage(for text: String) -> String {
        if text.utf8.count <= 8192,
           let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
           let name = json["protocol"] as? String,
           name == "oha-family-pair-mailbox-v1" || (["oha-family-pair-v1", "oha-family-pair-v2"].contains(name) && json["kind"] as? String == "invite") {
            return "这是家庭连接码，可能已过期或不完整。请让机主在 Mac 为原设备点「生成连接二维码」，并在 10 分钟内通过「设置 → 扫描 Mac 连接或授权码」扫码。已配对手机保留原连接；若旧配对已撤销，请先从「设置 → 更新连接信息」按原设备恢复家庭配对。"
        }
        return "无法读取授权码。请确认来自已配对的 Mac，并在生成后 10 分钟内扫码。"
    }
    private func inspect(_ text: String) {
        guard !busy else { return }
        busy = true
        accessMessage = nil
        Task {
            defer { busy = false }
            do {
                if try PhoneMacInvitationKind.identify(text) == .family {
                    _ = try PhoneFamilyInvite(text: text)
                    guard scenePhase == .active else { return }
                    familyInvitation = text
                    return
                }
                let value = try await model.inspectDailyOffer(text)
                guard scenePhase == .active else { return }
                reviewed = (text, value)
                selectedGroups = Set(value.groups).intersection(Set(model.selectedGroups.map(\.rawValue)))
                days = value.days
                briefs = false
            } catch { accessMessage = Self.rejectionMessage(for: text) }
        }
    }
    private func accept() {
        guard let (invitation, offer) = reviewed else { return }
        busy = true
        accessMessage = nil
        Task {
            defer { busy = false }
            do {
                let scope = DailyScope(groups: selectedGroups.sorted(), days: days, briefs: briefs && canReceiveBriefs, hideScores: offer.hideScores)
                let reply = try await model.acceptDailyOffer(invitation, scope: scope)
                guard scenePhase == .active else { return }
                enrollment = .pending(reply)
                reviewed = nil
            } catch { self.accessMessage = "尚未生成回码，请确认 App 位于前台且设备已解锁。" }
        }
    }
    private func openScanner() {
        Task {
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            let allowed: Bool
            if status == .notDetermined { allowed = await AVCaptureDevice.requestAccess(for: .video) }
            else { allowed = status == .authorized }
            if allowed { scanner = true }
            else { accessMessage = "请允许相机使用，或粘贴 Mac 邀请。" }
        }
    }
    private func qr(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        guard let output = filter.outputImage,
              let image = CIContext().createCGImage(output.transformed(by: .init(scaleX: 5, y: 5)), from: output.extent.applying(.init(scaleX: 5, y: 5))) else { return nil }
        return UIImage(cgImage: image)
    }
}
