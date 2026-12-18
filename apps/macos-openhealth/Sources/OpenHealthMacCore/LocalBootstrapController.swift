import Foundation

public protocol BootstrapProcessRunner: Sendable {
    func run(executable: URL, arguments: [String], environment: [String: String]) async throws -> BootstrapProcessResult
}

public struct BootstrapProcessResult: Sendable {
    public let exitStatus: Int32
    public let stdout: Data

    public init(exitStatus: Int32, stdout: Data = Data()) {
        self.exitStatus = exitStatus
        self.stdout = stdout
    }
}

public struct FoundationBootstrapProcessRunner: BootstrapProcessRunner {
    public init() {}

    public func run(executable: URL, arguments: [String], environment: [String: String]) async throws -> BootstrapProcessResult {
        try await Task.detached(priority: .userInitiated) {
            let process = Process()
            let output = Pipe()
            process.executableURL = executable
            process.arguments = arguments
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.standardOutput = output
            try process.run()
            // Drain before waiting so a child cannot block on a full pipe.
            let handle = output.fileHandleForReading
            var bytes = Data()
            var oversized = false
            while let chunk = try handle.read(upToCount: 8192), !chunk.isEmpty {
                if bytes.count + chunk.count <= 65_536 && !oversized { bytes.append(chunk) }
                else { oversized = true }
            }
            process.waitUntilExit()
            return BootstrapProcessResult(exitStatus: process.terminationStatus, stdout: oversized ? Data() : bytes)
        }.value
    }
}

public enum LocalBootstrapError: Error, LocalizedError, Equatable, Sendable {
    case invalidOwnerName, invalidRelayOrigin, invalidPort, configLocation, serverUnavailable, pythonUnavailable, helperUnavailable
    case sourceUnavailable, operationFailed, invalidResponse, serviceNotStarted, relayExportUnavailable
    case desktopNotReady(DesktopError?), familyUnavailable, managementNotReady(DesktopAdminError?), warehouseMismatch

    public var errorDescription: String? {
        switch self {
        case .invalidOwnerName: "请输入 1 至 80 个字符的机主称呼。"
        case .invalidRelayOrigin: "请输入完整的 HTTPS 中转地址，例如 https://relay.example.com。"
        case .invalidPort: "请输入 1024 至 65535 之间的本机服务端口。"
        case .configLocation: "请将两份桌面凭据指向同一设置目录中的 desktop-read.json 与 desktop-admin.json，再启动向导。"
        case .serverUnavailable: "找不到健康服务源码。请在高级设置中选择包含 health_server 的目录。"
        case .pythonUnavailable: "找不到可运行健康服务的 Python。请在高级设置中选择已安装 SQLCipher、cryptography 与 pyhpke 的 Python。"
        case .helperUnavailable: "找不到有效的签名密钥桥。请在高级设置中选择已签名的 OpenHealthOwner.app。"
        case .sourceUnavailable: "无法读取所选的旧配置文件。请重新选择。"
        case .operationFailed: "本机初始化未完成。请核对所选配置、密钥桥和后台服务状态后重试。"
        case .invalidResponse: "本机初始化返回的数据不完整。请重试。"
        case .serviceNotStarted: "本机配置已生成，后台服务尚未就绪。若首次启动时端口被占用，可在高级设置中更换本机服务端口后重试。"
        case .relayExportUnavailable: "无法读取受保护的云端配置。请核对本机配置目录。"
        case .desktopNotReady(let error): error?.localizedDescription ?? "工作台只读连接尚未就绪。请重试。"
        case .familyUnavailable: "当前本机服务尚未提供家庭管理。请检查后台服务并重试。"
        case .managementNotReady(let error): error?.localizedDescription ?? "本机家庭管理尚未就绪。请重试。"
        case .warehouseMismatch: "本机服务与本次设置的仓库不一致。请检查后台服务并重试。"
        }
    }
}

public struct LocalBootstrapResult: Decodable, Sendable {
    public let configPath: String
    public let desktopReadPath: String
    public let desktopAdminPath: String
    public let warehouseId: String
    public let origin: String
    public let relayConfigPath: String?
    public let relayPublicBindingsPath: String?
    public let serviceStarted: Bool
}

public enum WelcomeSetupProgress: Sendable {
    case idle, running, complete(LocalBootstrapResult), failed(LocalBootstrapError)

    public var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    public func showsWelcome(for phase: DesktopConnectionPhase) -> Bool {
        if case .idle = self { return phase == .unconfiguredFirstRun }
        return true
    }

    public func watchesForExternalSetup(in phase: DesktopConnectionPhase) -> Bool {
        if case .idle = self { return phase == .unconfiguredFirstRun }
        return false
    }
}

public struct BootstrapPathOverrides: Sendable {
    public var python: URL?
    public var server: URL?
    public var helper: URL?
    public init() {}
}

public enum SetupWizardMode: String, CaseIterable, Identifiable, Sendable {
    case create = "新建家庭健康仓库"
    case upgrade = "从已有个人配置升级"
    public var id: Self { self }
}

public enum LocalBootstrapMode: Sendable {
    case newWarehouse(ownerName: String, relayOrigin: String, useFileKeys: Bool)
    case upgrade(source: URL, relaySource: URL?)
}

public enum RelaySetupExport: Equatable, Sendable {
    case fullConfig, publicBindings

    public var copyTitle: String {
        switch self {
        case .fullConfig: "复制云端完整配置"
        case .publicBindings: "复制云端升级公钥绑定"
        }
    }
}

public struct LocalBootstrapController: Sendable {
    public struct NewWarehouseResume: Decodable, Sendable {
        public let relayOrigin: String
        public let port: Int?
        public let helper: String?
        private let keyProvider: String?
        public var usesFileKeys: Bool { keyProvider == "file" }
    }

    public struct UpgradeResume: Decodable, Sendable {
        private let targetSetupDir: String?
        public let sourceConfig: String
        public let relaySourceConfig: String?

        public var targetSetupDirectory: URL? {
            guard let targetSetupDir, targetSetupDir.hasPrefix("/") else { return nil }
            return URL(fileURLWithPath: targetSetupDir, isDirectory: true).standardizedFileURL
        }
    }

    private struct BootstrapJournal: Decodable {
        let owner: NewWarehouseResume
    }

    private let runner: any BootstrapProcessRunner
    private let environment: [String: String]
    private let home: URL
    private let bundlePaths: [String: String]
    private let searchRoots: [URL]
    private let readConfigurationURL: URL
    private let adminConfigurationURL: URL
    public let preferredSetupDirectory: URL
    public let setupDirectory: URL

    public init(runner: any BootstrapProcessRunner = FoundationBootstrapProcessRunner(),
                environment: [String: String] = ProcessInfo.processInfo.environment,
                home: URL = FileManager.default.homeDirectoryForCurrentUser,
                defaults: UserDefaults = .standard,
                setupDirectory: URL? = nil,
                bundlePaths: [String: String] = Bundle.main.infoDictionary?.compactMapValues { $0 as? String } ?? [:],
                searchRoots: [URL] = [URL(fileURLWithPath: FileManager.default.currentDirectoryPath), Bundle.main.bundleURL]) {
        self.runner = runner
        self.environment = environment
        self.home = home
        self.bundlePaths = bundlePaths
        self.searchRoots = searchRoots
        let preferred = DesktopLocalFile.preferredSetupDirectory(home: home, defaults: defaults, selection: setupDirectory)
        preferredSetupDirectory = preferred.standardizedFileURL
        let readURL = DesktopConfig.configurationURL(environment: environment, home: home,
                                                      defaults: defaults, setupDirectory: preferredSetupDirectory)
        let adminURL = DesktopAdminConfig.configurationURL(environment: environment, home: home,
                                                            defaults: defaults, setupDirectory: preferredSetupDirectory)
        let routedRead = (try? DesktopLocalFile.routedCredentialURL(readURL, name: "desktop-read.json")) ?? readURL
        let upgrade = Self.readUpgradeResume(in: routedRead.deletingLastPathComponent())
        if let setupDirectory, let target = upgrade?.targetSetupDirectory,
           setupDirectory.standardizedFileURL.path == target.path {
            // Resume the recorded upgrade even when an environment override
            // still points to the original desktop credentials.
            readConfigurationURL = target.appendingPathComponent("desktop-read.json")
            adminConfigurationURL = target.appendingPathComponent("desktop-admin.json")
        } else {
            readConfigurationURL = routedRead
            adminConfigurationURL = (try? DesktopAdminConfig.routedCredentialURL(adminURL, readURL: readURL,
                                                                                environment: environment)) ?? adminURL
        }
        self.setupDirectory = readConfigurationURL.deletingLastPathComponent().standardizedFileURL
    }

    public var defaultSetupDirectory: URL { DesktopLocalFile.defaultSetupDirectory(home: home) }
    public static let servicePorts = 1024...65535
    public var defaultPort: Int {
        guard let port = environment["OHA_BOOTSTRAP_PORT"].flatMap(Int.init), Self.servicePorts.contains(port) else { return 18789 }
        return port
    }
    public var defaultRelayOrigin: String {
        environment["OHA_DEFAULT_RELAY_ORIGIN"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
    public var defaultsToFileKeys: Bool { environment["OHA_DEFAULT_FILE_KEYS"] == "1" }
    public var journalURL: URL { setupDirectory.appendingPathComponent("bootstrap-state.json") }
    public var hasBootstrapJournal: Bool { FileManager.default.fileExists(atPath: journalURL.path) }
    public var ownerConfig: URL? {
        ["mac-owner.json", "mac_owner.json"].map { setupDirectory.appendingPathComponent($0) }
            .first { FileManager.default.isReadableFile(atPath: $0.path) }
    }
    public var hasIncompleteSetup: Bool {
        hasPendingUpgrade || (try? DesktopLocalFile.bootstrapLaunchPending(in: setupDirectory)) == true
            || ((hasBootstrapJournal || ownerConfig != nil)
                && !FileManager.default.fileExists(atPath: adminConfigurationURL.path))
    }
    public var hasPendingUpgrade: Bool {
        do { return try DesktopLocalFile.pendingUpgrade(in: setupDirectory) != nil }
        catch { return true }
    }
    public var upgradeResume: UpgradeResume? {
        Self.readUpgradeResume(in: setupDirectory)
    }
    private static func readUpgradeResume(in directory: URL) -> UpgradeResume? {
        guard let data = try? DesktopLocalFile.pendingUpgrade(in: directory) else { return nil }
        return try? WireJSON.decode(UpgradeResume.self, from: data)
    }
    public var newWarehouseResume: NewWarehouseResume? {
        guard let data = try? DesktopLocalFile.read(journalURL, limit: 65_536) else { return nil }
        return (try? WireJSON.decode(BootstrapJournal.self, from: data))?.owner
    }

    public static func validRelayOrigin(_ value: String) -> Bool {
        FamilyPairingInvitation.validRelayOrigin(value)
    }

    public func bootstrap(_ mode: LocalBootstrapMode, port: Int? = nil,
                          overrides: BootstrapPathOverrides = .init()) async throws -> LocalBootstrapResult {
        let files = FileManager.default
        let personalRoot = setupDirectory.deletingLastPathComponent()
        // The credential files may not exist yet. Normalize their parent directories first.
        guard readConfigurationURL.lastPathComponent == "desktop-read.json",
              adminConfigurationURL.lastPathComponent == "desktop-admin.json",
              adminConfigurationURL.deletingLastPathComponent().standardizedFileURL.path == setupDirectory.path
        else { throw LocalBootstrapError.configLocation }

        var args = ["-m", "health_server.mac_admin"]
        let expectedPort: Int?
        switch mode {
        case .newWarehouse(let name, let relay, let useFileKeys):
            guard (1...80).contains(name.unicodeScalars.count) else { throw LocalBootstrapError.invalidOwnerName }
            guard Self.validRelayOrigin(relay) else { throw LocalBootstrapError.invalidRelayOrigin }
            let selectedPort = port ?? newWarehouseResume?.port ?? defaultPort
            guard Self.servicePorts.contains(selectedPort) else { throw LocalBootstrapError.invalidPort }
            expectedPort = selectedPort
            args += ["bootstrap", "--warehouse-dir", personalRoot.appendingPathComponent("warehouse").path,
                     "--relay-origin", relay, "--owner-name", name, "--port", String(selectedPort)]
            if useFileKeys {
                args += ["--key-provider", "file", "--key-directory", personalRoot.appendingPathComponent("keys").path]
            } else {
                let helper = try await findHelper(overrides.helper)
                args += ["--helper", helper.path]
            }
        case .upgrade(let source, let relaySource):
            expectedPort = nil
            guard files.isReadableFile(atPath: source.path),
                  relaySource.map({ files.isReadableFile(atPath: $0.path) }) ?? true
            else { throw LocalBootstrapError.sourceUnavailable }
            args += ["bootstrap-upgrade", "--source-config", source.path]
            if let relaySource { args += ["--relay-source-config", relaySource.path] }
        }

        let server = try findServer(overrides.server)
        var processEnvironment = environment
        processEnvironment["PYTHONPATH"] = server.path
        let python = try await findPython(overrides.python, server: server, environment: processEnvironment)
        args += ["--setup-dir", setupDirectory.path, "--install-launchd", "--python-executable", python.path,
                 "--server-pythonpath", server.path]
        let run: BootstrapProcessResult
        do { run = try await runner.run(executable: python, arguments: args, environment: processEnvironment) }
        catch { throw LocalBootstrapError.operationFailed }
        guard run.exitStatus == 0 else { throw LocalBootstrapError.operationFailed }
        guard let result = try? WireJSON.decode(LocalBootstrapResult.self, from: run.stdout),
              FamilyIdentifier.isUUID(result.warehouseId),
              (try? DesktopConfig.validatedLoopbackOrigin(result.origin)) != nil,
              expectedPort == nil || URL(string: result.origin)?.port == expectedPort,
              result.configPath == setupDirectory.appendingPathComponent("mac-owner.json").path,
              result.desktopReadPath == setupDirectory.appendingPathComponent("desktop-read.json").path,
              result.desktopAdminPath == setupDirectory.appendingPathComponent("desktop-admin.json").path,
              result.relayConfigPath == nil || result.relayConfigPath == relayConfigURL.path,
              result.relayPublicBindingsPath == nil || result.relayPublicBindingsPath == relayPublicBindingsURL.path
        else { throw LocalBootstrapError.invalidResponse }
        guard result.serviceStarted else { throw LocalBootstrapError.serviceNotStarted }
        return result
    }

    public var relayConfigURL: URL { setupDirectory.appendingPathComponent("relay-family-config.json") }
    public var relayPublicBindingsURL: URL { setupDirectory.appendingPathComponent("relay-family-public-bindings.json") }
    public var hasRelayConfig: Bool { FileManager.default.fileExists(atPath: relayConfigURL.path) }
    public var relaySetupExport: RelaySetupExport? {
        if hasRelayConfig { return .fullConfig }
        if FileManager.default.fileExists(atPath: relayPublicBindingsURL.path) { return .publicBindings }
        return nil
    }

    public func relayExport(_ result: LocalBootstrapResult? = nil, publicBindings: Bool = false) throws -> String {
        let expected = publicBindings ? relayPublicBindingsURL : relayConfigURL
        if let result {
            let path = publicBindings ? result.relayPublicBindingsPath : result.relayConfigPath
            guard path == expected.path else { throw LocalBootstrapError.relayExportUnavailable }
        }
        guard let data = try? DesktopLocalFile.read(expected, limit: 4_194_304),
              let payload = String(data: data, encoding: .utf8),
              (try? JSONSerialization.jsonObject(with: data)) is [String: Any]
        else { throw LocalBootstrapError.relayExportUnavailable }
        return payload
    }

    private func preferredPaths(_ override: URL?, _ env: String, _ info: String, _ defaults: [URL]) -> [URL] {
        if let override { return [override] }
        let configured = [environment[env], bundlePaths[info]].compactMap { path -> URL? in
            guard let path, !path.isEmpty else { return nil }
            let expanded = path.hasPrefix("~/") ? home.appendingPathComponent(String(path.dropFirst(2))).path : path
            return URL(fileURLWithPath: expanded)
        }
        return configured + defaults
    }

    private func uniqueURLs(_ urls: [URL]) -> [URL] {
        var seen: Set<String> = []
        return urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    private func personalRoots() -> [URL] {
        uniqueURLs([setupDirectory.deletingLastPathComponent(),
                    home.appendingPathComponent("OpenHealthAgentPersonal")])
    }

    private func findServer(_ override: URL?) throws -> URL {
        var defaults = personalRoots().flatMap { root in
            [root.appendingPathComponent("current/services/health-server"),
             root.appendingPathComponent("services/health-server")]
        }
        for start in searchRoots {
            var parent = start.standardizedFileURL
            while parent.path != "/" {
                defaults += [parent, parent.appendingPathComponent("services/health-server")]
                parent.deleteLastPathComponent()
            }
        }
        let candidates = preferredPaths(override, "OHA_SERVER_PYTHONPATH", "OHADefaultServerPythonPath", uniqueURLs(defaults))
        guard let path = candidates.first(where: {
            FileManager.default.isReadableFile(atPath: $0.appendingPathComponent("health_server/mac_admin.py").path)
        }) else { throw LocalBootstrapError.serverUnavailable }
        return path
    }

    private func findPython(_ override: URL?, server: URL, environment: [String: String]) async throws -> URL {
        let venvRoots = uniqueURLs([
            server,
            server.deletingLastPathComponent(),
            server.deletingLastPathComponent().deletingLastPathComponent(),
        ] + personalRoots().flatMap { [$0.appendingPathComponent("current"), $0] })
        let venvs = venvRoots.map { $0.appendingPathComponent(".venv/bin/python3") }
        let system = ["/opt/homebrew/bin/python3", "/usr/local/bin/python3"].map { URL(fileURLWithPath: $0) }
        let candidates = preferredPaths(override, "OHA_PYTHON_EXECUTABLE", "OHADefaultPythonExecutable", venvs + system)
        for path in candidates where FileManager.default.isExecutableFile(atPath: path.path) {
            try Task.checkCancellation()
            if let result = try? await runner.run(executable: path,
                                                  arguments: ["-c", "import sqlcipher3, cryptography, pyhpke, health_server.mac_admin"],
                                                  environment: environment),
               result.exitStatus == 0 { return path }
        }
        throw LocalBootstrapError.pythonUnavailable
    }

    private func findHelper(_ override: URL?) async throws -> URL {
        let defaults = [home.appendingPathComponent("OpenHealthAgentPersonal/bin/OpenHealthOwner.app"),
                        URL(fileURLWithPath: "/Applications/OpenHealthOwner.app")]
        let candidates = preferredPaths(override, "OHA_KEYCHAIN_HELPER", "OHAKeychainHelperPath", defaults)
        for candidate in candidates {
            let helper = candidate.pathExtension.lowercased() == "app"
                ? candidate.appendingPathComponent("Contents/MacOS/MacKeychainBridge") : candidate
            guard FileManager.default.isExecutableFile(atPath: helper.path) else { continue }
            let signature = try? await runner.run(executable: URL(fileURLWithPath: "/usr/bin/codesign"),
                                                  arguments: ["--verify", "--strict", helper.path], environment: environment)
            if signature?.exitStatus == 0 { return helper }
        }
        throw LocalBootstrapError.helperUnavailable
    }
}
