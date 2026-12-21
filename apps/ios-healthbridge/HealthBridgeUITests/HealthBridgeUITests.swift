import XCTest
import CryptoKit

final class HealthBridgeUITests: XCTestCase {
    func testDailyDateStripDistinguishesReadyAndMissingAnalysis() throws {
        let weekday = (Calendar.current.component(.weekday, from: Date()) + 5) % 7
        try XCTSkipIf(weekday == 0, "周一的日期条没有可点的历史日期")
        for scenario in ["daily-ready", "daily-today-only"] {
            let app = launch(state: scenario)
            app.buttons["tab-data"].tap()
            let ready = app.staticTexts["状态平稳"]
            XCTAssertTrue(ready.waitForExistence(timeout: 5))
            for _ in 0..<2 {
                app.buttons["daily-date-\(weekday - 1)"].tap()
                XCTAssertTrue(app.buttons["daily-today"].waitForExistence(timeout: 5))
                if scenario == "daily-ready" {
                    XCTAssertTrue(ready.exists)
                    XCTAssertFalse(app.staticTexts["准备度待更新"].exists)
                } else {
                    XCTAssertTrue(app.staticTexts["所选日期暂无已发布的分析"].waitForExistence(timeout: 5))
                    XCTAssertFalse(ready.exists)
                }
                app.buttons["daily-today"].tap()
                XCTAssertTrue(ready.waitForExistence(timeout: 5))
                XCTAssertFalse(app.buttons["daily-today"].exists)
            }
            app.terminate()
        }
    }

    func testDailyReturnsFromBackgroundAndOtherTabsWithSelectedDay() {
        let app = launch(state: "daily-ready")
        app.buttons["tab-data"].tap()
        let readiness = app.buttons["daily-readiness"]
        waitForHittable(readiness)
        XCUIDevice.shared.press(.home)
        app.activate()
        waitForHittable(readiness)
        capture("每日健康-返回前台", app)
        let weekday = (Calendar.current.component(.weekday, from: Date()) + 5) % 7
        if weekday > 0 { app.buttons["daily-date-\(weekday - 1)"].tap() }
        for tab in ["tab-settings", "tab-sync"] {
            app.buttons[tab].tap()
            app.buttons["tab-data"].tap()
            waitForHittable(readiness)
            XCTAssertTrue(app.staticTexts["daily-title"].isHittable)
            if weekday > 0 { XCTAssertTrue(app.buttons["daily-today"].isHittable) }
        }
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5) || app.state == .runningBackgroundSuspended)
        app.activate()
        waitForHittable(readiness)
        if weekday > 0 { XCTAssertTrue(app.buttons["daily-today"].isHittable) }
        readiness.tap()
        XCTAssertTrue(app.staticTexts["主要影响因素"].waitForExistence(timeout: 5))
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.staticTexts["主要影响因素"].waitForExistence(timeout: 5))
    }

    func testDailyKeepsReadingScopeShortcut() {
        let app = launch(state: "daily-ready")
        app.buttons["sync-data-entry"].tap()
        XCTAssertTrue(app.buttons["adjust-health-selection"].waitForExistence(timeout: 5))
        app.buttons["dismiss-reading-range"].tap()
        XCTAssertTrue(app.buttons["sync-data-entry"].waitForExistence(timeout: 5))
        app.buttons["tab-data"].tap()
        XCTAssertTrue(app.staticTexts["daily-title"].waitForExistence(timeout: 5))
    }

    func testDailyAccessHasNoPlaintextInvitationEditor() {
        let app = launch(state: "daily-ready")
        app.buttons["tab-data"].tap()
        let options = app.buttons["daily-options"]
        XCTAssertTrue(options.waitForExistence(timeout: 5))
        options.tap()
        app.buttons["Mac 分析授权"].tap()
        XCTAssertTrue(app.buttons["扫描 Mac 连接或授权码"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["粘贴每日健康授权码"].exists)
        XCTAssertFalse(app.textViews["Mac 分析邀请内容"].exists)
        XCTAssertFalse(app.buttons["读取邀请"].exists)
    }

    func testOneScanReviewsBeforeSendingAndOffersSyncOnly() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-state", "family-one-scan", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["HEALTHBRIDGE_UI_TEST_FAMILY_INVITE"] = try oneScanInvitation()
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.staticTexts["family-connection-review"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["family-confirmation-code"].exists)
        let analysis = app.switches["family-receive-analysis"]
        XCTAssertEqual(analysis.value as? String, "1")
        let briefs = app.switches["family-receive-briefs"]
        XCTAssertEqual(briefs.value as? String, "0")
        XCTAssertFalse(briefs.isEnabled)
        reveal(analysis, in: app)
        analysis.tap()
        let confirm = app.buttons["confirm-family-connection"]
        reveal(confirm, in: app)
        confirm.tap()
        XCTAssertTrue(app.staticTexts["family-confirmation-code"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(app.staticTexts["daily-confirmation-code"].exists)
    }

    func testMacCodeRoutesFamilyWithoutDisconnectingActiveDevice() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-state", "daily-family-route", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["HEALTHBRIDGE_UI_TEST_FAMILY_INVITE"] = try oneScanInvitation()
        app.launch()
        defer { app.terminate() }
        app.buttons["tab-data"].tap()
        app.buttons["daily-options"].tap()
        app.buttons["Mac 分析授权"].tap()
        let route = app.buttons["route-family-code"]
        XCTAssertTrue(route.waitForExistence(timeout: 5))
        route.tap()
        XCTAssertTrue(app.buttons["manage-existing-family-connection"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["family-confirmation-code"].exists)
        XCTAssertFalse(app.buttons["confirm-family-connection"].exists)
    }

    private func oneScanInvitation() throws -> String {
        func id() -> String { UUID().uuidString.lowercased() }
        func encoded(_ value: Data) -> String {
            value.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        func publicKey() -> String { encoded(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation) }
        let invite: [String: Any] = ["protocol": "oha-family-pair-v2", "kind": "invite", "invite_id": id(),
            "expires_at": Int(Date().timeIntervalSince1970) + 600, "relay_origin": "https://ftue.example.invalid",
            "warehouse_id": id(), "member_id": id(), "device_id": id(), "pairing_epoch": id(),
            "upload_principal_id": id(), "upload_key_id": id(), "upload_secret": encoded(Data(repeating: 8, count: 32)),
            "recipient_key_id": id(), "recipient_public": encoded(Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation),
            "receipt_key_id": id(), "receipt_public": publicKey(),
            "daily_offer": ["grant_id": id(), "daily_signing_key_id": id(), "daily_signing_public": publicKey(),
                "scope": ["groups": ["activity", "body", "heart", "optionalEnhanced", "sleep"], "days": 60, "briefs": true, "hide_scores": false]]]
        let outer: [String: Any] = ["protocol": "oha-family-pair-mailbox-v1", "invite": invite,
            "mailbox": ["mailbox_id": id(), "mailbox_secret": encoded(Data(repeating: 3, count: 32)), "admin_key_id": id(), "admin_public_key": publicKey()]]
        return String(decoding: try JSONSerialization.data(withJSONObject: outer, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
    }

    func testDailyFooterLinksStayAboveTabBar() {
        let app = launch(state: "daily-ready")
        let daily = app.buttons["tab-data"]
        daily.tap()
        waitForHittable(app.buttons["daily-readiness"])
        let timeline = app.buttons["daily-timeline"]
        let source = app.buttons["记录和分析来自哪里？"]
        app.swipeUp(velocity: .fast)
        capture("每日健康-底部入口", app)
        for link in [timeline, source] {
            XCTAssertTrue(link.exists)
            XCTAssertLessThanOrEqual(link.frame.maxY, daily.frame.minY, link.label)
            XCTAssertTrue(link.isHittable)
        }

        // 两侧下半部曾被「同步」和「设置」遮住，默认 tap() 会避开遮挡。
        for x in [0.15, 0.85] {
            timeline.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.75)).tap()
            let detail = app.navigationBars["当日时间线"]
            XCTAssertTrue(detail.waitForExistence(timeout: 5))
            XCTAssertTrue(daily.isSelected)
            detail.buttons.element(boundBy: 0).tap()
        }
        source.tap()
        XCTAssertTrue(app.navigationBars["数据来源"].waitForExistence(timeout: 5))
        XCTAssertTrue(daily.isSelected)
    }

    func testDailyHealthDateDetailsAndHideScores() {
        let app = launch(state: "daily-ready")
        app.buttons["tab-data"].tap()
        XCTAssertTrue(app.staticTexts["daily-title"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["daily-readiness"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["合成数据 · 仅用于演示"].waitForExistence(timeout: 5))
        let sleep = app.buttons["daily-trend-card-sleep_rhythm"]
        let steps = app.buttons["daily-trend-card-daily_activity"]
        let week = app.buttons["daily-week"]
        let bedtime = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "参考入睡")).firstMatch
        XCTAssertTrue(bedtime.waitForExistence(timeout: 5))
        XCTAssertTrue(sleep.label.contains("平时"), sleep.label)
        XCTAssertTrue(steps.label.contains("目标 8,000"), steps.label)
        XCTAssertTrue(steps.label.contains("%"), steps.label)
        XCTAssertTrue(steps.label.contains("30天"), steps.label)
        XCTAssertTrue(week.label.contains("/ 5 天"), week.label)
        XCTAssertTrue(week.label.contains("/ 150 分钟"), week.label)
        capture("每日健康-首页", app)
        app.buttons["daily-readiness"].tap()
        XCTAssertTrue(app.staticTexts["主要影响因素"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["夜间 HRV"].exists)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.buttons["daily-options"].tap()
        app.buttons["隐藏评分"].tap()
        let hidden = NSPredicate(format: "label CONTAINS %@", "今日实际睡眠")
        expectation(for: hidden, evaluatedWith: sleep)
        waitForExpectations(timeout: 5)
        let duration = sleep.label.filter { !$0.isWhitespace && $0 != "," && $0 != "，" }
        XCTAssertTrue(duration.contains("7小时22分"), sleep.label)
        XCTAssertTrue(sleep.label.contains("回落"), sleep.label)
        XCTAssertTrue(steps.label.contains("8,120"), steps.label)
        XCTAssertTrue(steps.label.contains("向好"), steps.label)
        XCTAssertFalse(bedtime.exists)
        for key in ["sleep_rhythm", "daily_activity", "resting_cardiovascular", "aerobic_fitness",
                    "strength_maintenance", "body_composition"] {
            let card = app.buttons["daily-trend-card-\(key)"]
            XCTAssertTrue(card.exists)
            let label = card.label
            for text in ["平时", "目标", "%", "30天", "←", "积累中", "基线"] {
                XCTAssertFalse(label.contains(text), label)
            }
        }
        let totals = week.label
        for text in ["3 天", "4 天", "137 分钟", "1 次"] { XCTAssertTrue(totals.contains(text), totals) }
        XCTAssertFalse(totals.contains("/"), totals)
        capture("每日健康-隐藏评分", app)
        app.buttons["daily-readiness"].tap()
        XCTAssertTrue(app.staticTexts["已隐藏数值评分和依据。你仍可查看状态与本机健康记录。"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["主要影响因素"].exists)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.buttons["daily-calendar"].tap()
        XCTAssertTrue(app.navigationBars["查看每日记录"].waitForExistence(timeout: 5))
        app.buttons["完成"].tap()
        let timeline = app.buttons["daily-timeline"]
        reveal(timeline, in: app)
        timeline.tap()
        XCTAssertTrue(app.staticTexts["仅列出有明确时间的本机记录"].waitForExistence(timeout: 5))
    }

    func testDailyBentoShowsFourCardsAndOpensSleepRecords() {
        let app = launch(state: "daily-ready")
        app.buttons["tab-data"].tap()
        let sleep = app.buttons["daily-trend-card-sleep_rhythm"]
        waitForHittable(sleep)
        let bottom = app.buttons["tab-data"].frame.minY
        XCTAssertEqual(sleep.frame.maxY, app.buttons["daily-trend-card-daily_activity"].frame.maxY, accuracy: 1)
        XCTAssertEqual(app.buttons["daily-trend-card-resting_cardiovascular"].frame.maxY,
                       app.buttons["daily-trend-card-aerobic_fitness"].frame.maxY, accuracy: 1)
        for key in ["sleep_rhythm", "daily_activity", "resting_cardiovascular", "aerobic_fitness"] {
            let card = app.buttons["daily-trend-card-\(key)"]
            XCTAssertTrue(card.isHittable)
            if app.frame.height >= 844 { XCTAssertLessThanOrEqual(card.frame.maxY, bottom) }
        }
        XCTAssertTrue(app.buttons["daily-trends"].isHittable)
        capture("每日健康-趋势首屏", app)
        sleep.tap()
        XCTAssertTrue(app.staticTexts["今日关联实况"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["睡眠效率"].exists)
        capture("每日健康-睡眠趋势", app)
        let records = app.buttons["daily-trend-records-sleep"]
        reveal(records, in: app)
        records.tap()
        XCTAssertTrue(app.staticTexts["可见睡眠分期"].waitForExistence(timeout: 5))
    }

    func testDailyBentoAccessibilityStacksCards() {
        let app = launch(state: "daily-ready", largestType: true)
        app.buttons["tab-data"].tap()
        let sleep = app.buttons["daily-trend-card-sleep_rhythm"]
        XCTAssertTrue(sleep.waitForExistence(timeout: 5))
        let activity = app.buttons["daily-trend-card-daily_activity"]
        XCTAssertGreaterThanOrEqual(activity.frame.minY, sleep.frame.maxY)
        XCTAssertGreaterThan(sleep.frame.width, app.frame.width * 0.8)
        reveal(activity, in: app)
        capture("每日健康-辅助字号", app)
    }

    func testDailyRecordRowsOpenFromSpaceBeforeChevron() {
        let app = launch(state: "daily-ready")
        app.buttons["tab-data"].tap()
        XCTAssertTrue(app.staticTexts["今日完整记录"].waitForExistence(timeout: 5))
        app.swipeUp()
        for (group, title) in [("activity", "活动与运动"), ("sleep", "睡眠"), ("heart", "心率与体能"), ("body", "身体指标")] {
            let row = app.buttons["daily-group-\(group)"]
            reveal(row, in: app)
            // 明确点在摘要和箭头之间，避免 tap() 自动选择文字区域。
            row.coordinate(withNormalizedOffset: CGVector(dx: 0.83, dy: 0.5)).tap()
            let detail = app.navigationBars[title]
            XCTAssertTrue(detail.waitForExistence(timeout: 5), title)
            detail.buttons.element(boundBy: 0).tap()
        }
    }

    func testDailyWaitingKeepsLocalRecordsAvailable() {
        let app = launch(state: "daily-waiting")
        app.buttons["tab-data"].tap()
        XCTAssertTrue(app.staticTexts["等待 Mac 更新"].waitForExistence(timeout: 5))
        let activity = app.buttons["daily-group-activity"]
        reveal(activity, in: app)
        activity.tap()
        XCTAssertTrue(app.staticTexts["本机 Apple 健康"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["步数"].exists)
    }

    func testRestrictedHistoryNoticeAndRescanConfirmationRemainSeparateFromWindowAlert() {
        let app = launch(state: "relay-personal-restricted")
        let notice = app.staticTexts["historical-access-restriction-notice"]
        reveal(notice, in: app)
        XCTAssertTrue(notice.label.contains("所有已记录的数据"))
        XCTAssertTrue(notice.label.contains("重新扫描当前窗口"))
        app.buttons["tab-settings"].tap()
        reveal(notice, in: app)
        XCTAssertTrue(notice.label.contains("受系统权限限制"))
        let window = app.buttons["backfill-120d"]
        reveal(window, in: app)
        XCTAssertFalse(window.label.contains("无需重新读取"))
        window.tap()
        let backfillAlert = app.alerts["补同步历史数据？"]
        XCTAssertTrue(backfillAlert.waitForExistence(timeout: 3))
        XCTAssertTrue(backfillAlert.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "所有已记录的数据")).firstMatch.exists)
        XCTAssertFalse(backfillAlert.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "无需重新读取")).firstMatch.exists)
        backfillAlert.buttons["取消"].tap()
        let rescan = app.buttons["rescan-historical-window"]
        reveal(rescan, in: app)
        XCTAssertTrue(rescan.isEnabled)
        rescan.tap()
        let rescanAlert = app.alerts["重新扫描当前窗口？"]
        XCTAssertTrue(rescanAlert.waitForExistence(timeout: 3))
        XCTAssertTrue(rescanAlert.buttons["confirm-rescan-historical-window"].exists)
        XCTAssertFalse(rescanAlert.buttons["confirm-historical-backfill"].exists)
        for text in ["不解绑", "不删本机队列", "不重复上传", "中断后可继续"] {
            XCTAssertTrue(rescanAlert.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.exists)
        }
        rescanAlert.buttons["取消"].tap()
        reveal(window, in: app)
        window.tap()
        XCTAssertTrue(backfillAlert.waitForExistence(timeout: 3))
        backfillAlert.buttons["取消"].tap()
        let pause = app.switches["pause-sync-toggle"]
        reveal(pause, in: app)
        pause.tap()
        reveal(rescan, in: app)
        XCTAssertFalse(rescan.isEnabled)
    }

    func testFamilyWelcomeUsesGuidedSelectionAndRestoresScannerWithoutAdvancedControls() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-state", "onboarding-restart", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["HEALTHBRIDGE_UI_TEST_ONBOARDING_SUITE"] = UUID().uuidString
        app.launch()
        defer { app.terminate() }

        let start = app.buttons["start-family-relay"]
        XCTAssertEqual(start.label, "扫码加入家庭健康仓库")
        XCTAssertTrue(app.buttons["other-connection-methods"].exists)
        for id in ["start-personal-relay", "start-synthetic-relay", "start-setup"] {
            XCTAssertFalse(app.buttons[id].exists)
        }
        start.tap()
        XCTAssertTrue(app.staticTexts["family-onboarding-step-1"].waitForExistence(timeout: 5))
        for group in ["activity", "sleep", "heart", "body"] {
            XCTAssertEqual(app.switches["select-\(group)"].value as? String, "1")
        }
        XCTAssertEqual(app.buttons["request-health-authorization"].label, "允许读取 Apple 健康")
        app.buttons["request-health-authorization"].tap()

        func assertGuidedScanner() {
            XCTAssertTrue(app.staticTexts["family-onboarding-step-2"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["scan-family-invite"].isHittable)
            XCTAssertFalse(app.segmentedControls["pairing-connection-type"].exists)
            XCTAssertFalse(app.buttons["使用个人配对文件"].exists)
            XCTAssertFalse(app.textFields["relay-offer"].exists)
            XCTAssertFalse(app.textFields["pairing-server-url"].exists)
        }
        assertGuidedScanner()
        app.terminate()
        app.launch()
        assertGuidedScanner()
    }

    func testFamilyMailboxNetworkFailureRevealsOfflineOptionsAndCanDiscard() throws {
        func id() -> String { UUID().uuidString.lowercased() }
        func b64url(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        let invite: [String: Any] = [
            "protocol": "oha-family-pair-v1", "kind": "invite", "invite_id": id(),
            "expires_at": Int(Date().addingTimeInterval(600).timeIntervalSince1970),
            "relay_origin": "https://ftue.example.invalid", "warehouse_id": id(), "member_id": id(),
            "device_id": id(), "pairing_epoch": id(), "upload_principal_id": id(),
            "upload_key_id": id(), "upload_secret": b64url(Data(repeating: 1, count: 32)),
            "recipient_key_id": id(), "recipient_public": b64url(Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation),
            "receipt_key_id": id(), "receipt_public": b64url(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        ]
        let wrapper: [String: Any] = [
            "protocol": "oha-family-pair-mailbox-v1", "invite": invite,
            "mailbox": [
                "mailbox_id": id(), "mailbox_secret": b64url(Data(repeating: 2, count: 32)),
                "admin_key_id": id(), "admin_public_key": b64url(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
            ]
        ]
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-state", "family-mailbox-offline", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["HEALTHBRIDGE_UI_TEST_FAMILY_INVITE"] = try String(decoding:
            JSONSerialization.data(withJSONObject: wrapper, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
        app.launch()
        defer { app.terminate() }

        XCTAssertTrue(app.staticTexts["family-mailbox-unavailable"].waitForExistence(timeout: 8))
        let code = app.staticTexts["family-confirmation-code"].label.split(separator: " ")
        XCTAssertEqual(code.count, 6)
        XCTAssertTrue(code.allSatisfy { $0.count == 1 && $0.first?.isASCII == true && $0.first?.isNumber == true })
        XCTAssertTrue(app.buttons["retry-family-mailbox"].exists)
        XCTAssertTrue(app.images["family-response-qr"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["share-family-response"].exists)
        XCTAssertTrue(app.buttons["confirm-family-pairing"].isEnabled)
        let discard = app.buttons["discard-family-invite"]
        reveal(discard, in: app)
        discard.tap()
        XCTAssertTrue(app.buttons["scan-family-invite"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["confirm-family-pairing"].exists)
        XCTAssertFalse(app.buttons["retry-family-mailbox"].exists)
    }

    func testPersonalAuthorizationRelaunchKeepsRelayPairingUntilDirectSwitchOrDeletion() {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-state", "onboarding-restart", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["HEALTHBRIDGE_UI_TEST_ONBOARDING_SUITE"] = UUID().uuidString
        app.launch()
        defer { app.terminate() }
        func choosePersonalAndAuthorize() {
            openConnectionOptions(in: app)
            let personal = app.buttons["start-personal-relay"]
            reveal(personal, in: app)
            personal.tap()
            XCTAssertTrue(app.staticTexts["selection-title"].waitForExistence(timeout: 5))
            app.buttons["request-health-authorization"].tap()
            XCTAssertTrue(app.textFields["relay-offer"].waitForExistence(timeout: 5))
        }
        choosePersonalAndAuthorize()
        app.terminate()
        app.launch()
        XCTAssertTrue(app.textFields["relay-offer"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["pairing-title"].label, "连接密文中转")
        XCTAssertTrue(app.staticTexts["个人真实数据模式（只读 Apple 健康，首次同步默认拉取近 14 天）。请从可信本地通道取得个人 Mac 配对文件，并核对指纹。"].exists)
        XCTAssertFalse(app.textFields["pairing-server-url"].exists)
        app.buttons["onboarding-back"].tap()
        XCTAssertTrue(app.staticTexts["selection-title"].waitForExistence(timeout: 5))
        app.buttons["request-health-authorization"].tap()
        XCTAssertTrue(app.textFields["relay-offer"].waitForExistence(timeout: 5))
        app.buttons["本地直连"].tap()
        XCTAssertTrue(app.textFields["pairing-server-url"].waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.textFields["pairing-server-url"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.textFields["relay-offer"].exists)
        app.buttons["onboarding-back"].tap()
        app.buttons["onboarding-back"].tap()
        XCTAssertTrue(app.staticTexts["onboarding-title"].waitForExistence(timeout: 5))
        choosePersonalAndAuthorize()
        app.buttons["onboarding-data-management"].tap()
        confirmDeletion(in: app)
        XCTAssertTrue(app.staticTexts["onboarding-title"].waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.staticTexts["onboarding-title"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.textFields["relay-offer"].exists)
        XCTAssertFalse(app.textFields["pairing-server-url"].exists)
    }

    func testPersonalRelayOnboardingRequestsReadScopeBeforePairing() {
        let app = launch(state: "onboarding")
        openConnectionOptions(in: app)
        let personal = app.buttons["start-personal-relay"]
        reveal(personal, in: app)
        personal.tap()
        XCTAssertTrue(app.staticTexts["selection-title"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.switches["select-activity"].value as? String, "1")
        XCTAssertEqual(app.switches["select-sleep"].value as? String, "1")
        XCTAssertEqual(app.switches["select-heart"].value as? String, "1")
        XCTAssertEqual(app.switches["select-body"].value as? String, "0")
        let authorize = app.buttons["request-health-authorization"]
        XCTAssertEqual(authorize.label, "前往系统授权")
        XCTAssertFalse(app.textFields["relay-offer"].exists)
        authorize.tap()
        XCTAssertTrue(app.textFields["relay-offer"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["个人真实数据模式（只读 Apple 健康，首次同步默认拉取近 14 天）。请从可信本地通道取得个人 Mac 配对文件，并核对指纹。"].exists)
        XCTAssertFalse(app.buttons["rm5-usb-credential"].exists)
        app.buttons["onboarding-data-management"].tap()
        confirmDeletion(in: app)
        XCTAssertTrue(app.staticTexts["onboarding-title"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.textFields["relay-offer"].exists)
        openConnectionOptions(in: app)
        let synthetic = app.buttons["start-synthetic-relay"]
        reveal(synthetic, in: app)
        synthetic.tap()
        XCTAssertTrue(app.textFields["relay-offer"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["仅用于本轮合成验收。请从可信本地通道取得 Mac 配对文件，并核对指纹。"].exists)
    }

    func testPersonalRelayBadgeAndResultsDistinguishZeroAndMissingValues() {
        let app = launch(state: "relay-personal-ready")
        XCTAssertEqual(app.staticTexts["relay-mode-badge"].label, "密文中转 · 个人健康数据（只读）")
        let entry = app.buttons["relay-results-entry"]
        reveal(entry, in: app)
        entry.tap()
        XCTAssertTrue(app.staticTexts["relay-results-status"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["个人日汇总快照（步数与睡眠）"].exists)
        XCTAssertEqual(app.staticTexts["relay-results-steps-2026-11-07"].label, "步数：0 步")
        XCTAssertEqual(app.staticTexts["relay-results-sleep-2026-11-07"].label, "睡眠时长：暂无数据")
        XCTAssertEqual(app.staticTexts["relay-results-steps-2026-11-09"].label, "步数：暂无数据")
        XCTAssertEqual(app.staticTexts["relay-results-sleep-2026-11-09"].label, "睡眠时长：0 小时")
    }

    func testHistoricalBackfillSettingsOffersThreeConfirmedWindowsAndHonorsPause() {
        let app = launch(state: "relay-personal-ready")
        app.buttons["tab-settings"].tap()
        for days in [30, 90, 120] {
            let button = app.buttons["backfill-\(days)d"]
            reveal(button, in: app)
            XCTAssertTrue(button.isEnabled)
            button.tap()
            let alert = app.alerts["补同步历史数据？"]
            XCTAssertTrue(alert.waitForExistence(timeout: 3))
            XCTAssertTrue(alert.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "近 \(days) 天")).firstMatch.exists)
            XCTAssertTrue(alert.buttons["confirm-historical-backfill"].exists)
            alert.buttons["取消"].tap()
        }
        let pause = app.switches["pause-sync-toggle"]
        reveal(pause, in: app)
        pause.tap()
        let button = app.buttons["backfill-30d"]
        reveal(button, in: app)
        XCTAssertFalse(button.isEnabled)
        XCTAssertFalse(app.buttons["backfill-90d"].isEnabled)
        XCTAssertFalse(app.buttons["backfill-120d"].isEnabled)
    }

    func testHistoricalBackfillIsHiddenInSyntheticAndDirectModes() {
        for state in ["relay-queued", "status"] {
            let app = launch(state: state)
            app.buttons["tab-settings"].tap()
            app.swipeUp()
            XCTAssertFalse(app.buttons["backfill-30d"].exists)
            XCTAssertFalse(app.buttons["backfill-90d"].exists)
            XCTAssertFalse(app.buttons["backfill-120d"].exists)
            app.terminate()
        }
    }

    func testPendingHistoricalBackfillShowsResumeActionAndKeepsCurrentWindowOnShorterChoice() {
        let app = launch(state: "relay-backfill-pending")
        XCTAssertEqual(app.staticTexts["sync-result-title"].label, "历史回补待继续")
        let pending = app.staticTexts["historical-backfill-pending"]
        reveal(pending, in: app)
        XCTAssertTrue(pending.label.contains("立即同步"))
        XCTAssertTrue(pending.label.contains("已同步记录会自动跳过或按身份去重"))
        XCTAssertTrue(app.staticTexts["historical-backfill-batch-status"].exists)
        app.buttons["tab-settings"].tap()
        let shorter = app.buttons["backfill-30d"]
        reveal(shorter, in: app)
        XCTAssertTrue(shorter.label.contains("继续当前回补"))
        shorter.tap()
        let alert = app.alerts["补同步历史数据？"]
        XCTAssertTrue(alert.waitForExistence(timeout: 3))
        XCTAssertTrue(alert.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "不会重置读取进度")).firstMatch.exists)
        alert.buttons["取消"].tap()
        let pause = app.switches["pause-sync-toggle"]
        reveal(pause, in: app)
        pause.tap()
        let status = app.staticTexts["historical-backfill-status"]
        reveal(status, in: app)
        XCTAssertTrue(status.label.contains("恢复同步"))
        XCTAssertFalse(status.label.contains("正在分批"))
        app.buttons["tab-sync"].tap()
        XCTAssertTrue(app.buttons["resume-sync-button"].exists)
        reveal(pending, in: app)
        XCTAssertTrue(pending.label.contains("恢复同步"))
    }

    func testPendingHistoricalBackfillErrorAndWatermarkUseMatchingActions() {
        for (state, action) in [("relay-backfill-error", "重试失败项"), ("relay-backfill-watermark", "等待 Mac 确认"),
                                ("relay-backfill-error-watermark", "重试失败项")] {
            let app = launch(state: state)
            let pending = app.staticTexts["historical-backfill-pending"]
            reveal(pending, in: app)
            XCTAssertTrue(pending.label.contains(action), pending.label)
            XCTAssertFalse(pending.label.contains("正在分批"))
            if state.contains("error") { XCTAssertEqual(app.buttons["retry-failed-button"].label, action) }
            if state.contains("watermark") { XCTAssertTrue(pending.label.contains("等待 Mac 确认")) }
            app.terminate()
        }
    }

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func testPhysicalProductionQueueForegroundBackgroundAndRelaunch() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Physical iPhone lifecycle evidence only")
        #endif
        guard ProcessInfo.processInfo.environment["RM4_DEVICE_LIFECYCLE_UI"] == "1" else {
            throw XCTSkip("Requires the prepared isolated synthetic production queue")
        }
        let app = XCUIApplication(bundleIdentifier: "local.openhealthagent.rm4synthetic.HealthBridge")
        // No --ui-test-state: the real production host, stores and foreground scheduler run here.
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        XCTAssertTrue(app.buttons["tab-settings"].waitForExistence(timeout: 10))
        print("RM4_LIFECYCLE_FOREGROUND_READY")
        Thread.sleep(forTimeInterval: 68)
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5)
                      || app.state == .runningBackgroundSuspended)
        print("RM4_LIFECYCLE_BACKGROUND_READY")
        Thread.sleep(forTimeInterval: 68)
        print("RM4_LIFECYCLE_BACKGROUND_END")
        app.activate()
        XCTAssertTrue(app.buttons["tab-settings"].waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 10)
        print("RM4_LIFECYCLE_FOREGROUND_RESUMED_READY")
        Thread.sleep(forTimeInterval: 10)
        print("RM4_LIFECYCLE_TERMINATING")
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["tab-settings"].waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 10)
        app.terminate()
        print("RM4_LIFECYCLE_RELAUNCH_DONE")
    }

    func testRelayResultShowsA2WaitingAndVerifiedSnapshotSeparately() {
        let app = XCUIApplication()
        for (fixture, status) in [
            ("relay-results-waiting", "已入库，尚未收到处理结果"),
            ("relay-results-ready", "处理结果可查看")
        ] {
            app.launchArguments = ["--ui-test-state", fixture, "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
            app.launch()
            XCTAssertTrue(app.staticTexts["Mac 已入库"].waitForExistence(timeout: 5))
            let entry = app.buttons["relay-results-entry"]
            if !entry.isHittable { app.swipeUp() }
            entry.tap()
            let statusLine = app.staticTexts["relay-results-status"]
            XCTAssertTrue(statusLine.waitForExistence(timeout: 5))
            XCTAssertEqual(statusLine.label, status)
            if fixture == "relay-results-ready" {
                XCTAssertTrue(app.staticTexts["relay-results-completed-at"].exists)
                XCTAssertEqual(app.staticTexts["relay-results-steps-2026-11-07"].label, "步数：1,234 步")
                XCTAssertEqual(app.staticTexts["relay-results-sleep-2026-11-07"].label, "睡眠时长：暂无数据")
                XCTAssertEqual(app.staticTexts["relay-results-steps-2026-11-09"].label, "步数：0 步")
                XCTAssertEqual(app.staticTexts["relay-results-sleep-2026-11-09"].label, "睡眠时长：1 小时")
            } else {
                XCTAssertFalse(app.staticTexts["relay-results-completed-at"].exists)
            }
            app.terminate()
        }
    }

    func testRelayCoreStatesAndSyntheticOnboarding() {
        for (fixture, title) in [("relay-queued", "待上传"), ("relay-awaiting", "云端已收件，等待 Mac"),
                                 ("relay-committed", "Mac 已入库")] {
            let app = launch(state: fixture)
            XCTAssertEqual(app.staticTexts["sync-result-title"].label, title)
            XCTAssertEqual(relayCount("relay-pending-count", in: app), fixture == "relay-queued" ? 1 : 0)
            XCTAssertEqual(relayCount("relay-awaiting-count", in: app), fixture == "relay-awaiting" ? 1 : 0)
            XCTAssertEqual(relayCount("relay-attention-count", in: app), 0)
            XCTAssertTrue(app.staticTexts["分析更新时间：暂不可用"].exists)
            XCTAssertTrue(app.staticTexts["Mac 入库回执不代表分析已完成。未确认批次保留在本机。"].exists)
            XCTAssertFalse(app.buttons["查看处理结果"].exists)
            app.terminate()
        }
        let first = launch(state: "onboarding")
        openConnectionOptions(in: first)
        first.buttons["start-synthetic-relay"].tap()
        XCTAssertTrue(first.textFields["relay-offer"].waitForExistence(timeout: 3))
        XCTAssertFalse(first.buttons["request-health-authorization"].exists)
    }

    func testRM5PairedCleanupReturnsToWelcome() {
        let app = launch(state: "relay-committed")
        XCTAssertTrue(app.buttons["tab-settings"].exists)
        app.buttons["tab-settings"].tap()
        confirmDeletion(in: app)
        XCTAssertTrue(waitForRM5Removal(in: app, wasPaired: true))
        XCTAssertFalse(app.buttons["tab-settings"].exists)
        openConnectionOptions(in: app)
        XCTAssertTrue(app.buttons["start-synthetic-relay"].isEnabled)
        app.buttons["完成"].tap()
        // An already-unpaired welcome page alone is not proof of draft deletion.
        XCTAssertFalse(waitForRM5Removal(in: app, wasPaired: false, timeout: 1))
        app.terminate()
    }

    func testRelayTwoLevelStatesAndSyntheticOnboarding() {
        for (fixture, title) in [("relay-queued", "待上传"), ("relay-awaiting", "云端已收件，等待 Mac"),
                                 ("relay-committed", "Mac 已入库"), ("relay-attention", "需处理")] {
            let app = launch(state: fixture)
            XCTAssertEqual(app.staticTexts["sync-result-title"].label, title)
            XCTAssertTrue(app.staticTexts["分析更新时间：暂不可用"].exists)
            XCTAssertFalse(app.staticTexts["server-backlog-value"].exists)
            if fixture == "relay-awaiting" {
                app.buttons["tab-settings"].tap()
                reveal(app.buttons["delete-local-data"], in: app)
                app.buttons["delete-local-data"].tap()
                XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "包括云端已收件")).firstMatch.exists)
                app.buttons["cancel-local-removal"].firstMatch.tap()
            }
            app.terminate()
        }
        let app = launch(state: "onboarding")
        openConnectionOptions(in: app)
        app.buttons["start-synthetic-relay"].tap()
        XCTAssertTrue(app.textFields["relay-offer"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["request-health-authorization"].exists)
    }

    func testFirstSetupThroughAuthorizationAndPairing() {
        let app = launch(state: "onboarding")
        app.buttons["onboarding-title-info"].tap()
        XCTAssertTrue(app.staticTexts["info-text"].label.contains("不提供医疗诊断"))
        app.buttons["close-info"].tap()
        openConnectionOptions(in: app)
        app.buttons["start-setup"].tap()
        for group in ["sleep", "heart", "body"] { toggle("select-\(group)", in: app) }
        XCTAssertFalse(app.switches["select-activity"].isEnabled)
        app.buttons["request-health-authorization"].tap()
        XCTAssertTrue(app.textFields["pairing-server-url"].waitForExistence(timeout: 5))
        fillPairing(in: app)
        assertKeyboardDoesNotCoverSave(in: app)
        capture("首次设置-键盘", app)
        app.buttons["save-pairing-button"].tap()
        XCTAssertTrue(app.buttons["tab-data"].waitForExistence(timeout: 8))
        waitForLabel("上传完成", of: app.staticTexts["sync-result-title"])
        app.buttons["tab-data"].tap()
        XCTAssertEqual(app.staticTexts["data-state-activity"].label, "已请求读取")
        XCTAssertEqual(app.staticTexts["data-state-sleep"].label, "未选择")
        capture("首次设置-完成", app)
    }

    func testCoreNavigationDataAndNativeInfo() {
        let app = launch(state: "status")
        XCTAssertEqual(app.staticTexts["local-pending-value"].label, "0")
        XCTAssertEqual(app.staticTexts["server-backlog-value"].label, "0")
        capture("同步", app)
        app.buttons["sync-data-entry"].tap()
        XCTAssertTrue(app.staticTexts["health-data-title"].exists)
        XCTAssertEqual(app.staticTexts["data-state-body"].label, "暂无可见数据")
        capture("数据", app)
        app.buttons["health-data-title-info"].tap()
        XCTAssertTrue(app.staticTexts["info-text"].label.contains("不代表已获允许"))
        XCTAssertTrue(app.buttons["close-info"].isHittable)
        capture("原生说明浮层", app)
        app.buttons["close-info"].tap()
        app.buttons["tab-settings"].tap()
        XCTAssertTrue(app.buttons["update-pairing"].isHittable)
        reveal(app.buttons["delete-local-data"], in: app)
        XCTAssertTrue(app.buttons["disconnect-sync"].exists)
        capture("设置", app)
    }

    func testPauseResumeAndSyncFeedback() {
        let app = launch(state: "slow-sync")
        app.buttons["tab-settings"].tap()
        toggle("pause-sync-toggle", in: app)
        app.buttons["tab-sync"].tap()
        XCTAssertEqual(app.staticTexts["sync-result-title"].label, "同步已暂停")
        XCTAssertEqual(app.staticTexts["server-backlog-value"].label, "状态未更新")
        capture("暂停", app)
        app.buttons["resume-sync-button"].tap()
        XCTAssertEqual(app.staticTexts["server-backlog-value"].label, "状态未更新")
        app.buttons["manual-sync-button"].tap()
        waitForLabel("正在同步", of: app.staticTexts["sync-result-title"])
        XCTAssertFalse(app.buttons["manual-sync-button"].isEnabled)
        capture("同步中", app)
        waitForLabel("上传完成", of: app.staticTexts["sync-result-title"])
    }

    func testOfflineKeepsQueueAndRetryRecovers() {
        let app = launch(state: "error")
        XCTAssertEqual(app.staticTexts["sync-result-title"].label, "连接中断")
        XCTAssertEqual(app.staticTexts["local-pending-value"].label, "3")
        XCTAssertEqual(app.staticTexts["server-backlog-value"].label, "状态未更新")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "X-Signature")).firstMatch.exists)
        capture("离线", app)
        app.buttons["retry-failed-button"].tap()
        waitForLabel("上传完成", of: app.staticTexts["sync-result-title"])
        XCTAssertEqual(app.staticTexts["local-pending-value"].label, "0")
    }

    func testPausedReadFailureCanResumeThenReviewAuthorization() {
        let app = launch(state: "paused-health-error")
        XCTAssertTrue(app.buttons["resume-sync-button"].isEnabled)
        app.buttons["resume-sync-button"].tap()
        app.buttons["review-authorization-button"].tap()
        XCTAssertTrue(app.buttons["request-health-authorization"].waitForExistence(timeout: 3))
        app.buttons["request-health-authorization"].tap()
        XCTAssertTrue(app.buttons["manual-sync-button"].waitForExistence(timeout: 8))
    }

    func testChangingSelectionKeepsCoreAndReauthorizesAddedGroup() {
        let app = launch(state: "status")
        app.buttons["tab-data"].tap()
        app.buttons["adjust-health-selection"].tap()
        toggle("select-body", in: app)
        app.buttons["request-health-authorization"].tap()
        waitForHittable(app.buttons["adjust-health-selection"])
        XCTAssertEqual(app.staticTexts["data-state-body"].label, "未选择")
        app.buttons["adjust-health-selection"].tap()
        toggle("select-body", in: app)
        app.buttons["request-health-authorization"].tap()
        waitForHittable(app.buttons["adjust-health-selection"])
        XCTAssertEqual(app.staticTexts["data-state-body"].label, "已请求读取")
    }

    func testServerProcessingIsDistinctFromUploadComplete() {
        let app = launch(state: "processing")
        XCTAssertEqual(app.staticTexts["sync-result-title"].label, "服务处理中")
        XCTAssertEqual(app.staticTexts["local-pending-value"].label, "0")
        XCTAssertEqual(app.staticTexts["server-backlog-value"].label, "3")
        capture("服务处理中", app)
    }

    func testTerminalErrorsKeepQueueUntilExplicitRecovery() {
        for state in ["contract", "conflict"] {
            let app = launch(state: state)
            XCTAssertTrue(app.staticTexts["sync-error-text"].exists)
            let retry = app.buttons["retry-failed-button"]
            XCTAssertTrue(retry.isHittable)
            XCTAssertEqual(retry.label, "修复后重试")
            app.buttons["sync-recovery-info"].tap()
            XCTAssertTrue(app.staticTexts["info-text"].label.contains("保留队列"))
            app.buttons["close-info"].tap()
            waitForHittable(retry)
            XCTAssertEqual(app.staticTexts["local-pending-value"].label, "3")
            XCTAssertTrue(app.staticTexts["sync-error-text"].exists)
            capture("修复后重试-\(state)", app)
            retry.tap()
            waitForLabel("上传完成", of: app.staticTexts["sync-result-title"])
            XCTAssertEqual(app.staticTexts["local-pending-value"].label, "0")
            XCTAssertFalse(app.staticTexts["sync-error-text"].exists)
            app.terminate()
        }
    }

    func testTerminalRecoveryIsReachableAtLargestType() {
        let app = launch(state: "contract", largestType: true)
        let retry = app.buttons["retry-failed-button"]
        XCTAssertTrue(retry.isHittable)
        XCTAssertEqual(retry.label, "修复后重试")
        XCTAssertTrue(app.buttons["sync-recovery-info"].isHittable)
        capture("修复后重试-最大字体", app)
        retry.tap()
        waitForLabel("上传完成", of: app.staticTexts["sync-result-title"])
    }

    func testUnrequestedAndPartiallyRequestedGroupsStayInSetup() {
        for state in ["paired-unrequested", "paired-partial-authorization"] {
            let app = launch(state: state)
            XCTAssertTrue(app.staticTexts["paired-awaiting-authorization"].exists)
            XCTAssertFalse(app.buttons["tab-sync"].exists)
            app.buttons["request-health-authorization"].tap()
            XCTAssertTrue(app.buttons["tab-sync"].waitForExistence(timeout: 8))
            app.terminate()
        }
    }

    func testAuthorizationFailureKeepsRequestAndManagementReachable() {
        let app = launch(state: "authorization-error")
        app.buttons["request-health-authorization"].tap()
        XCTAssertTrue(app.staticTexts["authorization-error"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["manual-sync-button"].exists)
        XCTAssertTrue(app.buttons["request-health-authorization"].isEnabled)
        app.buttons["onboarding-data-management"].tap()
        XCTAssertTrue(app.buttons["disconnect-sync"].waitForExistence(timeout: 3))
    }

    func testPairingFailureRetainsNonsecretInputsAndClearsSecret() {
        let app = launch(state: "pairing-error")
        fillPairing(in: app)
        app.buttons["save-pairing-button"].tap()
        XCTAssertTrue(app.staticTexts["pairing-validation-message"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.textFields["pairing-device-id"].value as? String, "synthetic-iphone")
        XCTAssertEqual(app.secureTextFields["pairing-secret"].value as? String, "输入密钥")
        XCTAssertFalse(app.buttons["save-pairing-button"].isEnabled)
        XCTAssertFalse(app.buttons["tab-sync"].exists)
    }

    func testUpdatePairingAndCancelLocalDeletionPreserveCore() {
        let app = launch(state: "status")
        app.buttons["tab-settings"].tap()
        app.buttons["update-pairing"].tap()
        XCTAssertEqual(app.textFields["pairing-server-url"].value as? String, "http://localhost:8000")
        XCTAssertEqual(app.secureTextFields["pairing-secret"].value as? String, "输入密钥")
        app.secureTextFields["pairing-secret"].tap()
        app.secureTextFields["pairing-secret"].typeText("synthetic-replacement")
        app.buttons["save-pairing-button"].tap()
        waitForHittable(app.buttons["update-pairing"])
        reveal(app.buttons["delete-local-data"], in: app)
        app.buttons["delete-local-data"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "未上传数据会丢失")).firstMatch.exists)
        app.buttons["cancel-local-removal"].firstMatch.tap()
        XCTAssertTrue(app.buttons["tab-sync"].exists)
    }

    func testFailedCleanupPausesUntilRetryCompletes() {
        let app = launch(state: "removal-error")
        app.buttons["tab-settings"].tap()
        confirmDeletion(in: app)
        XCTAssertTrue(app.staticTexts["removal-message"].waitForExistence(timeout: 5))
        app.buttons["tab-sync"].tap()
        XCTAssertEqual(app.staticTexts["sync-result-title"].label, "同步已暂停")
        XCTAssertFalse(app.buttons["resume-sync-button"].isEnabled)
        app.buttons["tab-settings"].tap()
        confirmDeletion(in: app)
        XCTAssertTrue(app.buttons["start-family-relay"].waitForExistence(timeout: 5))
        openConnectionOptions(in: app)
        XCTAssertTrue(app.buttons["start-setup"].isEnabled)
    }

    func testDisconnectReturnsToPairingAndCanReconnect() {
        let app = launch(state: "status")
        app.buttons["tab-settings"].tap()
        reveal(app.buttons["disconnect-sync"], in: app)
        app.buttons["disconnect-sync"].tap()
        app.buttons["confirm-local-removal"].firstMatch.tap()
        XCTAssertTrue(app.textFields["pairing-server-url"].waitForExistence(timeout: 5))
        fillPairing(in: app)
        app.buttons["save-pairing-button"].tap()
        XCTAssertTrue(app.buttons["resume-sync-button"].waitForExistence(timeout: 8))
        app.buttons["resume-sync-button"].tap()
        XCTAssertTrue(app.buttons["manual-sync-button"].isEnabled)
    }

    func testUnavailableStorageFailsClosedWithHelp() {
        let app = launch(state: "unavailable")
        XCTAssertTrue(app.staticTexts["production-unavailable-message"].exists)
        XCTAssertFalse(app.buttons["request-health-authorization"].exists)
        XCTAssertFalse(app.buttons["save-pairing-button"].exists)
        XCTAssertFalse(app.buttons["manual-sync-button"].exists)
        app.buttons["storage-unavailable-title-info"].tap()
        XCTAssertTrue(app.staticTexts["info-text"].label.contains("不能授权、连接或同步"))
        app.buttons["close-info"].tap()
        capture("存储不可用", app)
    }

    func testLargestTypeKeepsCoreControlsAndInfoReachable() {
        let app = launch(state: "status", largestType: true)
        XCTAssertGreaterThan(app.staticTexts["sync-result-title"].frame.height, 45)
        XCTAssertTrue(app.buttons["manual-sync-button"].isHittable)
        assertContained(app.buttons["tab-settings"], in: app)
        capture("最大字体-同步", app)
        app.buttons["tab-data"].tap()
        reveal(app.staticTexts["data-state-body"], in: app)
        XCTAssertTrue(app.buttons["adjust-health-selection"].isHittable)
        capture("最大字体-数据", app)
        app.swipeDown()
        app.swipeDown()
        app.buttons["health-data-title-info"].tap()
        XCTAssertTrue(app.buttons["close-info"].isHittable)
        capture("最大字体-说明", app)
        app.buttons["close-info"].tap()
        app.buttons["tab-settings"].tap()
        reveal(app.buttons["delete-local-data"], in: app)
        capture("最大字体-设置", app)
    }

    func testLargestTypePairingWithKeyboardAndBottomSafeArea() {
        let app = launch(state: "pairing-error", largestType: true)
        fillPairing(in: app)
        assertKeyboardDoesNotCoverSave(in: app)
        capture("最大字体-键盘", app)
        app.buttons["save-pairing-button"].tap()
        let error = app.staticTexts["pairing-validation-message"]
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        reveal(error, in: app)
    }

    private func launch(state: String, largestType: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-state", state, "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        if largestType { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] }
        app.launch()
        return app
    }

    private func toggle(_ identifier: String, in app: XCUIApplication) {
        let control = app.switches[identifier]
        reveal(control, in: app)
        control.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
    }

    private func fillPairing(in app: XCUIApplication) {
        for (id, value) in [("pairing-server-url", "http://localhost:8000"), ("pairing-device-id", "synthetic-iphone")] {
            let field = app.textFields[id]
            reveal(field, in: app)
            field.tap()
            field.typeText(value)
            if id == "pairing-device-id" { capture("键盘-设备标识", app) }
        }
        let secret = app.secureTextFields["pairing-secret"]
        reveal(secret, in: app)
        secret.tap()
        secret.typeText("synthetic-only-secret")
    }

    func confirmDeletion(in app: XCUIApplication) {
        reveal(app.buttons["delete-local-data"], in: app)
        app.buttons["delete-local-data"].tap()
        app.buttons["confirm-local-removal"].firstMatch.tap()
    }

    func waitForRM5Removal(in app: XCUIApplication, wasPaired: Bool, timeout: TimeInterval = 8) -> Bool {
        let removed = NSPredicate { _, _ in
            let message = app.staticTexts["removal-message"]
            if message.exists && message.label.hasPrefix("本机操作已完成") { return true }
            let start = app.buttons["start-family-relay"]
            return wasPaired && !app.buttons["tab-settings"].exists
                && start.exists && start.isEnabled && !app.staticTexts["onboarding-removal-error"].exists
        }
        return XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: removed, object: app)], timeout: timeout) == .completed
    }

    private func openConnectionOptions(in app: XCUIApplication) {
        let options = app.buttons["other-connection-methods"]
        XCTAssertTrue(options.waitForExistence(timeout: 5))
        options.tap()
        XCTAssertTrue(app.navigationBars["其他连接方式"].waitForExistence(timeout: 5))
    }

    func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        let form = app.scrollViews.containing(.textField, identifier: "pairing-server-url").firstMatch
        let scroll = form.exists ? form : (app.scrollViews.allElementsBoundByIndex.max { $0.frame.height < $1.frame.height } ?? app.scrollViews.firstMatch)
        for _ in 0..<12 {
            let top = max(scroll.frame.minY, app.navigationBars.firstMatch.exists ? app.navigationBars.firstMatch.frame.maxY : 0)
            let footerIDs = ["save-pairing-button", "request-health-authorization", "manual-sync-button",
                             "adjust-health-selection", "resume-sync-button", "retry-failed-button", "tab-sync"]
            let footerTop = footerIDs.compactMap { id -> CGFloat? in
                let button = app.buttons[id]
                return button.exists && button.isHittable ? button.frame.minY : nil
            }.min() ?? scroll.frame.maxY
            let keyboardTop = app.keyboards.firstMatch.exists ? app.keyboards.firstMatch.frame.minY : scroll.frame.maxY
            let bottom = min(scroll.frame.maxY, footerTop, keyboardTop)
            let center = CGPoint(x: element.frame.midX, y: element.frame.midY)
            if element.isHittable && center.y > top + 12 && center.y < bottom - 12 { return }
            let distance = min(100, (bottom - top) * 0.35)
            let middle = (top + bottom) / 2
            let direction: CGFloat = center.y < top + 12 ? 1 : -1
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let start = origin.withOffset(CGVector(dx: scroll.frame.midX, dy: middle - direction * distance / 2))
            let end = origin.withOffset(CGVector(dx: scroll.frame.midX, dy: middle + direction * distance / 2))
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        capture("无法定位-\(element.identifier)", app)
        XCTAssertTrue(element.isHittable)
    }

    private func assertKeyboardDoesNotCoverSave(in app: XCUIApplication) {
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 3))
        let button = app.buttons["save-pairing-button"]
        XCTAssertTrue(button.isHittable)
        XCTAssertLessThanOrEqual(button.frame.maxY, keyboard.frame.minY + 1)
        assertContained(button, in: app)
    }

    private func assertContained(_ element: XCUIElement, in app: XCUIApplication) {
        XCTAssertTrue(app.windows.firstMatch.frame.contains(element.frame))
    }

    private func waitForHittable(_ element: XCUIElement) {
        expectation(for: NSPredicate(format: "hittable == true"), evaluatedWith: element)
        waitForExpectations(timeout: 8)
    }

    private func waitForLabel(_ label: String, of element: XCUIElement) {
        expectation(for: NSPredicate(format: "label == %@", label), evaluatedWith: element)
        waitForExpectations(timeout: 8)
    }

    func capture(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
