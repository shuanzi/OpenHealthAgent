import Foundation

enum HealthSelectionStoreError: Error, Equatable {
    case emptySelection
}

enum BackgroundDeliveryPersistenceState: String, Equatable, Sendable {
    case clean, enabled, disablePending
}

final class HealthSelectionStore: @unchecked Sendable {
    private enum Key {
        static let selectedGroups = "health.selectedGroups"
        static let requestedGroups = "health.requestedGroups"
        static let pendingRelayMode = "health.pendingRelayMode"
        static let familyOnboarding = "health.familyOnboarding"
        static let backgroundDeliveryEligible = "health.backgroundDeliveryEligible"
        static let backgroundDeliveryDisablePending = "health.backgroundDeliveryDisablePending"
        static let backgroundDeliveryState = "health.backgroundDeliveryState"
    }

    private let userDefaults: UserDefaults

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        if userDefaults.object(forKey: Key.backgroundDeliveryEligible) != nil
            || userDefaults.object(forKey: Key.backgroundDeliveryDisablePending) != nil {
            let state = userDefaults.string(forKey: Key.backgroundDeliveryState)
                .flatMap(BackgroundDeliveryPersistenceState.init(rawValue:))
                ?? (userDefaults.bool(forKey: Key.backgroundDeliveryDisablePending) ? .disablePending
                    : userDefaults.bool(forKey: Key.backgroundDeliveryEligible) ? .enabled : .clean)
            setBackgroundDeliveryState(state)
        }
    }

    func clear() {
        let state = backgroundDeliveryState
        userDefaults.removeObject(forKey: Key.selectedGroups)
        userDefaults.removeObject(forKey: Key.requestedGroups)
        savePendingRelayMode(nil)
        saveFamilyOnboarding(false)
        setBackgroundDeliveryState(state == .clean ? .clean : .disablePending)
    }

    var backgroundDeliveryState: BackgroundDeliveryPersistenceState {
        userDefaults.string(forKey: Key.backgroundDeliveryState)
            .flatMap(BackgroundDeliveryPersistenceState.init(rawValue:)) ?? .clean
    }

    var backgroundDeliveryEligible: Bool { backgroundDeliveryState == .enabled }
    var backgroundDeliveryDisablePending: Bool { backgroundDeliveryState == .disablePending }

    func setBackgroundDeliveryState(_ state: BackgroundDeliveryPersistenceState) {
        // Publish the single authoritative state before removing legacy projections.
        if state == .clean { userDefaults.removeObject(forKey: Key.backgroundDeliveryState) }
        else { userDefaults.set(state.rawValue, forKey: Key.backgroundDeliveryState) }
        userDefaults.removeObject(forKey: Key.backgroundDeliveryEligible)
        userDefaults.removeObject(forKey: Key.backgroundDeliveryDisablePending)
    }

    func pendingRelayMode() -> RelayDataMode? {
        userDefaults.string(forKey: Key.pendingRelayMode).flatMap(RelayDataMode.init(rawValue:))
    }

    func savePendingRelayMode(_ mode: RelayDataMode?) {
        if let mode { userDefaults.set(mode.rawValue, forKey: Key.pendingRelayMode) }
        else { userDefaults.removeObject(forKey: Key.pendingRelayMode) }
    }

    var isFamilyOnboarding: Bool { userDefaults.bool(forKey: Key.familyOnboarding) }

    func saveFamilyOnboarding(_ enabled: Bool) {
        if enabled { userDefaults.set(true, forKey: Key.familyOnboarding) }
        else { userDefaults.removeObject(forKey: Key.familyOnboarding) }
    }

    func selectedGroups() -> Set<HealthDataGroup> {
        guard let rawValues = userDefaults.stringArray(forKey: Key.selectedGroups) else {
            return HealthDataGroup.coreGroups
        }
        return Set(rawValues.compactMap(HealthDataGroup.init(rawValue:)))
    }

    func saveSelectedGroups(_ groups: Set<HealthDataGroup>) throws {
        guard !groups.isEmpty else {
            throw HealthSelectionStoreError.emptySelection
        }
        userDefaults.set(groups.map(\.rawValue).sorted(), forKey: Key.selectedGroups)
    }

    func markAuthorizationRequested(_ groups: Set<HealthDataGroup>) {
        let requested = Set(
            userDefaults.stringArray(forKey: Key.requestedGroups) ?? []
        ).union(groups.map(\.rawValue))
        userDefaults.set(requested.sorted(), forKey: Key.requestedGroups)
    }

    func authorizationStates() -> [HealthDataGroup: AuthorizationGroupState] {
        let requested = Set(userDefaults.stringArray(forKey: Key.requestedGroups) ?? [])
        return Dictionary(
            uniqueKeysWithValues: HealthDataGroup.allCases.map { group in
                (group, requested.contains(group.rawValue) ? .requested : .notRequested)
            }
        )
    }
}
