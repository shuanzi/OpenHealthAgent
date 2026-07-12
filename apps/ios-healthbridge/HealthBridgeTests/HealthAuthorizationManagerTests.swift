import HealthKit
import XCTest
@testable import HealthBridge

final class HealthAuthorizationManagerTests: XCTestCase {
    func testRequestsOnlySelectedCoreReadTypesWithEmptyShareSet() async throws {
        let healthStore = AuthorizationHealthStoreFake()
        let manager = HealthAuthorizationManager(healthStore: healthStore)

        let states = try await manager.request(groups: [.heart, .sleep])

        XCTAssertEqual(healthStore.requestCount, 1)
        XCTAssertTrue(healthStore.requestedShareTypes.isEmpty)
        XCTAssertEqual(
            healthStore.requestedReadIdentifiers,
            Set(
                HealthDataCatalog.readTypes(for: .heart)
                    .union(HealthDataCatalog.readTypes(for: .sleep))
                    .map(\.identifier)
            )
        )
        XCTAssertEqual(states[.heart], .requested)
        XCTAssertEqual(states[.sleep], .requested)
    }

    func testUnavailableHealthDataFailsWithoutRequestingAuthorization() async {
        let healthStore = AuthorizationHealthStoreFake()
        healthStore.isHealthDataAvailable = false
        let manager = HealthAuthorizationManager(healthStore: healthStore)

        do {
            _ = try await manager.request(groups: [.activity])
            XCTFail("Expected HealthKit availability failure")
        } catch {
            XCTAssertEqual(error as? HealthAuthorizationError, .healthDataUnavailable)
        }

        XCTAssertEqual(healthStore.requestCount, 0)
    }

    func testVisibilityStatesDoNotClaimReadPermissionGrantedOrDenied() {
        XCTAssertEqual(
            HealthAuthorizationManager.visibilityState(hasVisibleData: true),
            .dataAvailable
        )
        XCTAssertEqual(
            HealthAuthorizationManager.visibilityState(hasVisibleData: false),
            .noVisibleDataOrCheckSettings
        )

        XCTAssertEqual(
            Set(AuthorizationGroupState.allCases),
            [.notRequested, .requested, .dataAvailable, .noVisibleDataOrCheckSettings, .error]
        )
    }
}

private final class AuthorizationHealthStoreFake: HealthStoreReading {
    var isHealthDataAvailable = true
    private(set) var requestCount = 0
    private(set) var requestedShareTypes: Set<HKSampleType> = []
    private(set) var requestedReadIdentifiers: Set<String> = []

    func requestAuthorization(
        toShare shareTypes: Set<HKSampleType>,
        read readTypes: Set<HKObjectType>
    ) async throws {
        requestCount += 1
        requestedShareTypes = shareTypes
        requestedReadIdentifiers = Set(readTypes.map(\.identifier))
    }

    func anchoredChanges(
        for type: HKSampleType,
        anchor: HKQueryAnchor?
    ) async throws -> AnchoredChanges {
        XCTFail("Authorization must not query HealthKit data")
        throw AuthorizationTestError.unexpectedQuery
    }
}

private enum AuthorizationTestError: Error {
    case unexpectedQuery
}
