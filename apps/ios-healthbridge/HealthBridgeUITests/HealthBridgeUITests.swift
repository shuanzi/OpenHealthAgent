import XCTest

final class HealthBridgeUITests: XCTestCase {
    func testAppLaunchesIntoOnboarding() {
        let app = XCUIApplication()
        app.launch()

        XCTAssertTrue(app.staticTexts["onboarding-title"].waitForExistence(timeout: 5))
    }
}
