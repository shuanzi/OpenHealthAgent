import Foundation

enum HealthSelectionStoreError: Error, Equatable {
    case emptySelection
}

final class HealthSelectionStore: @unchecked Sendable {
    private enum Key {
        static let selectedGroups = "health.selectedGroups"
        static let requestedGroups = "health.requestedGroups"
        static let pendingRelayMode = "health.pendingRelayMode"
        static let familyOnboarding = "health.familyOnboarding"
        static let backgroundDeliveryEligible = "health.backgroundDeliveryEligible"
        static let backgroundDeliveryDisablePending = "health.backgroundDeliveryDisablePending"
    }

    private let userDefaults: UserDefaults

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    func clear() {
        userDefaults.removeObject(forKey: Key.selectedGroups)
        userDefaults.removeObject(forKey: Key.requestedGroups)
        savePendingRelayMode(nil)
        saveFamilyOnboarding(false)
        userDefaults.removeObject(forKey: Key.backgroundDeliveryEligible)
        userDefaults.removeObject(forKey: Key.backgroundDeliveryDisablePending)
    }

    var backgroundDeliveryEligible: Bool { userDefaults.bool(forKey: Key.backgroundDeliveryEligible) }

    func setBackgroundDeliveryEligible(_ enabled: Bool) {
        userDefaults.set(enabled, forKey: Key.backgroundDeliveryEligible)
    }

    var backgroundDeliveryDisablePending: Bool { userDefaults.bool(forKey: Key.backgroundDeliveryDisablePending) }

    func setBackgroundDeliveryDisablePending(_ pending: Bool) {
        userDefaults.set(pending, forKey: Key.backgroundDeliveryDisablePending)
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
