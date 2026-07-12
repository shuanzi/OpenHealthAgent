import XCTest
@testable import HealthBridge

final class AppShellTests: XCTestCase {
    @MainActor
    func testRootViewIsConstructibleForOnboardingAndStatus() {
        XCTAssertNotNil(RootView(isOnboardingComplete: false))
        XCTAssertNotNil(RootView(isOnboardingComplete: true))
    }
}
