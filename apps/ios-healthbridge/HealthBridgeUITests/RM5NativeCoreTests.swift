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

    func testRM5PhysicalResults() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Physical iPhone HTTPS result evidence only")
        #else
        try runRM5Native(physical: true, results: true)
        #endif
    }

    func testRM5ResultCompletionTimeChecksMinuteAcrossDisplaySeparators() throws {
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-14T15:07:49Z"))
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))
        for label in ["2026/11/14, 23:07", "2026/11/14 23:07"] {
            XCTAssertTrue(resultCompletionTimeMatches("Mac 处理完成时间：" + label, completion: date, zone: zone))
        }
        for label in ["2026/11/14 23:08", "2026/11/14 15:07", "2026/11/15 23:07", "2026/11/14 23:07:49"] {
            XCTAssertFalse(resultCompletionTimeMatches("Mac 处理完成时间：" + label, completion: date, zone: zone))
        }
    }

    func testRM5RailwayUSBMatchesOnlyTheApprovedGeneratedOrigin() throws {
        let approved = "https://oha-acceptance.up.railway.app"
        func offer(_ origin: String, protocolName: String = "oha-relay-pairing-v2") throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: ["protocol": protocolName, "origin": origin]),
                   as: UTF8.self)
        }
        XCTAssertTrue(railwayUSBOfferMatches(try offer(approved), expectedOrigin: approved))
        XCTAssertFalse(railwayUSBOfferMatches(try offer(approved), expectedOrigin: nil))
        XCTAssertFalse(railwayUSBOfferMatches(try offer(approved), expectedOrigin: "https://other.up.railway.app"))
        XCTAssertFalse(railwayUSBOfferMatches(try offer(approved, protocolName: "oha-relay-pairing-v1"),
                                             expectedOrigin: approved))
        for origin in [approved + "/", approved + ":443", approved + ".example", approved + "\n",
                       "https://fake.oha-acceptance.up.railway.app", "https://oha-acceptance.local:18443"] {
            XCTAssertFalse(railwayUSBOfferMatches(try offer(origin), expectedOrigin: origin))
        }
    }

    private func railwayUSBOfferMatches(_ offer: String, expectedOrigin: String?) -> Bool {
        guard let expectedOrigin,
              expectedOrigin.range(of: #"\Ahttps://[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.up\.railway\.app\z"#,
                                   options: .regularExpression) != nil,
              let object = (try? JSONSerialization.jsonObject(with: Data(offer.utf8))) as? [String: Any] else {
            return false
        }
        return object["protocol"] as? String == "oha-relay-pairing-v2" && object["origin"] as? String == expectedOrigin
    }

    private func resultCompletionTimeMatches(_ label: String, completion: Date, zone: TimeZone) -> Bool {
        let prefix = "Mac 处理完成时间："
        guard label.hasPrefix(prefix) else { return false }
        let displayed = label.dropFirst(prefix.count)
        guard displayed.range(of: #"^[0-9]{4}/[0-9]{1,2}/[0-9]{1,2}[,，]?\s+[0-9]{1,2}:[0-9]{2}$"#,
                              options: .regularExpression) != nil else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let expected = calendar.dateComponents([.year,.month,.day,.hour,.minute], from: completion)
        return displayed.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) } ==
            [expected.year, expected.month, expected.day, expected.hour, expected.minute].compactMap { $0 }
    }

    func relayCount(_ identifier: String, in app: XCUIApplication) -> Int {
        let element = app.staticTexts[identifier]
        XCTAssertTrue(element.waitForExistence(timeout: 5))
        let count = Int(element.label.split(separator: "：").last.map(String.init) ?? "")
        XCTAssertNotNil(count, "Missing relay queue count")
        return count ?? -1
    }

    private func runRM5Native(physical: Bool, results: Bool = false) throws {
        let env = ProcessInfo.processInfo.environment
        let mode = results ? "physical-results" : (physical ? "physical" : "prepare")
        guard env["RM5_NATIVE_MODE"] == mode else {
            throw XCTSkip("Use scripts/rm5_iphone_core.py with an isolated synthetic build")
        }
        let session = try RM5NativeSession(environment: env, mode: mode)
        let resultPrepare = env["RM5_RESULT_PREPARE"] == "1"
        guard !physical || !resultPrepare else { throw NSError(domain: "RM5", code: 7) }
        let app = XCUIApplication(bundleIdentifier: "local.openhealthagent.rm4synthetic.HealthBridge")
        let usbMode = env["RM5_USB_CREDENTIAL"]
        if let usbMode {
            let railway = usbMode == "railway" && physical && results && env["RM5_ACCEPTANCE_LAN"] == nil
                && railwayUSBOfferMatches(session.offer, expectedOrigin: env["RM5_USB_EXPECTED_RAILWAY_ORIGIN"])
            guard railway || (usbMode == "online" && physical && results && env["RM5_ACCEPTANCE_LAN"] == "1") ||
                    (usbMode == "offline" && !physical && resultPrepare) else {
                throw NSError(domain: "RM5", code: 9)
            }
            app.launchEnvironment["RM5_USB_CREDENTIAL"] = usbMode
            if railway { app.launchEnvironment["RM5_USB_EXPECTED_OFFER_SHA256"] = session.fingerprint }
        }
        if physical { app.launchEnvironment["RM5_QUEUE_OBSERVATION"] = env["RM5_NATIVE_SESSION"] }
        if results { app.launchEnvironment["RM5_RESULT_OBSERVATION"] = env["RM5_NATIVE_SESSION"] }
        app.launchEnvironment["RM5_BUILD_OBSERVATION"] = env["RM5_NATIVE_SESSION"]
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        // Refuse an occupied scope; never delete another run's pairing or queue to make a test pass.
        let options = app.buttons["other-connection-methods"]
        guard options.waitForExistence(timeout: 10) else {
            throw NSError(domain: "RM5", code: 5, userInfo: [NSLocalizedDescriptionKey: "Expected a clean isolated acceptance app"])
        }
        options.tap()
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
            if results, app.navigationBars["处理结果"].exists { app.buttons["完成"].tap() }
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
        let enrollmentProtocol = resultPrepare || results ? "oha-relay-device-enrollment-v2" : "oha-relay-device-enrollment-v1"
        let enrollment = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", enrollmentProtocol)).firstMatch
        XCTAssertTrue(enrollment.waitForExistence(timeout: 8))
        let object = try JSONSerialization.jsonObject(with: Data(enrollment.label.utf8)) as! [String: Any]
        if resultPrepare || results {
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
        // Deliberately re-read only the public binding. Never inspect a populated SecureField.
        func verifyRegistration() throws {
            let current = enrollment.exists ? (try? JSONSerialization.jsonObject(with: Data(enrollment.label.utf8)) as? [String: Any]) : nil
            let unchanged = current.map { NSDictionary(dictionary: $0).isEqual(to: object) } ?? false
            let acknowledged = registered.exists && registered.value as? String == "1"
            guard unchanged && acknowledged else {
                try session.record("submission_blocked", fields: ["registration_unchanged": unchanged,
                    "registration_acknowledged": acknowledged])
                throw NSError(domain: "RM5", code: 4, userInfo: [NSLocalizedDescriptionKey: "Public registration changed or acknowledgement is off"])
            }
        }
        if let usbMode {
            let receive = app.buttons["rm5-usb-credential"]
            reveal(receive, in: app)
            try verifyRegistration()
            guard receive.exists, receive.isEnabled, receive.isHittable,
                  let publicKey = receive.value as? String, publicKey.count == 43 else {
                throw NSError(domain: "RM5", code: 10)
            }
            try session.record("awaiting_credential", fields: ["credential_recipient_public": publicKey])
            _ = try session.command("submit")
            try verifyRegistration()
            guard receive.isEnabled, receive.isHittable, receive.value as? String == publicKey else {
                throw NSError(domain: "RM5", code: 11)
            }
            if physical { try session.record("https_started") }
            receive.tap()
            if usbMode == "offline" {
                let proof = app.staticTexts["rm5-usb-credential-status"]
                guard proof.waitForExistence(timeout: 5), proof.label == "PASS" else {
                    throw NSError(domain: "RM5", code: 12)
                }
            }
        } else {
            let field = app.secureTextFields.firstMatch
            reveal(field, in: app)
            field.tap()
            let save = app.buttons["save-pairing-button"]
            guard !save.isEnabled else { throw NSError(domain: "RM5", code: 3) }
            if physical {
                try session.record("awaiting_credential")
                // The user enters the one-time key directly in the native SecureField.
                // XCTest never reads, types, transports or copies the credential.
                _ = try session.command("submit")
            } else {
                field.typeText("RM5_PUBLIC_INPUT_SENTINEL_01234567890123456789")
            }
            try verifyRegistration()
            let ready = NSPredicate(format: "exists == true AND enabled == true AND hittable == true")
            let saveReady = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: ready, object: save)], timeout: 10) == .completed
            try verifyRegistration()
            guard saveReady else {
                try session.record("submission_blocked", fields: ["registration_unchanged": true,
                    "registration_acknowledged": true, "secure_field_enabled": field.exists && field.isEnabled,
                    "save_enabled": save.exists && save.isEnabled, "save_hittable": save.exists && save.isHittable])
                throw NSError(domain: "RM5", code: 5, userInfo: [NSLocalizedDescriptionKey: "Native save control is not ready"])
            }
            try session.record("credential_input", fields: ["status": "PASS"])
            if physical {
                try session.record("https_started")
                save.tap()
            }
        }
        if !physical {
            if usbMode != nil { try session.record("credential_input", fields: ["status": "PASS", "method": "usb"]) }
            try session.record("preparation_complete", fields: ["network_activation": false])
            return
        }
        guard app.buttons["tab-sync"].waitForExistence(timeout: 20) else {
            throw NSError(domain: "RM5", code: 13, userInfo: [NSLocalizedDescriptionKey: "Pairing activation did not succeed"])
        }
        if usbMode != nil { try session.record("credential_input", fields: ["status": "PASS", "method": "usb"]) }
        app.buttons["tab-sync"].tap()
        let resume = app.buttons["resume-sync-button"]
        if resume.exists { resume.tap() } // Explicit normal user action; deletion may preserve pause.
        let receiptTitle = try observeUpload(app, session: session, suffix: "", singleBatch: results)
        if results {
            try observeResults(app, session: session, firstReceiptTitle: receiptTitle)
        } else {
            XCTAssertTrue(app.staticTexts["分析更新时间：暂不可用"].exists)
            XCTAssertFalse(app.buttons["查看处理结果"].exists)
            try session.record("a2_released", fields: ["pending": 0, "title": receiptTitle])
        }
        _ = try session.command("finish") // Host collects matching backend readback before deletion.
        try session.record("phone_complete")
    }

    private func observeUpload(
        _ app: XCUIApplication, session: RM5NativeSession, suffix: String, singleBatch: Bool
    ) throws -> String {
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
        if singleBatch { XCTAssertEqual(queuedCount, 1) }
        XCTAssertEqual(relayCount("relay-awaiting-count", in: app), 0)
        XCTAssertEqual(relayCount("relay-attention-count", in: app), 0)
        capture("RM5-待上传-真实队列" + suffix, app)
        try session.record("queued_observed" + suffix, fields: ["pending": queuedCount, "awaiting": 0,
            "attention": 0, "title": title.label])
        // Host reads actual Outbox, arms this A1 wait, then signals the isolated App to upload.
        _ = try session.command("upload" + suffix)
        let a1 = NSPredicate(format: "label == %@", "云端已收件，等待 Mac")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: a1, object: title)], timeout: 60), .completed)
        let pending = relayCount("relay-pending-count", in: app) + relayCount("relay-awaiting-count", in: app) + relayCount("relay-attention-count", in: app)
        XCTAssertEqual(pending, queuedCount, "A1 must retain every queued batch")
        let awaiting = relayCount("relay-awaiting-count", in: app)
        XCTAssertGreaterThan(awaiting, 0)
        if singleBatch { XCTAssertEqual(awaiting, 1) }
        XCTAssertGreaterThan(pending, 0, "A1 must retain the phone's unconfirmed batches")
        capture("RM5-A1-保留批次" + suffix, app)
        var retained: [String: Any] = ["pending": pending, "title": title.label]
        if singleBatch { retained["awaiting"] = awaiting }
        try session.record("a1_retained" + suffix, fields: retained)
        // Host starts normal Mac ingest/worker only after observing A1. This command is not evidence of either.
        _ = try session.command("observe_a2" + suffix)
        let a2 = NSPredicate(format: "label == %@", "Mac 已入库")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: a2, object: title)], timeout: 90), .completed)
        for identifier in ["relay-pending-count", "relay-awaiting-count", "relay-attention-count"] {
            XCTAssertEqual(relayCount(identifier, in: app), 0)
        }
        capture("RM5-A2-批次释放" + suffix, app)
        return title.label
    }

    private func observeResults(_ app: XCUIApplication, session: RM5NativeSession, firstReceiptTitle: String) throws {
        let waiting = try openResult(app, session: session, title: "已入库，尚未收到处理结果", order: nil)
        let firstAnchors = try XCTUnwrap(waiting["anchors"])
        app.buttons["完成"].tap()
        XCTAssertTrue(app.buttons["relay-results-entry"].waitForExistence(timeout: 5))
        try session.record("a2_released", fields: ["pending": 0, "title": firstReceiptTitle, "anchors": firstAnchors])
        try session.record("result_waiting", fields: waiting)
        _ = try session.command("read_first")
        let first = try openResult(app, session: session, title: "处理结果可查看", order: 1)
        app.buttons["完成"].tap()
        XCTAssertTrue(app.buttons["relay-results-entry"].waitForExistence(timeout: 5))
        try session.record("result_first", fields: first)
        _ = try session.command("collect_second")
        let secondReceiptTitle = try observeUpload(app, session: session, suffix: "_second", singleBatch: true)
        let previous = try openResult(app, session: session, title: "较近批次已入库，尚未收到结果", order: 1)
        XCTAssertEqual(previous["proof"] as? NSDictionary, first["proof"] as? NSDictionary)
        XCTAssertTrue(app.staticTexts["上次验证的结果"].exists)
        let bothAnchors = try XCTUnwrap(previous["anchors"])
        app.buttons["完成"].tap()
        XCTAssertTrue(app.buttons["relay-results-entry"].waitForExistence(timeout: 5))
        try session.record("a2_released_second", fields: ["pending": 0, "title": secondReceiptTitle, "anchors": bothAnchors])
        try session.record("result_before_offline", fields: previous)
        _ = try session.command("read_second")
        let second = try openResult(app, session: session, title: "处理结果可查看", order: 2)
        XCTAssertEqual(second["prefetch_order"] as? Int, 1, "Second result must be freshly retrieved")
        try session.record("result_second_offline", fields: second)
        app.buttons["完成"].tap()
    }

    private func openResult(
        _ app: XCUIApplication, session: RM5NativeSession, title: String, order: Int?
    ) throws -> [String: Any] {
        let entry = app.buttons["relay-results-entry"]
        reveal(entry, in: app)
        entry.tap()
        let status = app.staticTexts["relay-results-status"]
        let verified = NSPredicate { _, _ in
            status.exists && status.label == title && session.resultValue(status.value) != nil
        }
        guard XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: verified, object: status)], timeout: 42) == .completed,
              var evidence = session.resultValue(status.value),
              let anchors = evidence["anchors"] as? [[String: Any]], !anchors.isEmpty else {
            throw NSError(domain: "RM5", code: 8, userInfo: [NSLocalizedDescriptionKey: "Missing verified result evidence"])
        }
        evidence["waiting_for_more_recent"] = title != "处理结果可查看"
        let completed = app.staticTexts["relay-results-completed-at"]
        if let order {
            let proof = try XCTUnwrap(evidence["proof"] as? [String: Any])
            XCTAssertEqual(proof["order"] as? Int, order)
            let time = try XCTUnwrap(proof["completed_at"] as? Double)
            let locale = Locale(identifier: "zh_CN")
            XCTAssertTrue(resultCompletionTimeMatches(completed.label, completion: Date(timeIntervalSince1970: time),
                                                      zone: .current),
                          "Displayed completion time must match the verified result's local date and minute")
            let rows = try XCTUnwrap(proof["daily_metrics"] as? [[String: Any]])
            XCTAssertFalse(rows.isEmpty)
            for row in rows {
                let date = try XCTUnwrap(row["date"] as? String)
                XCTAssertTrue(app.staticTexts[date].exists)
                for (field, element, name, unit) in [
                    ("steps_x100", "steps", "步数", "步"), ("sleep_centi_hours", "sleep", "睡眠时长", "小时")
                ] {
                    let metric = app.staticTexts["relay-results-\(element)-\(date)"].label
                    let value = (row[field] as? Int64).map {
                        (Decimal($0) / 100).formatted(.number.precision(.fractionLength(0...2)).locale(locale)) + " " + unit
                    } ?? "暂无数据"
                    XCTAssertEqual(metric, name + "：" + value)
                }
            }
        } else {
            XCTAssertNil(evidence["proof"])
            XCTAssertFalse(completed.exists)
        }
        capture("RM5-处理结果-" + title, app)
        return evidence
    }
}

private final class RM5NativeSession {
    var ownsDraft = false
    let offer: String
    let fingerprint: String
    private let session: String
    private let expectedBuildID: String
    private let directory: URL
    private let mode: String
    private var report: [String: Any]

    init(environment: [String: String], mode: String) throws {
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
        self.mode = mode
        directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        report = ["session": id, "mode": mode, "events": [[String: Any]](),
                  "consumed_commands": [String]()]
        try record("started")
    }

    func resultValue(_ value: Any?) -> [String: Any]? {
        let prefix = session + ":"
        guard let text = value as? String, text.hasPrefix(prefix) else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(text.dropFirst(prefix.count).utf8))) as? [String: Any]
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
        var attributes: [String: Any] = ["stage": stage]
        if mode == "physical-results" { attributes["observed_at_unix_ms"] = Int64(Date().timeIntervalSince1970 * 1_000) }
        events.append(fields.merging(attributes) { _, new in new })
        report["events"] = events
        let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
        try data.write(to: directory.appendingPathComponent("rm5-\(session)-status.json"), options: [.atomic, .completeFileProtection])
        print("RM5_NATIVE_STAGE \(stage)") // Never print credentials, enrollment JSON or health payloads.
    }

    func clearCommands() {
        for command in ["activate", "submit", "upload", "observe_a2", "finish", "abort",
                        "read_first", "collect_second", "upload_second", "observe_a2_second", "read_second"] {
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
