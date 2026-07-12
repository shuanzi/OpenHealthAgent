import HealthKit

enum AuthorizationGroupState: String, CaseIterable, Equatable, Sendable {
    case notRequested
    case requested
    case dataAvailable
    case noVisibleDataOrCheckSettings
    case error
}

enum HealthAuthorizationError: Error, Equatable {
    case healthDataUnavailable
}

struct HealthAuthorizationManager {
    private let healthStore: any HealthStoreReading

    init(healthStore: any HealthStoreReading) {
        self.healthStore = healthStore
    }

    func request(
        groups: Set<HealthDataGroup>
    ) async throws -> [HealthDataGroup: AuthorizationGroupState] {
        guard healthStore.isHealthDataAvailable else {
            throw HealthAuthorizationError.healthDataUnavailable
        }

        let selectedTypes = Set(
            groups
                .flatMap { HealthDataCatalog.readTypes(for: $0) }
                .map { $0 as HKObjectType }
        )
        try await healthStore.requestAuthorization(
            toShare: Set<HKSampleType>(),
            read: selectedTypes
        )
        return Dictionary(uniqueKeysWithValues: groups.map { ($0, .requested) })
    }

    static func visibilityState(hasVisibleData: Bool) -> AuthorizationGroupState {
        hasVisibleData ? .dataAvailable : .noVisibleDataOrCheckSettings
    }
}
