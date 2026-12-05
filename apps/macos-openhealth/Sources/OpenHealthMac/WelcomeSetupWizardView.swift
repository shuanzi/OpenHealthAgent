import AppKit
import SwiftUI
import UniformTypeIdentifiers
import OpenHealthMacCore

struct WelcomeSetupWizardView: View {
    let model: WorkspaceModel
    let bootstrap: LocalBootstrapController
    @Binding var progress: WelcomeSetupProgress
    @State private var mode: SetupWizardMode
    @State private var setupDirectory: URL
    @State private var ownerName = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "机主" : NSFullUserName()
    @State private var relayOrigin = ""
    @State private var sourceConfig: URL?
    @State private var sourceRelay: URL?
    @State private var overrides = BootstrapPathOverrides()
    @State private var fileKeys = false
    @State private var servicePort: Int
    @State private var advanced = false
    @State private var copyStatus: String?

    init(model: WorkspaceModel, bootstrap: LocalBootstrapController, progress: Binding<WelcomeSetupProgress>) {
        self.model = model
        self.bootstrap = bootstrap
        _progress = progress
        _mode = State(initialValue: model.wizardInitialMode)
        let upgrade = bootstrap.upgradeResume
        _setupDirectory = State(initialValue: upgrade?.targetSetupDirectory ?? bootstrap.setupDirectory)
        _sourceConfig = State(initialValue: upgrade.map { URL(fileURLWithPath: $0.sourceConfig) } ?? bootstrap.ownerConfig)
        _sourceRelay = State(initialValue: upgrade?.relaySourceConfig.map { URL(fileURLWithPath: $0) })
        let resume = bootstrap.newWarehouseResume
        _servicePort = State(initialValue: resume?.port ?? bootstrap.defaultPort)
        _fileKeys = State(initialValue: resume?.usesFileKeys ?? bootstrap.defaultsToFileKeys)
        _relayOrigin = State(initialValue: resume?.relayOrigin ?? bootstrap.defaultRelayOrigin)
        if let resume {
            var paths = BootstrapPathOverrides()
            paths.helper = resume.helper.map { URL(fileURLWithPath: $0) }
            _overrides = State(initialValue: paths)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Label {
                    Text("OpenHealth Mac")
                } icon: {
                    StillChamberMarkShape().fill(.primary)
                        .frame(width: 18, height: 18)
                        .accessibilityHidden(true)
                }.font(.headline)
                PageHeader(title: "欢迎使用 OpenHealth", subtitle: "在这台 Mac 上建立家庭健康仓库，并通过 HealthBridge 同步手机数据。")
                Card(secondary: true, radius: 20, verticalPadding: 24) {
                    if case .complete(let result) = progress { ready(result) }
                    else { form }
                }
                Label("健康仓库与密钥保留在这台 Mac 上", systemImage: "lock.shield")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: 640, alignment: .leading)
            .padding(36)
            .frame(maxWidth: .infinity)
        }
    }

    private var cleanedOwner: String { ownerName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var cleanedRelay: String {
        let value = relayOrigin.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasSuffix("/") {
            let origin = String(value.dropLast())
            if LocalBootstrapController.validRelayOrigin(origin) { return origin }
        }
        return value
    }
    private var canStart: Bool {
        switch mode {
        case .create: (1...80).contains(cleanedOwner.unicodeScalars.count) && LocalBootstrapController.validRelayOrigin(cleanedRelay)
            && LocalBootstrapController.servicePorts.contains(servicePort)
        case .upgrade: sourceConfig != nil
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 16) {
            Picker("初始化方式", selection: $mode) {
                ForEach(SetupWizardMode.allCases) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
            if mode == .create {
                LabeledContent("机主称呼") { TextField("机主称呼", text: $ownerName).labelsHidden() }
                VStack(alignment: .leading, spacing: 6) {
                    Text("云端中转地址（HTTPS）").font(.callout)
                    HStack {
                        TextField("https://relay.example.com", text: $relayOrigin)
                            .accessibilityLabel("云端中转地址")
                        Button("粘贴剪贴板地址") {
                            if let value = NSPasteboard.general.string(forType: .string) { relayOrigin = value }
                        }
                    }
                    if !cleanedRelay.isEmpty && !LocalBootstrapController.validRelayOrigin(cleanedRelay) {
                        Text("请填写 HTTPS 服务地址，省略路径和参数。").font(.caption).foregroundStyle(.secondary)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    selectionRow("选择已有个人配置…", selected: sourceConfig, content: [.json]) { sourceConfig = $0 }
                    selectionRow("选择旧 Relay 配置…（可选）", selected: sourceRelay, content: [.json]) { sourceRelay = $0 }
                    if sourceRelay != nil { Button("移除旧 Relay 配置") { sourceRelay = nil } }
                    Text("升级沿用原仓库位置和密钥；若未提供旧 Relay 配置，向导会生成供合并的公钥绑定。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            DisclosureGroup("高级设置", isExpanded: $advanced) {
                VStack(alignment: .leading, spacing: 9) {
                    Text("本机配置凭据目录（setup-dir）").font(.callout)
                    selectionRow("选择凭据文件夹…", selected: setupDirectory, directory: true) { setupDirectory = $0 }
                    Button("恢复默认凭据目录") { setupDirectory = bootstrap.defaultSetupDirectory }
                        .disabled(setupDirectory.path == bootstrap.defaultSetupDirectory.path)
                    let effectiveDirectory = model.bootstrapController(setupDirectory: setupDirectory).setupDirectory
                    if effectiveDirectory.path != setupDirectory.standardizedFileURL.path {
                        Text("进程环境变量指定的只读凭据目录：\(effectiveDirectory.path)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    selectionRow("选择 Python 解释器…", selected: overrides.python) { overrides.python = $0 }
                    selectionRow("选择健康服务源码目录…", selected: overrides.server, directory: true) { overrides.server = $0 }
                    if mode == .create {
                        LabeledContent("本机服务端口") {
                            TextField("本机服务端口", value: $servicePort, format: .number.grouping(.never))
                                .labelsHidden()
                                .frame(width: 96)
                        }
                        if !LocalBootstrapController.servicePorts.contains(servicePort) {
                            Text("请输入 1024 至 65535 之间的本机服务端口。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        selectionRow("选择签名密钥桥 App…", selected: overrides.helper, content: [.applicationBundle]) { overrides.helper = $0 }
                            .disabled(fileKeys)
                        Text("若系统找不到签名密钥桥，请选择已签名的 OpenHealthOwner.app。")
                            .font(.caption).foregroundStyle(.secondary)
                        Toggle("测试/开发模式：使用本机受保护密钥目录（0700 FileKeys）", isOn: $fileKeys)
                    }
                    if overrides.python != nil || overrides.server != nil || overrides.helper != nil {
                        Button("恢复自动探测") { overrides = BootstrapPathOverrides() }
                    }
                }.padding(.top, 10)
            }
            if case .failed(let error) = progress {
                Label(error.localizedDescription, systemImage: "exclamationmark.circle")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if progress.isRunning {
                ProgressView("正在准备本机仓库、桌面凭据和后台服务…").controlSize(.small)
            }
            HStack {
                Button(mode == .create ? "一键创建仓库并启动后台服务" : "一键无损升级并启动家庭服务") { start() }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(!canStart)
                if model.isPresentingSetupWizard || model.phase != .unconfiguredFirstRun {
                    Button("返回工作台") {
                        progress = .idle
                        model.dismissSetupWizard()
                    }
                }
            }
        }.disabled(progress.isRunning)
    }

    private func ready(_ result: LocalBootstrapResult) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("本机仓库和后台服务已就绪", systemImage: "checkmark.circle.fill").font(.title2.weight(.semibold))
            Text(result.relayConfigPath == nil
                 ? "将公钥绑定合并到云端中转配置，再验证连接。"
                 : "将复制的内容设置为云端中转的 OHA_RELAY_CONFIG，更新服务后验证连接。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                if result.relayConfigPath != nil {
                    Button("复制云端 OHA_RELAY_CONFIG") { copy(result) }
                } else if result.relayPublicBindingsPath != nil {
                    Button("复制云端公钥绑定") { copy(result, publicBindings: true) }
                }
                Button("点击验证云端中转连接") {
                    Task {
                        if !model.canManageFamily { await model.refresh() }
                        await model.verifyRelayConnection(expectedWarehouseId: result.warehouseId)
                    }
                }.disabled(model.isVerifyingRelay || model.isLoading)
            }
            if let copyStatus {
                Text(copyStatus).font(.caption).foregroundStyle(.secondary)
            }
            RelayVerificationStatusView(model: model)
            if !model.runtimeOnline, let error = model.error {
                Text(error.localizedDescription).font(.callout).foregroundStyle(.secondary)
            }
            Button("进入健康工作台") {
                model.section = .overview
                progress = .idle
                model.dismissSetupWizard()
            }.buttonStyle(.borderedProminent).controlSize(.large)
        }
    }

    private func copy(_ result: LocalBootstrapResult, publicBindings: Bool = false) {
        do {
            copySensitive(try model.bootstrapController().relayExport(result, publicBindings: publicBindings))
            copyStatus = publicBindings ? "已复制公钥绑定。" : "已复制云端配置。"
        } catch {
            copyStatus = LocalBootstrapError.relayExportUnavailable.localizedDescription
        }
    }

    private func start() {
        let setup: LocalBootstrapMode
        switch mode {
        case .create: setup = .newWarehouse(ownerName: cleanedOwner, relayOrigin: cleanedRelay, useFileKeys: fileKeys)
        case .upgrade:
            guard let sourceConfig else { return }
            setup = .upgrade(source: sourceConfig, relaySource: sourceRelay)
        }
        let directory = setupDirectory
        let controller = model.bootstrapController(setupDirectory: directory)
        model.rememberPendingSetupDirectory(directory)
        progress = .running
        Task {
            do {
                let result = try await controller.bootstrap(setup, port: servicePort, overrides: overrides)
                progress = await model.finishSetup(result, setupDirectory: directory)
            } catch {
                let failure = error as? LocalBootstrapError ?? .operationFailed
                progress = .failed(failure)
                if [.serverUnavailable, .pythonUnavailable, .helperUnavailable, .serviceNotStarted].contains(failure) {
                    advanced = true
                }
            }
        }
    }

    private func selectionRow(_ title: String, selected: URL?, directory: Bool = false,
                              content: [UTType] = [], select: @escaping (URL) -> Void) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Button(title) {
                let panel = NSOpenPanel()
                panel.title = title
                panel.canChooseDirectories = directory
                panel.canChooseFiles = !directory
                panel.allowsMultipleSelection = false
                panel.allowedContentTypes = content
                if panel.runModal() == .OK, let url = panel.url { select(url) }
            }
            if let selected {
                Text(verbatim: selected.lastPathComponent).font(.caption).lineLimit(1)
                    .help(selected.path)
            }
        }
    }
}

struct RelayVerificationStatusView: View {
    let model: WorkspaceModel
    var body: some View {
        if model.isVerifyingRelay {
            ProgressView("正在验证云端中转…").controlSize(.small)
        } else if let result = model.relayVerification {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    StatusBadge(text: result.reachable ? "网络可达" : "网络未连通", tone: result.reachable ? .healthy : .warning)
                    StatusBadge(text: result.authenticated ? "签名鉴权通过" : "签名鉴权未通过", tone: result.authenticated ? .healthy : .warning)
                    StatusBadge(text: result.mailboxSupported ? "单次扫码信箱已启用" : "单次扫码信箱未启用", tone: result.mailboxSupported ? .healthy : .warning)
                }
                Text(verbatim: result.detail).font(.caption).foregroundStyle(.secondary)
            }
        } else if let error = model.relayVerificationError {
            Label(error.localizedDescription, systemImage: "exclamationmark.circle")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
