import XCTest
@testable import HealthBridge

final class AppShellTests: XCTestCase {
    @MainActor
    func testRootViewIsConstructibleForOnboardingAndStatus() {
        XCTAssertNotNil(RootView(isOnboardingComplete: false))
        XCTAssertNotNil(RootView(isOnboardingComplete: true))
    }

    func testUnknownOrStaleServerStateDoesNotClaimUploadComplete() {
        var state = SyncViewState(isPaired: true)
        XCTAssertEqual(SyncPresentation(state: state), .ready)
        state.lastSuccessAt = Date()
        XCTAssertEqual(SyncPresentation(state: state), .ready)
        state.serverStatusIsCurrent = true
        XCTAssertEqual(SyncPresentation(state: state), .uploaded)
        state.serverProcessingBacklogCount = 3
        XCTAssertEqual(SyncPresentation(state: state), .processing)
        state.localPendingCount = 2
        XCTAssertEqual(SyncPresentation(state: state), .pending)
        state.errorCategory = .network
        XCTAssertEqual(SyncPresentation(state: state), .failed(.network))
        state.isPaused = true
        XCTAssertEqual(SyncPresentation(state: state), .paused)
        state.isSyncing = true
        XCTAssertEqual(SyncPresentation(state: state), .syncing)
    }
}
