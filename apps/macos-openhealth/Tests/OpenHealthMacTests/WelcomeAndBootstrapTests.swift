import CryptoKit
import XCTest
@testable import OpenHealthMacCore

private actor BootstrapRunnerFixture: BootstrapProcessRunner {
    struct Call: Sendable {
        let executable: URL
        let arguments: [String]
        let environment: [String: String]
    }
    private(set) var calls: [Call] = []
    let response: Data
    let rejectedPython: URL?

    init(response: Data, rejectedPython: URL? = nil) {
        self.response = response
        self.rejectedPython = rejectedPython
    }

    func run(executable: URL, arguments: [String], environment: [String: String]) -> BootstrapProcessResult {
        calls.append(Call(executable: executable, arguments: arguments, environment: environment))
        return BootstrapProcessResult(exitStatus: executable == rejectedPython ? 1 : 0,
                                      stdout: arguments.first == "-m" ? response : Data())
    }
}

@MainActor final class WelcomeAndBootstrapTests: XCTestCase {
    private let warehouseId = "00000000-0000-0000-0000-000000000001"
    private let loopback = "http://127.0.0.1:18789"

    func testMissingAndUnsafeDesktopCredentialsEnterDifferentViews() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("desktop-read.json")
        let environment = ["OHA_DESKTOP_CONFIG": config.path]
        let transport = FixtureTransport(responses: ["/local/v2/status": Fixtures.status, "/local/v2/overview": Fixtures.overview])
        let model = WorkspaceModel(clientProvider: {
            try DesktopClient(config: DesktopConfig.load(environment: environment, home: root), transport: transport)
        }, adminClientProvider: { throw DesktopAdminError.configurationMissing })
        await model.refresh()
        XCTAssertEqual(model.phase, .unconfiguredFirstRun)
        XCTAssertTrue(WelcomeSetupProgress.idle.showsWelcome(for: model.phase))
        XCTAssertTrue(WelcomeSetupProgress.idle.watchesForExternalSetup(in: model.phase))
        XCTAssertFalse(WelcomeSetupProgress.running.watchesForExternalSetup(in: model.phase))

        try write(Fixtures.data("{}"), to: config, mode: 0o600)
        await model.refresh()
        XCTAssertEqual(model.phase, .configurationInvalid)
        XCTAssertFalse(WelcomeSetupProgress.idle.showsWelcome(for: model.phase))
        XCTAssertTrue(model.canOpenSetupWizardFromRecovery)

        let read = try JSONSerialization.data(withJSONObject: [
            "protocol": "oha-desktop-read-v2", "origin": loopback, "token": Fixtures.token,
            "token_id": "test", "issued_at": "2026-12-01T00:00:00Z"
        ])
        try write(read, to: config, mode: 0o644)
        await model.refresh()
        XCTAssertEqual(model.phase, .configurationInvalid)
        let rejectedRequests = await transport.requests
        XCTAssertTrue(rejectedRequests.isEmpty)

        try write(read, to: config, mode: 0o600)
        await model.refresh()
        XCTAssertEqual(model.phase, .ready(hasIngestedData: true))
        XCTAssertFalse(WelcomeSetupProgress.idle.showsWelcome(for: model.phase))
        XCTAssertTrue(WelcomeSetupProgress.running.showsWelcome(for: model.phase))
        XCTAssertTrue(model.canUpgradeLegacyWarehouse)
        model.presentSetupWizard(mode: .upgrade)
        XCTAssertTrue(model.isPresentingSetupWizard)
        XCTAssertEqual(model.wizardInitialMode, .upgrade)
        model.dismissSetupWizard()
        XCTAssertFalse(model.isPresentingSetupWizard)
        for status in [401, 403] {
            let unauthorized = WorkspaceModel(clientProvider: {
                try DesktopClient(config: DesktopConfig.load(environment: environment, home: root),
                                  transport: FixtureTransport(statusCode: status))
            }, adminClientProvider: { throw DesktopAdminError.configurationMissing })
            await unauthorized.refresh()
            XCTAssertEqual(unauthorized.phase, .authInvalid)
            XCTAssertFalse(WelcomeSetupProgress.idle.showsWelcome(for: unauthorized.phase))
            XCTAssertTrue(unauthorized.canOpenSetupWizardFromRecovery)
        }
    }

    func testOfflinePartialSetupReopensWizardAndRecoversNewWarehouseParameters() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "oha-mac-setup-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let custom = root.appendingPathComponent("Interrupted setup", isDirectory: true)
        try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: false)
        try write(Fixtures.data(#"{"owner":{"relay_origin":"https://relay.example","key_provider":"file"}}"#),
                  to: custom.appendingPathComponent("bootstrap-state.json"), mode: 0o600)
        let original = WorkspaceModel(setupDefaults: defaults, setupEnvironment: [:], setupHome: root)
        original.rememberPendingSetupDirectory(custom)
        let reopened = WorkspaceModel(clientProvider: {
            DesktopClient(config: try DesktopConfig(protocolName: "oha-desktop-read-v2",
                                                    origin: "http://127.0.0.1:18789", token: Fixtures.token),
                          transport: FixtureTransport(failure: true))
        }, setupDefaults: defaults, setupEnvironment: [:], setupHome: root)

        await reopened.refresh()
        XCTAssertEqual(reopened.phase, .runtimeOffline)
        XCTAssertTrue(reopened.canOpenSetupWizardFromRecovery)
        XCTAssertTrue(reopened.wizardBootstrapController.hasIncompleteSetup)
        reopened.presentSetupWizard()
        XCTAssertTrue(reopened.isPresentingSetupWizard)
        XCTAssertEqual(reopened.wizardInitialMode, .create)
        XCTAssertEqual(reopened.wizardBootstrapController.setupDirectory.path, custom.path)
        let resume = try XCTUnwrap(reopened.wizardBootstrapController.newWarehouseResume)
        XCTAssertEqual(resume.relayOrigin, "https://relay.example")
        XCTAssertTrue(resume.usesFileKeys)
        XCTAssertEqual(reopened.bootstrapController().setupDirectory.path, root.appendingPathComponent("OpenHealthAgentPersonal/setup").path)
    }

    func testVerifiedCustomSetupPersistsForBothClientsAndPreservesEnvironmentOverride() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "oha-mac-setup-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let custom = root.appendingPathComponent("Custom setup", isDirectory: true)
        let defaultSetup = DesktopLocalFile.defaultSetupDirectory(home: root)
        try writeCredentials(to: custom)

        let result = try WireJSON.decode(LocalBootstrapResult.self, from: output(setup: custom))
        let model = try makeSetupModel(defaults: defaults, home: root, members: familyMembers)
        model.rememberPendingSetupDirectory(custom)
        guard case .complete = await model.finishSetup(result, setupDirectory: custom) else {
            return XCTFail("Verified family warehouse should enter the completion page")
        }

        let relaunchedDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let reopened = WorkspaceModel(setupDefaults: relaunchedDefaults, setupEnvironment: [:], setupHome: root)
        XCTAssertEqual(reopened.bootstrapController().setupDirectory.path, custom.path)
        XCTAssertNil(relaunchedDefaults.string(forKey: DesktopLocalFile.pendingSetupDirectoryKey))
        let read = try DesktopConfig.load(environment: [:], home: root, defaults: relaunchedDefaults)
        let admin = try DesktopAdminConfig.load(environment: [:], home: root, defaults: relaunchedDefaults)
        XCTAssertEqual(read.origin.absoluteString, loopback)
        XCTAssertEqual(admin.origin, read.origin)
        let readOverride = root.appendingPathComponent("explicit-read.json")
        let adminOverride = root.appendingPathComponent("explicit-admin.json")
        let environment = ["OHA_DESKTOP_CONFIG": readOverride.path, "OHA_DESKTOP_ADMIN_CONFIG": adminOverride.path]
        XCTAssertEqual(DesktopConfig.configurationURL(environment: environment, home: root, defaults: relaunchedDefaults), readOverride)
        XCTAssertEqual(DesktopAdminConfig.configurationURL(environment: environment, home: root, defaults: relaunchedDefaults), adminOverride)
        XCTAssertEqual(DesktopAdminConfig.configurationURL(environment: ["OHA_DESKTOP_CONFIG": readOverride.path],
                                                           home: root, defaults: relaunchedDefaults),
                       custom.appendingPathComponent("desktop-admin.json"))

        let resetResult = try WireJSON.decode(LocalBootstrapResult.self, from: output(setup: defaultSetup))
        guard case .complete = await model.finishSetup(resetResult, setupDirectory: defaultSetup) else {
            return XCTFail("Verified default setup should enter the completion page")
        }
        XCTAssertNil(relaunchedDefaults.string(forKey: DesktopLocalFile.customSetupDirectoryKey))
        XCTAssertEqual(reopened.bootstrapController().setupDirectory.path, defaultSetup.path)
    }

    func testIncompleteBootstrapNeverCompletesOrReplacesSavedDirectory() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "oha-mac-setup-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let custom = root.appendingPathComponent("Candidate setup", isDirectory: true)
        let result = try WireJSON.decode(LocalBootstrapResult.self, from: output(setup: custom))
        let stopped = try WireJSON.decode(LocalBootstrapResult.self, from: output(setup: custom, serviceStarted: false))
        let legacy = try makeSetupModel(defaults: defaults, home: root)
        let offline = try makeSetupModel(defaults: defaults, home: root, offline: true)
        let noAdmin = try makeSetupModel(defaults: defaults, home: root, members: familyMembers, missingAdmin: true)
        let revokedAdmin = try makeSetupModel(defaults: defaults, home: root, members: familyMembers, adminStatus: 401)
        let wrongWarehouseStatus = setupStatus(warehouse: "00000000-0000-0000-0000-000000000002")
        let wrongWarehouse = try makeSetupModel(defaults: defaults, home: root, members: familyMembers,
                                                status: wrongWarehouseStatus)
        let missingWarehouse = try makeSetupModel(defaults: defaults, home: root, members: familyMembers,
                                                  status: Fixtures.status)

        let scenarios: [(WorkspaceModel, LocalBootstrapResult, LocalBootstrapError)] = [
            (legacy, stopped, .serviceNotStarted),
            (offline, result, .desktopNotReady(.runtimeOffline)),
            (legacy, result, .familyUnavailable),
            (noAdmin, result, .managementNotReady(.configurationMissing)),
            (revokedAdmin, result, .managementNotReady(.unauthorized)),
            (wrongWarehouse, result, .warehouseMismatch),
            (missingWarehouse, result, .warehouseMismatch)
        ]
        for (model, response, expectedFailure) in scenarios {
            guard case .failed(let failure) = await model.finishSetup(response, setupDirectory: custom) else {
                XCTFail("Setup should remain retryable for \(expectedFailure)")
                continue
            }
            XCTAssertEqual(failure, expectedFailure)
            XCTAssertNil(defaults.string(forKey: DesktopLocalFile.customSetupDirectoryKey))
        }
    }

    func testNewBootstrapUsesExactArgumentsAndProtectedExport() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let personal = root.appendingPathComponent("OpenHealthAgentPersonal")
        let setup = personal.appendingPathComponent("Custom setup", isDirectory: true)
        try FileManager.default.createDirectory(at: setup, withIntermediateDirectories: true)
        let server = try makeServer(in: root)
        let rejected = root.appendingPathComponent("python rejected")
        let python = root.appendingPathComponent("Python 3")
        try write(Data(), to: rejected, mode: 0o700)
        try write(Data(), to: python, mode: 0o700)
        let relayConfig = setup.appendingPathComponent("relay-family-config.json")
        let runner = BootstrapRunnerFixture(response: try output(setup: setup, relay: relayConfig), rejectedPython: rejected)
        let controller = LocalBootstrapController(runner: runner,
            environment: ["OHA_PYTHON_EXECUTABLE": rejected.path, "OHA_SERVER_PYTHONPATH": server.path],
            home: root, setupDirectory: setup, bundlePaths: ["OHADefaultPythonExecutable": python.path], searchRoots: [])

        let owner = "机主 ; $(literal)"
        let relay = "https://relay.example:9443"
        let result = try await controller.bootstrap(.newWarehouse(ownerName: owner, relayOrigin: relay, useFileKeys: true))
        XCTAssertEqual(result.warehouseId, warehouseId)
        XCTAssertEqual(result.origin, loopback)
        XCTAssertTrue(WelcomeSetupProgress.complete(result).showsWelcome(for: .ready(hasIngestedData: false)))
        let calls = await runner.calls
        XCTAssertEqual(calls.map(\.executable), [rejected, python, python])
        XCTAssertEqual(calls[1].arguments, ["-c", "import sqlcipher3, cryptography, pyhpke, health_server.mac_admin"])
        XCTAssertEqual(calls[2].environment["PYTHONPATH"], server.path)
        XCTAssertEqual(calls[2].arguments, ["-m", "health_server.mac_admin", "bootstrap",
            "--warehouse-dir", personal.appendingPathComponent("warehouse").path, "--relay-origin", relay, "--owner-name", owner,
            "--port", "18789",
            "--key-provider", "file", "--key-directory", personal.appendingPathComponent("keys").path,
            "--setup-dir", setup.path, "--install-launchd", "--python-executable", python.path, "--server-pythonpath", server.path])

        try write(Fixtures.data(#"{"synthetic":"fixture"}"#), to: relayConfig, mode: 0o600)
        XCTAssertEqual(try controller.relayExport(result), #"{"synthetic":"fixture"}"#)
        XCTAssertTrue(controller.hasRelayConfig)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: relayConfig.path)
        XCTAssertThrowsError(try controller.relayExport(result))
    }

    func testBootstrapPrefersDeployedCurrentReleaseOverLegacyLayout() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let personal = root.appendingPathComponent("OpenHealthAgentPersonal", isDirectory: true)
        let setup = personal.appendingPathComponent("setup", isDirectory: true)
        try fm.createDirectory(at: setup, withIntermediateDirectories: true)

        // Create legacy default server + .venv alongside a deployed current -> releases/<tag> layout.
        let legacyServer = personal.appendingPathComponent("services/health-server", isDirectory: true)
        try fm.createDirectory(at: legacyServer.appendingPathComponent("health_server"), withIntermediateDirectories: true)
        try write(Data(), to: legacyServer.appendingPathComponent("health_server/mac_admin.py"), mode: 0o600)
        let legacyPython = personal.appendingPathComponent(".venv/bin/python3")
        try fm.createDirectory(at: legacyPython.deletingLastPathComponent(), withIntermediateDirectories: true)
        try write(Data(), to: legacyPython, mode: 0o700)

        let release = personal.appendingPathComponent("releases/rel-20261218-test", isDirectory: true)
        let releaseServer = release.appendingPathComponent("services/health-server", isDirectory: true)
        try fm.createDirectory(at: releaseServer.appendingPathComponent("health_server"), withIntermediateDirectories: true)
        try write(Data(), to: releaseServer.appendingPathComponent("health_server/mac_admin.py"), mode: 0o600)
        let sharedPython = personal.appendingPathComponent("venvs/py312-test/bin/python3")
        try fm.createDirectory(at: sharedPython.deletingLastPathComponent(), withIntermediateDirectories: true)
        try write(Data(), to: sharedPython, mode: 0o700)
        try fm.createSymbolicLink(atPath: release.appendingPathComponent(".venv").path, withDestinationPath: "../../venvs/py312-test")
        try fm.createSymbolicLink(atPath: personal.appendingPathComponent("current").path, withDestinationPath: release.path)

        let runner = BootstrapRunnerFixture(response: try output(setup: setup))
        let controller = LocalBootstrapController(runner: runner, environment: [:], home: root,
                                                  setupDirectory: setup, bundlePaths: [:], searchRoots: [])
        _ = try await controller.bootstrap(.newWarehouse(ownerName: "机主", relayOrigin: "https://relay.example", useFileKeys: true))

        let expectedServer = personal.appendingPathComponent("current/services/health-server").path
        let expectedPython = personal.appendingPathComponent("current/.venv/bin/python3").path
        let calls = await runner.calls
        XCTAssertEqual(calls.map(\.executable.path), [expectedPython, expectedPython])
        XCTAssertEqual(calls[0].environment["PYTHONPATH"], expectedServer)
        XCTAssertEqual(calls[1].environment["PYTHONPATH"], expectedServer)
        let pythonArgIndex = try XCTUnwrap(calls[1].arguments.firstIndex(of: "--python-executable"))
        let serverArgIndex = try XCTUnwrap(calls[1].arguments.firstIndex(of: "--server-pythonpath"))
        XCTAssertEqual(calls[1].arguments[pythonArgIndex + 1], expectedPython)
        XCTAssertEqual(calls[1].arguments[serverArgIndex + 1], expectedServer)
    }

    func testBootstrapPrefersCustomPersonalRootCurrentAndFallsBackToLegacy() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default

        // Default home legacy layout.
        let defaultPersonal = root.appendingPathComponent("OpenHealthAgentPersonal", isDirectory: true)
        let defaultSetup = defaultPersonal.appendingPathComponent("setup", isDirectory: true)
        try fm.createDirectory(at: defaultSetup, withIntermediateDirectories: true)
        let legacyServer = defaultPersonal.appendingPathComponent("services/health-server", isDirectory: true)
        try fm.createDirectory(at: legacyServer.appendingPathComponent("health_server"), withIntermediateDirectories: true)
        try write(Data(), to: legacyServer.appendingPathComponent("health_server/mac_admin.py"), mode: 0o600)
        let legacyPython = defaultPersonal.appendingPathComponent(".venv/bin/python3")
        try fm.createDirectory(at: legacyPython.deletingLastPathComponent(), withIntermediateDirectories: true)
        try write(Data(), to: legacyPython, mode: 0o700)

        // Custom personal root with a deployed current release.
        let customPersonal = root.appendingPathComponent("CustomPersonal", isDirectory: true)
        let customSetup = customPersonal.appendingPathComponent("setup", isDirectory: true)
        try fm.createDirectory(at: customSetup, withIntermediateDirectories: true)
        let customRelease = customPersonal.appendingPathComponent("releases/rel-custom", isDirectory: true)
        try fm.createDirectory(at: customRelease.appendingPathComponent("services/health-server/health_server"), withIntermediateDirectories: true)
        try write(Data(), to: customRelease.appendingPathComponent("services/health-server/health_server/mac_admin.py"), mode: 0o600)
        let customPython = customRelease.appendingPathComponent(".venv/bin/python3")
        try fm.createDirectory(at: customPython.deletingLastPathComponent(), withIntermediateDirectories: true)
        try write(Data(), to: customPython, mode: 0o700)
        try fm.createSymbolicLink(atPath: customPersonal.appendingPathComponent("current").path, withDestinationPath: customRelease.path)

        let customRunner = BootstrapRunnerFixture(response: try output(setup: customSetup))
        let customController = LocalBootstrapController(runner: customRunner, environment: [:], home: root,
                                                        setupDirectory: customSetup, bundlePaths: [:], searchRoots: [])
        _ = try await customController.bootstrap(.newWarehouse(ownerName: "机主", relayOrigin: "https://relay.example", useFileKeys: true))
        let customCalls = await customRunner.calls
        XCTAssertEqual(customCalls.last?.executable.path, customPersonal.appendingPathComponent("current/.venv/bin/python3").path)
        XCTAssertEqual(customCalls.last?.environment["PYTHONPATH"], customPersonal.appendingPathComponent("current/services/health-server").path)

        let legacyRunner = BootstrapRunnerFixture(response: try output(setup: defaultSetup))
        let legacyController = LocalBootstrapController(runner: legacyRunner, environment: [:], home: root,
                                                        setupDirectory: defaultSetup, bundlePaths: [:], searchRoots: [])
        _ = try await legacyController.bootstrap(.newWarehouse(ownerName: "机主", relayOrigin: "https://relay.example", useFileKeys: true))
        let legacyCalls = await legacyRunner.calls
        XCTAssertEqual(legacyCalls.last?.executable.path, legacyPython.path)
        XCTAssertEqual(legacyCalls.last?.environment["PYTHONPATH"], legacyServer.path)
    }

    func testNewBootstrapAcceptsCredentialsInEnvironmentSetupDirectory() async throws {
        // The preview launcher exports the physical /private/tmp path.
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("oha-mac-ftue-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = root.appendingPathComponent("setup", isDirectory: true)
        try FileManager.default.createDirectory(at: setup, withIntermediateDirectories: true)
        let effectiveSetup = setup.standardizedFileURL
        let server = try makeServer(in: root)
        let python = root.appendingPathComponent("python3")
        try write(Data(), to: python, mode: 0o700)
        let origin = "http://127.0.0.1:18889"
        let runner = BootstrapRunnerFixture(response: try output(setup: effectiveSetup, origin: origin))
        let controller = LocalBootstrapController(runner: runner, environment: [
            "OHA_DESKTOP_CONFIG": setup.appendingPathComponent("desktop-read.json").path,
            "OHA_DESKTOP_ADMIN_CONFIG": setup.appendingPathComponent("desktop-admin.json").path,
            "OHA_BOOTSTRAP_PORT": "18889",
            "OHA_PYTHON_EXECUTABLE": python.path, "OHA_SERVER_PYTHONPATH": server.path
        ], home: root, bundlePaths: [:], searchRoots: [])

        XCTAssertEqual(controller.setupDirectory.path, effectiveSetup.path)
        let result = try await controller.bootstrap(
            .newWarehouse(ownerName: "机主", relayOrigin: "https://relay.example", useFileKeys: true))
        XCTAssertTrue(result.serviceStarted)
        XCTAssertEqual(result.desktopReadPath, effectiveSetup.appendingPathComponent("desktop-read.json").path)
        XCTAssertEqual(result.desktopAdminPath, effectiveSetup.appendingPathComponent("desktop-admin.json").path)
    }

    func testFamilyConfirmationCodeAcceptsWhitespaceAndHyphens() {
        XCTAssertEqual(FamilyPairingSession.displayConfirmationCode("842917"), "842 917")
        XCTAssertEqual(FamilyPairingSession.normalizedConfirmationCode("842917"), "842917")
        XCTAssertEqual(FamilyPairingSession.normalizedConfirmationCode("\t842 - 917\n"), "842917")
        XCTAssertEqual(FamilyPairingSession.normalizedConfirmationCode("842.917"), "842.917")
    }

    func testLaunchAgentBootstrapUsesConfiguredOrSelectedPort() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = root.appendingPathComponent("setup")
        let server = try makeServer(in: root)
        let python = root.appendingPathComponent("python3")
        try write(Data(), to: python, mode: 0o700)
        let mode = LocalBootstrapMode.newWarehouse(ownerName: "机主", relayOrigin: "https://relay.example", useFileKeys: true)
        for (port, override) in [(18889, nil as Int?), (18901, 18901)] {
            let origin = "http://127.0.0.1:\(port)"
            let runner = BootstrapRunnerFixture(response: try output(setup: setup, origin: origin))
            let controller = LocalBootstrapController(runner: runner, environment: [
                "OHA_BOOTSTRAP_PORT": "18889", "OHA_DEFAULT_FILE_KEYS": "1",
                "OHA_DEFAULT_RELAY_ORIGIN": " https://127.0.0.1:18890 ",
                "OHA_PYTHON_EXECUTABLE": python.path, "OHA_SERVER_PYTHONPATH": server.path
            ], home: root, setupDirectory: setup, bundlePaths: [:], searchRoots: [])
            XCTAssertEqual(controller.defaultPort, 18889)
            XCTAssertEqual(controller.defaultRelayOrigin, "https://127.0.0.1:18890")
            XCTAssertTrue(controller.defaultsToFileKeys)
            let result = try await controller.bootstrap(mode, port: override)
            XCTAssertEqual(result.origin, origin)
            let calls = await runner.calls
            let args = try XCTUnwrap(calls.last?.arguments)
            XCTAssertTrue(args.contains("--install-launchd"))
            let index = try XCTUnwrap(args.firstIndex(of: "--port"))
            XCTAssertEqual(args[index + 1], String(port))
        }
    }

    func testBootstrapRejectsPrivilegedPortsBeforeRunningPython() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = BootstrapRunnerFixture(response: Data())
        let mode = LocalBootstrapMode.newWarehouse(ownerName: "机主", relayOrigin: "https://relay.example", useFileKeys: true)
        for port in [80, 1023] {
            let controller = LocalBootstrapController(runner: runner, environment: ["OHA_BOOTSTRAP_PORT": String(port)],
                                                      home: root, setupDirectory: root, bundlePaths: [:], searchRoots: [])
            XCTAssertEqual(controller.defaultPort, 18789)
            do {
                _ = try await controller.bootstrap(mode, port: port)
                XCTFail("Accepted privileged port \(port)")
            } catch let error as LocalBootstrapError {
                XCTAssertEqual(error, .invalidPort)
                XCTAssertTrue(error.localizedDescription.contains("1024 至 65535"))
            }
        }
        let calls = await runner.calls
        XCTAssertTrue(calls.isEmpty)
        XCTAssertTrue(LocalBootstrapController.servicePorts.contains(1024))
        XCTAssertTrue(LocalBootstrapController.servicePorts.contains(65535))
    }

    func testIncompleteLaunchDoesNotLoadEitherDesktopCredential() throws {
        let setup = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: setup) }
        for (name, proto) in [("desktop-read.json", "oha-desktop-read-v2"), ("desktop-admin.json", "oha-desktop-admin-v1")] {
            let data = try JSONSerialization.data(withJSONObject: [
                "protocol": proto, "origin": loopback, "token": Fixtures.token,
                "token_id": "test", "issued_at": "2026-12-01T00:00:00Z"
            ])
            try write(data, to: setup.appendingPathComponent(name), mode: 0o600)
        }
        let journal = setup.appendingPathComponent("bootstrap-state.json")
        try write(Fixtures.data(#"{"launch_confirmed":false}"#), to: journal, mode: 0o600)
        XCTAssertThrowsError(try DesktopConfig.load(environment: [:], setupDirectory: setup)) {
            XCTAssertEqual($0 as? DesktopError, .configurationMissing)
        }
        XCTAssertThrowsError(try DesktopAdminConfig.load(environment: [:], setupDirectory: setup)) {
            XCTAssertEqual($0 as? DesktopAdminError, .configurationMissing)
        }
        let controller = LocalBootstrapController(environment: [:], setupDirectory: setup)
        XCTAssertTrue(controller.hasIncompleteSetup)

        try write(Fixtures.data(#"{"launch_confirmed":true}"#), to: journal, mode: 0o600)
        XCTAssertNoThrow(try DesktopConfig.load(environment: [:], setupDirectory: setup))
        XCTAssertNoThrow(try DesktopAdminConfig.load(environment: [:], setupDirectory: setup))
        XCTAssertFalse(controller.hasIncompleteSetup)
    }

    func testPendingUpgradeWithholdsCredentialsAfterReopenAndResumesWhenReady() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "oha-mac-upgrade-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let defaultSetup = DesktopLocalFile.defaultSetupDirectory(home: root)
        let source = root.appendingPathComponent("Original owner.json")
        let relay = root.appendingPathComponent("Original Relay.json")
        let progress = try JSONSerialization.data(withJSONObject: [
            "source_config": source.path, "relay_source_config": relay.path
        ])
        try writeCredentials(to: defaultSetup)
        for upgradeSetup in [defaultSetup, root.appendingPathComponent("Custom upgrade setup", isDirectory: true)] {
            try writeCredentials(to: upgradeSetup)
            let marker = upgradeSetup.appendingPathComponent(".upgrade-pending.json")
            try write(progress, to: marker, mode: 0o600)
            WorkspaceModel(setupDefaults: defaults, setupEnvironment: [:], setupHome: root)
                .rememberPendingSetupDirectory(upgradeSetup)

            let adminProbe = "/local/v2/pairings/mailboxes/00000000-0000-0000-0000-000000000000"
            let transport = FixtureTransport(responses: [
                "/local/v2/status": setupStatus(warehouse: warehouseId), "/local/v2/members": familyMembers,
                adminProbe: #"{"error":"not_found"}"#
            ], statusCodesByPath: [adminProbe: 404])
            let reopened = WorkspaceModel(clientProvider: {
                try DesktopClient(config: DesktopConfig.load(environment: [:], home: root, setupDirectory: defaultSetup),
                                  transport: transport)
            }, adminClientProvider: {
                try DesktopAdminClient(config: DesktopAdminConfig.load(environment: [:], home: root, setupDirectory: upgradeSetup),
                                       transport: transport)
            }, setupDefaults: defaults, setupEnvironment: [:], setupHome: root)

            for _ in 0..<2 { await reopened.refresh() }
            XCTAssertEqual(reopened.phase, .unconfiguredFirstRun)
            XCTAssertTrue(reopened.canOpenSetupWizardFromRecovery)
            XCTAssertFalse(reopened.canManageFamily)
            XCTAssertEqual(reopened.wizardInitialMode, .upgrade)
            XCTAssertEqual(reopened.wizardBootstrapController.upgradeResume?.sourceConfig, source.path)
            XCTAssertEqual(reopened.wizardBootstrapController.upgradeResume?.relaySourceConfig, relay.path)
            XCTAssertThrowsError(try DesktopConfig.load(environment: [:], setupDirectory: upgradeSetup))
            XCTAssertThrowsError(try DesktopAdminConfig.load(environment: [:], setupDirectory: upgradeSetup))
            let blocked = await transport.requests
            XCTAssertTrue(blocked.isEmpty)

            try FileManager.default.removeItem(at: marker)
            let result = try WireJSON.decode(LocalBootstrapResult.self, from: output(setup: upgradeSetup))
            guard case .complete = await reopened.finishSetup(result, setupDirectory: upgradeSetup) else {
                return XCTFail("Verified upgrade should reopen the workbench")
            }
            XCTAssertEqual(reopened.phase, .ready(hasIngestedData: false))
            XCTAssertTrue(reopened.canManageFamily)
            XCTAssertFalse(reopened.canOpenSetupWizardFromRecovery)
            let requests = await transport.requests
            XCTAssertEqual(requests.map { $0.url?.path }, ["/local/v2/status", "/local/v2/members", adminProbe])
            XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer \(Fixtures.token)" })
        }
    }

    func testCLICrossDirectoryUpgradeRecoversAndRoutesBothClientsWithoutSavedPreference() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "oha-mac-cli-upgrade-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = DesktopLocalFile.defaultSetupDirectory(home: root)
        let target = root.appendingPathComponent("CLI destination", isDirectory: true)
        let source = root.appendingPathComponent("Original owner.json")
        let targetOrigin = "http://127.0.0.1:18907"
        let targetToken = Data(repeating: 17, count: 32).base64EncodedString().replacingOccurrences(of: "=", with: "")
        try writeCredentials(to: original)
        try writeCredentials(to: target, origin: targetOrigin, token: targetToken)
        let progress = try JSONSerialization.data(withJSONObject: ["source_config": source.path, "target_setup_dir": target.path])
        let oldMarker = original.appendingPathComponent(".upgrade-pending.json")
        let newMarker = target.appendingPathComponent(".upgrade-pending.json")
        try write(progress, to: oldMarker, mode: 0o600)
        try write(progress, to: newMarker, mode: 0o600)

        let adminProbe = "/local/v2/pairings/mailboxes/00000000-0000-0000-0000-000000000000"
        let transport = FixtureTransport(responses: [
            "/local/v2/status": setupStatus(warehouse: warehouseId), "/local/v2/members": familyMembers,
            adminProbe: #"{"error":"not_found"}"#
        ], statusCodesByPath: [adminProbe: 404])
        let reopened = WorkspaceModel(clientProvider: {
            let config = try DesktopConfig.load(environment: [:], home: root, setupDirectory: original)
            return DesktopClient(config: config, transport: transport)
        }, adminClientProvider: {
            let config = try DesktopAdminConfig.load(environment: [:], home: root, setupDirectory: original)
            return DesktopAdminClient(config: config, transport: transport)
        }, setupDefaults: defaults, setupEnvironment: [:], setupHome: root)

        await reopened.refresh()
        XCTAssertEqual(reopened.phase, .unconfiguredFirstRun)
        XCTAssertTrue(reopened.canOpenSetupWizardFromRecovery)
        XCTAssertEqual(reopened.wizardInitialMode, .upgrade)
        XCTAssertEqual(reopened.wizardBootstrapController.upgradeResume?.sourceConfig, source.path)
        XCTAssertEqual(reopened.wizardBootstrapController.upgradeResume?.targetSetupDirectory?.path, target.path)
        let oldEnvironment = ["OHA_DESKTOP_CONFIG": original.appendingPathComponent("desktop-read.json").path]
        let recovery = LocalBootstrapController(environment: oldEnvironment, home: root, defaults: defaults, setupDirectory: target)
        XCTAssertEqual(recovery.setupDirectory.path, target.path)
        let before = await transport.requests
        XCTAssertTrue(before.isEmpty)

        let pointer = original.appendingPathComponent(".setup-redirect.json")
        let oldRead = original.appendingPathComponent("desktop-read.json")
        let pointerData = try JSONSerialization.data(withJSONObject: [
            "target_setup_dir": target.path, "read_credential_files": [oldRead.lastPathComponent: try credentialDigest(oldRead)]
        ])
        try write(pointerData, to: pointer, mode: 0o600)
        try FileManager.default.removeItem(at: newMarker)
        await reopened.refresh()
        let during = await transport.requests
        XCTAssertTrue(during.isEmpty)
        try FileManager.default.removeItem(at: oldMarker)

        // Failed redirect validation must not fall back to the old credentials.
        try write(pointerData, to: pointer, mode: 0o644)
        XCTAssertThrowsError(try DesktopConfig.load(environment: oldEnvironment, home: root, defaults: defaults))
        XCTAssertThrowsError(try DesktopAdminConfig.load(environment: oldEnvironment, home: root, defaults: defaults))
        try write(pointerData, to: pointer, mode: 0o600)

        await reopened.refresh()
        XCTAssertEqual(reopened.phase, .ready(hasIngestedData: false))
        XCTAssertTrue(reopened.canManageFamily)
        XCTAssertEqual(reopened.bootstrapController().setupDirectory.path, target.path)
        try await reopened.managementClient().checkLocalAuthorization()
        let requests = await transport.requests
        XCTAssertEqual(requests.map { $0.url?.path }, ["/local/v2/status", "/local/v2/members", adminProbe])
        XCTAssertTrue(requests.allSatisfy {
            $0.url?.port == 18907 && $0.value(forHTTPHeaderField: "Authorization") == "Bearer \(targetToken)"
        })
        XCTAssertNil(defaults.string(forKey: DesktopLocalFile.pendingSetupDirectoryKey))
        XCTAssertNil(defaults.string(forKey: DesktopLocalFile.customSetupDirectoryKey))
    }

    func testReadRedirectPreservesExplicitAdminOverrides() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "oha-mac-admin-override-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = DesktopLocalFile.defaultSetupDirectory(home: root)
        let target = root.appendingPathComponent("Migrated setup", isDirectory: true)
        let foreign = root.appendingPathComponent("Independent setup", isDirectory: true)
        let newOrigin = "http://127.0.0.1:18907"
        try writeCredentials(to: original)
        try writeCredentials(to: target, origin: newOrigin)
        try writeCredentials(to: foreign, origin: "http://127.0.0.1:18908")

        let originalAdmin = original.appendingPathComponent("desktop-admin.json")
        let originalRead = original.appendingPathComponent("desktop-read.json")
        let pointer = try JSONSerialization.data(withJSONObject: [
            "target_setup_dir": target.path,
            "read_credential_files": [originalRead.lastPathComponent: try credentialDigest(originalRead)],
            "admin_credential_files": [originalAdmin.lastPathComponent: try credentialDigest(originalAdmin)]
        ])
        try write(pointer, to: original.appendingPathComponent(".setup-redirect.json"), mode: 0o600)
        XCTAssertEqual(try DesktopConfig.load(environment: [:], home: root, defaults: defaults).origin.absoluteString, newOrigin)
        XCTAssertEqual(try DesktopAdminConfig.load(environment: [:], home: root, defaults: defaults).origin.absoluteString, newOrigin)
        XCTAssertEqual(try DesktopAdminConfig.load(environment: ["OHA_DESKTOP_ADMIN_CONFIG": originalAdmin.path],
                                                  home: root, defaults: defaults).origin.absoluteString, newOrigin)
        let unlistedAdmin = original.appendingPathComponent("old-admin.json")
        try write(Data(contentsOf: originalAdmin), to: unlistedAdmin, mode: 0o600)
        XCTAssertEqual(try DesktopAdminConfig.load(environment: ["OHA_DESKTOP_ADMIN_CONFIG": unlistedAdmin.path],
                                                   home: root, defaults: defaults).origin.absoluteString, loopback)
        let unlistedRead = original.appendingPathComponent("old-read.json")
        try write(Data(contentsOf: originalRead), to: unlistedRead, mode: 0o600)
        XCTAssertEqual(try DesktopConfig.load(environment: ["OHA_DESKTOP_CONFIG": unlistedRead.path],
                                              home: root, defaults: defaults).origin.absoluteString, loopback)

        for directory in [original, foreign] {
            let disabled = ["OHA_DESKTOP_ADMIN_CONFIG": directory.appendingPathComponent("disabled.json").path]
            XCTAssertThrowsError(try DesktopAdminConfig.load(environment: disabled, home: root, defaults: defaults)) {
                XCTAssertEqual($0 as? DesktopAdminError, .configurationMissing)
            }
        }

        let independent = ["OHA_DESKTOP_ADMIN_CONFIG": foreign.appendingPathComponent("desktop-admin.json").path]
        XCTAssertEqual(try DesktopAdminConfig.load(environment: independent, home: root, defaults: defaults).origin.port, 18908)
        let transport = FixtureTransport(responses: [
            "/local/v2/status": setupStatus(warehouse: warehouseId), "/local/v2/members": familyMembers
        ])
        let readConfig = try DesktopConfig.load(environment: independent, home: root, defaults: defaults)
        let model = WorkspaceModel(clientProvider: {
            DesktopClient(config: readConfig, transport: transport)
        }, setupDefaults: defaults, setupEnvironment: independent, setupHome: root)
        await model.refresh()
        XCTAssertEqual(model.phase, .ready(hasIngestedData: false))
        XCTAssertFalse(model.canManageFamily)
        XCTAssertEqual(model.adminConfigurationError, .originMismatch)

        try write(Fixtures.data("{}"), to: originalAdmin, mode: 0o600)
        XCTAssertThrowsError(try DesktopAdminConfig.load(environment: ["OHA_DESKTOP_ADMIN_CONFIG": originalAdmin.path],
                                                        home: root, defaults: defaults)) {
            XCTAssertEqual($0 as? DesktopAdminError, .configurationInvalid)
        }
        try write(Data(contentsOf: originalRead) + Data("\n".utf8), to: originalRead, mode: 0o600)
        XCTAssertEqual(try DesktopConfig.load(environment: [:], home: root, defaults: defaults).origin.absoluteString, loopback)
    }

    func testUpgradeKeepsLegacySourcesAndUsesSelectedPythonAndSource() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = root.appendingPathComponent("setup")
        let legacy = root.appendingPathComponent("mac_owner.json")
        let relay = root.appendingPathComponent("old Relay.json")
        try write(Fixtures.data("{}"), to: legacy, mode: 0o600)
        try write(Fixtures.data("{}"), to: relay, mode: 0o600)
        let server = try makeServer(in: root)
        let python = root.appendingPathComponent("chosen python3")
        try write(Data(), to: python, mode: 0o700)
        let relayConfig = setup.appendingPathComponent("relay-family-config.json")
        let runner = BootstrapRunnerFixture(response: try output(setup: setup, relay: relayConfig))
        let controller = LocalBootstrapController(runner: runner,
            environment: [
                "OHA_DESKTOP_CONFIG": setup.appendingPathComponent("desktop-read.json").path,
                "OHA_DESKTOP_ADMIN_CONFIG": setup.appendingPathComponent("desktop-admin.json").path,
                "OHA_PYTHON_EXECUTABLE": "/unused/python3", "OHA_SERVER_PYTHONPATH": "/unused/server"
            ], home: root, bundlePaths: [:], searchRoots: [])
        var overrides = BootstrapPathOverrides()
        overrides.server = server
        overrides.python = python
        _ = try await controller.bootstrap(.upgrade(source: legacy, relaySource: relay), overrides: overrides)

        let calls = await runner.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls[1].executable, python)
        XCTAssertEqual(calls[1].arguments, ["-m", "health_server.mac_admin", "bootstrap-upgrade",
            "--source-config", legacy.path, "--relay-source-config", relay.path,
            "--setup-dir", setup.path, "--install-launchd", "--python-executable", python.path, "--server-pythonpath", server.path])
        XCTAssertEqual(try Data(contentsOf: legacy), Fixtures.data("{}"))
        XCTAssertEqual(try Data(contentsOf: relay), Fixtures.data("{}"))
    }

    func testSignedBridgeSelectionAndUpgradePublicBindingsExport() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = root.appendingPathComponent("OpenHealthAgentPersonal/setup")
        let server = try makeServer(in: root)
        let python = root.appendingPathComponent("python3")
        let ownerApp = root.appendingPathComponent("Owner.app")
        let helper = ownerApp.appendingPathComponent("Contents/MacOS/MacKeychainBridge")
        try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: setup, withIntermediateDirectories: true)
        try write(Data(), to: helper, mode: 0o700)
        try write(Data(), to: python, mode: 0o700)
        let publicURL = setup.appendingPathComponent("relay-family-public-bindings.json")
        let runner = BootstrapRunnerFixture(response: try output(setup: setup, bindings: publicURL))
        let controller = LocalBootstrapController(runner: runner,
            environment: ["OHA_PYTHON_EXECUTABLE": python.path, "OHA_SERVER_PYTHONPATH": server.path],
            home: root, bundlePaths: ["OHAKeychainHelperPath": ownerApp.path], searchRoots: [])
        let legacy = root.appendingPathComponent("mac_owner.json")
        try write(Fixtures.data("{}"), to: legacy, mode: 0o600)
        let result = try await controller.bootstrap(.upgrade(source: legacy, relaySource: nil))
        XCTAssertNil(result.relayConfigPath)
        XCTAssertNil(controller.relaySetupExport)
        try write(Fixtures.data(#"{"warehouse_id":"fixture"}"#), to: publicURL, mode: 0o600)
        XCTAssertEqual(try controller.relayExport(result, publicBindings: true), #"{"warehouse_id":"fixture"}"#)
        let reopened = LocalBootstrapController(environment: [:], home: root, defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        XCTAssertEqual(reopened.relaySetupExport, .publicBindings)
        XCTAssertEqual(try reopened.relayExport(publicBindings: true), #"{"warehouse_id":"fixture"}"#)
        try write(Fixtures.data("{}"), to: reopened.relayConfigURL, mode: 0o600)
        XCTAssertEqual(reopened.relaySetupExport, .fullConfig)

        _ = try await controller.bootstrap(.newWarehouse(ownerName: "机主", relayOrigin: "https://relay.example", useFileKeys: false))
        let calls = await runner.calls
        XCTAssertEqual(calls[2].executable.path, "/usr/bin/codesign")
        XCTAssertEqual(calls[2].arguments, ["--verify", "--strict", helper.path])
        XCTAssertTrue(calls[4].arguments.contains(helper.path))
        XCTAssertFalse(calls[4].arguments.contains("--key-provider"))
    }

    func testFoundationRunnerCapturesDirectProcessOutput() async throws {
        let text = "空 格 ; $(literal)"
        let result = try await FoundationBootstrapProcessRunner().run(
            executable: URL(fileURLWithPath: "/usr/bin/printf"), arguments: ["%s", text], environment: [:])
        XCTAssertEqual(result.exitStatus, 0)
        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), text)
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("oha-mac-ftue-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func makeServer(in root: URL) throws -> URL {
        let server = root.appendingPathComponent("health-server")
        let module = server.appendingPathComponent("health_server")
        try FileManager.default.createDirectory(at: module, withIntermediateDirectories: true)
        try write(Data(), to: module.appendingPathComponent("mac_admin.py"), mode: 0o600)
        return server
    }

    private func write(_ data: Data, to url: URL, mode: Int) throws {
        try data.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    private var familyMembers: String {
        """
        {"items":[{"member_id":"\(warehouseId)","slug":"owner","display_name":"机主","role":"owner",
        "is_primary":true,"device_count":0,"last_ingested_at":null,"agent_token_count":0,"webhook_status":"disabled"}]}
        """
    }

    private func setupStatus(warehouse: String) -> String {
        Fixtures.status.replacingOccurrences(of: "{", with: "{\"warehouse_id\":\"\(warehouse)\",", options: .anchored)
    }

    private func makeSetupModel(defaults: UserDefaults, home: URL, members: String? = nil,
                                status: String? = nil, offline: Bool = false,
                                missingAdmin: Bool = false, adminStatus: Int = 404) throws -> WorkspaceModel {
        let adminProbe = "/local/v2/pairings/mailboxes/00000000-0000-0000-0000-000000000000"
        var responses = ["/local/v2/status": status ?? setupStatus(warehouse: warehouseId), "/local/v2/overview": Fixtures.overview,
                         adminProbe: #"{"error":"not_found"}"#]
        responses["/local/v2/members"] = members
        let transport = FixtureTransport(responses: responses, failure: offline, statusCodesByPath: [adminProbe: adminStatus])
        let read = try DesktopConfig(protocolName: "oha-desktop-read-v2", origin: loopback, token: Fixtures.token)
        let admin = try DesktopAdminConfig(protocolName: "oha-desktop-admin-v1", origin: loopback, token: Fixtures.token)
        return WorkspaceModel(clientProvider: { DesktopClient(config: read, transport: transport) },
                              adminClientProvider: {
                                  if missingAdmin { throw DesktopAdminError.configurationMissing }
                                  return DesktopAdminClient(config: admin, transport: transport)
                              }, setupDefaults: defaults, setupEnvironment: [:], setupHome: home)
    }

    private func writeCredentials(to setup: URL, origin: String? = nil, token: String? = nil) throws {
        try FileManager.default.createDirectory(at: setup, withIntermediateDirectories: true)
        for (filename, protocolName) in [("desktop-read.json", "oha-desktop-read-v2"), ("desktop-admin.json", "oha-desktop-admin-v1")] {
            let data = try JSONSerialization.data(withJSONObject: [
                "protocol": protocolName, "origin": origin ?? loopback, "token": token ?? Fixtures.token,
                "token_id": "test", "issued_at": "2026-12-01T00:00:00Z"
            ])
            try write(data, to: setup.appendingPathComponent(filename), mode: 0o600)
        }
    }

    private func credentialDigest(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    private func output(setup: URL, relay: URL? = nil, bindings: URL? = nil, serviceStarted: Bool = true,
                        origin: String? = nil) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "config_path": setup.appendingPathComponent("mac-owner.json").path,
            "desktop_read_path": setup.appendingPathComponent("desktop-read.json").path,
            "desktop_admin_path": setup.appendingPathComponent("desktop-admin.json").path,
            "warehouse_id": warehouseId, "origin": origin ?? loopback, "service_started": serviceStarted,
            "relay_config_path": relay?.path as Any? ?? NSNull(),
            "relay_public_bindings_path": bindings?.path as Any? ?? NSNull()
        ])
    }
}
