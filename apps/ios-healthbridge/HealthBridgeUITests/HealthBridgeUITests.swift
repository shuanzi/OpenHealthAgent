import XCTest

final class HealthBridgeUITests: XCTestCase {
    func testAppLaunchesIntoOnboarding() {
        let app = launch(state: "onboarding")

        XCTAssertTrue(app.staticTexts["onboarding-title"].waitForExistence(timeout: 5))
    }

    func testOnboardingExplainsLocalOnlyAuthorizationAndPairing() {
        let app = launch(state: "onboarding")

        XCTAssertTrue(element("onboarding-value-step", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "不提供诊断")).firstMatch.exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "本地 Server")).firstMatch.exists)
        XCTAssertTrue(element("onboarding-authorization-step", in: app).exists)
        XCTAssertTrue(app.staticTexts["活动与运动"].exists)
        XCTAssertTrue(app.staticTexts["睡眠"].exists)
        XCTAssertTrue(app.staticTexts["心率与体能"].exists)
        XCTAssertTrue(app.staticTexts["身体指标"].exists)
        app.swipeUp()
        app.swipeUp()
        XCTAssertTrue(element("onboarding-pairing-step", in: app).waitForExistence(timeout: 2))
        XCTAssertTrue(app.textFields["pairing-server-url"].exists)
        XCTAssertTrue(app.textFields["pairing-device-id"].exists)
        XCTAssertTrue(app.secureTextFields["pairing-secret"].exists)
        XCTAssertFalse(app.staticTexts["device-secret"].exists)
    }

    func testPairedWithoutAuthorizationRemainsOnAuthorizationOnboarding() {
        let app = launch(state: "paired-unrequested")

        XCTAssertTrue(app.staticTexts["onboarding-title"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["paired-awaiting-authorization"].exists)
        XCTAssertTrue(app.buttons["request-health-authorization"].exists)
        XCTAssertFalse(element("sync-status-title", in: app).exists)
    }

    func testPairedWithOnlySomeSelectedGroupsRequestedRemainsOnAuthorizationOnboarding() {
        let app = launch(state: "paired-partial-authorization")

        XCTAssertTrue(app.staticTexts["onboarding-title"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["paired-awaiting-authorization"].exists)
        XCTAssertTrue(app.buttons["request-health-authorization"].exists)
        XCTAssertFalse(element("sync-status-title", in: app).exists)
    }

    func testStatusShowsDistinctQueuesAndSyncControls() {
        let app = launch(state: "status")

        XCTAssertTrue(element("sync-status-title", in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["本地待上传"].exists)
        XCTAssertTrue(app.staticTexts["Server 待处理"].exists)
        XCTAssertTrue(app.staticTexts["local-pending-value"].exists)
        XCTAssertTrue(app.staticTexts["server-backlog-value"].exists)
        XCTAssertTrue(app.buttons["manual-sync-button"].exists)
        let pauseToggle = app.switches["pause-sync-toggle"]
        XCTAssertTrue(pauseToggle.exists)
        pauseToggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        let pauseState = element("pause-sync-state", in: app)
        XCTAssertTrue(pauseState.waitForExistence(timeout: 2))
        XCTAssertEqual(pauseState.label, "同步已暂停")
    }

    func testErrorStateShowsOnlySanitizedCategory() {
        let app = launch(state: "error")

        XCTAssertTrue(app.staticTexts["sync-error-text"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["sync-error-text"].label, "无法连接本地 Server，请检查同一网络")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "device-secret")).firstMatch.exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "X-Signature")).firstMatch.exists)
    }

    func testProductionUnavailableStateShowsSanitizedStorageFailureAndNoActions() {
        let app = launch(state: "unavailable")

        let message = app.staticTexts["production-unavailable-message"]
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        XCTAssertTrue(message.label.contains("无法打开受保护的本地存储"))
        XCTAssertFalse(app.buttons["request-health-authorization"].exists)
        XCTAssertFalse(app.buttons["save-pairing-button"].exists)
        XCTAssertFalse(app.buttons["manual-sync-button"].exists)
    }

    private func launch(state: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-state", state]
        app.launch()
        return app
    }

    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)[identifier]
    }
}
