import XCTest
import CryptoKit

// Only the isolated acceptance app is used. No fixture launch arguments or app-container injection.
extension HealthBridgeUITests {
    func testRM5NativePreparation() throws { try runRM5Native(physical: false) }

    func testRM5PhysicalHTTPSCore() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Physical iPhone HTTPS evidence only")
        #else
        try runRM5Native(physical: true)
        #endif
    }

    func relayCount(_ identifier: String, in app: XCUIApplication) -> Int {
        let element = app.staticTexts[identifier]
        XCTAssertTrue(element.waitForExistence(timeout: 5))
        let count = Int(element.label.split(separator: "：").last.map(String.init) ?? "")
        XCTAssertNotNil(count, "Missing relay queue count")
        return count ?? -1
    }

    private func runRM5Native(physical: Bool) throws {
        let env = ProcessInfo.processInfo.environment
        guard env["RM5_NATIVE_MODE"] == (physical ? "physical" : "prepare") else {
            throw XCTSkip("Use scripts/rm5_iphone_core.py with an isolated synthetic build")
        }
        let session = try RM5NativeSession(environment: env, physical: physical)
        let resultPrepare = env["RM5_RESULT_PREPARE"] == "1"
        guard !physical || !resultPrepare else { throw NSError(domain: "RM5", code: 7) }
        let app = XCUIApplication(bundleIdentifier: "local.openhealthagent.rm4synthetic.HealthBridge")
        if physical { app.launchEnvironment["RM5_QUEUE_OBSERVATION"] = env["RM5_NATIVE_SESSION"] }
        app.launchEnvironment["RM5_BUILD_OBSERVATION"] = env["RM5_NATIVE_SESSION"]
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        // Refuse an occupied scope; never delete another run's pairing or queue to make a test pass.
        let start = app.buttons["start-synthetic-relay"]
        guard start.waitForExistence(timeout: 10) else {
            throw NSError(domain: "RM5", code: 5, userInfo: [NSLocalizedDescriptionKey: "Expected a clean isolated acceptance app"])
        }
        try session.recordBuildObservation(start.value as? String)
        start.tap()
        let offer = app.textFields["relay-offer"]
        XCTAssertTrue(offer.waitForExistence(timeout: 5))
        XCTAssertEqual(offer.value as? String, "粘贴规范 JSON", "Existing draft must be reviewed before running")
        addTeardownBlock {
            defer { session.clearCommands() }
            guard session.ownsDraft else { return }
            let wasPaired = app.buttons["tab-settings"].exists
            if wasPaired {
                app.buttons["tab-settings"].tap()
            } else {
                app.terminate()
                app.launch()
                let management = app.buttons["onboarding-data-management"]
                XCTAssertTrue(management.waitForExistence(timeout: 8))
                management.tap()
            }
            self.confirmDeletion(in: app)
            let clean = self.waitForRM5Removal(in: app, wasPaired: wasPaired)
            if clean && app.buttons["完成"].exists { app.buttons["完成"].tap() }
            try session.record("cleanup", fields: ["status": clean ? "PASS" : "FAIL"])
            XCTAssertTrue(clean, "Synthetic scope removal did not finish")
            app.terminate()
        }
        offer.tap()
        offer.typeText(session.offer)
        let preview = app.buttons["查看配对指纹"]
        reveal(preview, in: app)
        preview.tap()
        let fingerprint = app.staticTexts["Mac 配对指纹：\(session.fingerprint)"]
        XCTAssertTrue(fingerprint.waitForExistence(timeout: 5))
        let verified = app.switches["已在 Mac 核对以上指纹"]
        reveal(verified, in: app)
        verified.tap()
        let prepare = app.buttons["准备本机身份"]
        reveal(prepare, in: app)
        session.ownsDraft = true // Native preparation may create a key before its UI response arrives.
        prepare.tap()
        let enrollmentProtocol = resultPrepare ? "oha-relay-device-enrollment-v2" : "oha-relay-device-enrollment-v1"
        let enrollment = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", enrollmentProtocol)).firstMatch
        XCTAssertTrue(enrollment.waitForExistence(timeout: 8))
        let object = try JSONSerialization.jsonObject(with: Data(enrollment.label.utf8)) as! [String: Any]
        if resultPrepare {
            let recipient = try XCTUnwrap(object["result_recipient_public"] as? String)
            let keyID = try XCTUnwrap(object["result_recipient_key_id"] as? String)
            XCTAssertEqual(recipient.count, 43)
            XCTAssertEqual(UUID(uuidString: keyID)?.uuidString.lowercased(), keyID)
            XCTAssertNotEqual(recipient, object["device_public"] as? String)
        }
        try session.record("prepared", fields: ["enrollment": object, "fingerprint": session.fingerprint])

        if physical { _ = try session.command("activate") } // Public registration-ready signal only.
        let registered = app.switches["已完成 Mac 与中转服务的身份登记"]
        reveal(registered, in: app)
        if registered.value as? String != "1" {
            registered.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        }
        XCTAssertEqual(registered.value as? String, "1", "Registration acknowledgement must be on")
        let field = app.secureTextFields.firstMatch
        reveal(field, in: app)
        field.tap()
        let save = app.buttons["save-pairing-button"]
        guard !save.isEnabled else { throw NSError(domain: "RM5", code: 3) }
        if physical {
            try session.record("awaiting_credential")
            // The user enters the one-time key directly in the native SecureField.
            // XCTest never reads, types, transports or copies the credential.
            _ = try session.command("submit") // Sent only after the user confirms entry is complete.
        } else {
            field.typeText("RM5_PUBLIC_INPUT_SENTINEL_01234567890123456789")
        }
        // Manual interaction can renew the public upload IDs. Never submit a key
        // against a registration different from the one the host verified.
        func verifyRegistration() throws {
            let current = enrollment.exists ? (try? JSONSerialization.jsonObject(with: Data(enrollment.label.utf8)) as? [String: Any]) : nil
            let unchanged = current.map { NSDictionary(dictionary: $0).isEqual(to: object) } ?? false
            let acknowledged = registered.exists && registered.value as? String == "1"
            guard unchanged && acknowledged else {
                try session.record("submission_blocked", fields: ["registration_unchanged": unchanged,
                    "registration_acknowledged": acknowledged, "secure_field_enabled": field.exists && field.isEnabled,
                    "save_enabled": save.exists && save.isEnabled])
                throw NSError(domain: "RM5", code: 4, userInfo: [NSLocalizedDescriptionKey: "Public registration changed or acknowledgement is off"])
            }
        }
        try verifyRegistration()
        let ready = NSPredicate(format: "exists == true AND enabled == true AND hittable == true")
        let saveReady = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: ready, object: save)], timeout: 10) == .completed
        try verifyRegistration() // Recheck even when the bounded wait times out.
        guard saveReady else {
            try session.record("submission_blocked", fields: ["registration_unchanged": true,
                "registration_acknowledged": true, "secure_field_enabled": field.exists && field.isEnabled,
                "save_enabled": save.exists && save.isEnabled, "save_hittable": save.exists && save.isHittable])
            throw NSError(domain: "RM5", code: 5, userInfo: [NSLocalizedDescriptionKey: "Native save control is not ready"])
        }
        try session.record("credential_input", fields: ["status": "PASS"])
        if !physical {
            try session.record("preparation_complete", fields: ["network_activation": false])
            return
        }
        try session.record("https_started")
        save.tap()
        XCTAssertTrue(app.buttons["tab-sync"].waitForExistence(timeout: 20), "Pairing activation did not succeed")
        app.buttons["tab-sync"].tap()
        let resume = app.buttons["resume-sync-button"]
        if resume.exists { resume.tap() } // Explicit normal user action; deletion may preserve pause.
        let sync = app.buttons["manual-sync-button"]
        XCTAssertTrue(sync.waitForExistence(timeout: 5))
        XCTAssertTrue(sync.isEnabled)
        sync.tap()
        let title = app.staticTexts["sync-result-title"]
        let queued = app.staticTexts["relay-pending-count"]
        let hasQueued = NSPredicate { _, _ in
            queued.exists && Int(queued.label.split(separator: "：").last.map(String.init) ?? "").map { $0 > 0 } == true
        }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: hasQueued, object: queued)], timeout: 20), .completed)
        let queuedCount = relayCount("relay-pending-count", in: app)
        XCTAssertEqual(relayCount("relay-awaiting-count", in: app), 0)
        XCTAssertEqual(relayCount("relay-attention-count", in: app), 0)
        capture("RM5-待上传-真实队列", app)
        try session.record("queued_observed", fields: ["pending": queuedCount, "awaiting": 0,
            "attention": 0, "title": title.label])
        // Host reads actual Outbox, arms this A1 wait, then signals the isolated App to upload.
        _ = try session.command("upload")
        let a1 = NSPredicate(format: "label == %@", "云端已收件，等待 Mac")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: a1, object: title)], timeout: 60), .completed)
        let pending = relayCount("relay-pending-count", in: app) + relayCount("relay-awaiting-count", in: app) + relayCount("relay-attention-count", in: app)
        XCTAssertEqual(pending, queuedCount, "A1 must retain every queued batch")
        XCTAssertGreaterThan(relayCount("relay-awaiting-count", in: app), 0)
        XCTAssertGreaterThan(pending, 0, "A1 must retain the phone's unconfirmed batches")
        capture("RM5-A1-保留批次", app)
        try session.record("a1_retained", fields: ["pending": pending, "title": title.label])
        // Host starts normal Mac ingest/worker only after observing A1. This command is not evidence of either.
        _ = try session.command("observe_a2")
        let a2 = NSPredicate(format: "label == %@", "Mac 已入库")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: a2, object: title)], timeout: 90), .completed)
        for identifier in ["relay-pending-count", "relay-awaiting-count", "relay-attention-count"] {
            XCTAssertEqual(relayCount(identifier, in: app), 0)
        }
        XCTAssertTrue(app.staticTexts["分析更新时间：暂不可用"].exists)
        XCTAssertFalse(app.buttons["查看处理结果"].exists)
        capture("RM5-A2-批次释放", app)
        try session.record("a2_released", fields: ["pending": 0, "title": title.label])
        _ = try session.command("finish") // Let the host collect matching backend evidence before deletion.
        try session.record("phone_complete")
    }
}

private final class RM5NativeSession {
    var ownsDraft = false
    let offer: String
    let fingerprint: String
    private let session: String
    private let expectedBuildID: String
    private let directory: URL
    private var report: [String: Any]

    init(environment: [String: String], physical: Bool) throws {
        guard let id = environment["RM5_NATIVE_SESSION"], UUID(uuidString: id) != nil,
              let build = environment["RM5_EXPECTED_BUILD_ID"], UUID(uuidString: build)?.uuidString.lowercased() == build,
              let offer = environment["RM5_NATIVE_OFFER"],
              let fingerprint = environment["RM5_NATIVE_FINGERPRINT"],
              SHA256.hash(data: Data(offer.utf8)).map({ String(format: "%02x", $0) }).joined() == fingerprint else {
            throw NSError(domain: "RM5", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid public session input"])
        }
        self.session = id
        self.expectedBuildID = build
        self.offer = offer
        self.fingerprint = fingerprint
        directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        report = ["session": id, "mode": physical ? "physical" : "prepare", "events": [[String: Any]](),
                  "consumed_commands": [String]()]
        try record("started")
    }

    func recordBuildObservation(_ value: String?) throws {
        let fields = value?.split(separator: ":", omittingEmptySubsequences: false)
        guard let fields, fields.count == 2, String(fields[0]) == expectedBuildID, String(fields[1]) == session else {
            throw NSError(domain: "RM5", code: 6, userInfo: [NSLocalizedDescriptionKey: "Running App does not match the build and session"])
        }
        report["build_id"] = String(fields[0])
        try record("build_observed")
    }

    func record(_ stage: String, fields: [String: Any] = [:]) throws {
        var events = report["events"] as! [[String: Any]]
        events.append(fields.merging(["stage": stage]) { _, new in new })
        report["events"] = events
        let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
        try data.write(to: directory.appendingPathComponent("rm5-\(session)-status.json"), options: [.atomic, .completeFileProtection])
        print("RM5_NATIVE_STAGE \(stage)") // Never print credentials, enrollment JSON or health payloads.
    }

    func clearCommands() {
        for command in ["activate", "submit", "upload", "observe_a2", "finish", "abort"] {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("rm5-\(session)-\(command).json"))
        }
    }

    func command(_ expected: String) throws -> [String: Any] {
        let file = directory.appendingPathComponent("rm5-\(session)-\(expected).json")
        let abort = directory.appendingPathComponent("rm5-\(session)-abort.json")
        let deadline = Date().addingTimeInterval(600)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: abort.path) { break }
            if let data = try? Data(contentsOf: file) {
                if let value = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    guard value["session"] as? String == session, value["command"] as? String == expected else { break }
                    var consumed = report["consumed_commands"] as! [String]
                    guard !consumed.contains(expected) else { break }
                    consumed.append(expected)
                    report["consumed_commands"] = consumed
                    // Acknowledge before unlink: devicectl may still be closing
                    // its transfer when the runner consumes the complete JSON.
                    let status = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
                    try status.write(to: directory.appendingPathComponent("rm5-\(session)-status.json"),
                                     options: [.atomic, .completeFileProtection])
                    try FileManager.default.removeItem(at: file)
                    return value
                }
            }
            Thread.sleep(forTimeInterval: 1)
        }
        try record("aborted", fields: ["waiting_for": expected])
        throw NSError(domain: "RM5", code: 2, userInfo: [NSLocalizedDescriptionKey: "Native acceptance aborted or command timed out"])
    }
}
