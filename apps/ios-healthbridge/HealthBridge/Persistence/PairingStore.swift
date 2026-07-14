import Foundation

struct PairingConfiguration: Equatable, Sendable {
    let serverURL: URL
    let deviceID: String
}

protocol PairingStoring {
    func save(_ configuration: PairingConfiguration) throws
    func load() -> PairingConfiguration?
    func clear()
}

enum PairingStoreError: Error, Equatable {
    case invalidServerURL
}

final class PairingStore: PairingStoring {
    private enum Key {
        static let serverURL = "pairing.serverURL"
        static let deviceID = "pairing.deviceID"
    }

    private let userDefaults: UserDefaults

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    func save(_ configuration: PairingConfiguration) throws {
        guard LocalServerURLValidator.validate(configuration.serverURL.absoluteString) != nil else {
            throw PairingStoreError.invalidServerURL
        }
        userDefaults.set(configuration.serverURL.absoluteString, forKey: Key.serverURL)
        userDefaults.set(configuration.deviceID, forKey: Key.deviceID)
    }

    func load() -> PairingConfiguration? {
        guard
            let rawServerURL = userDefaults.string(forKey: Key.serverURL),
            let serverURL = LocalServerURLValidator.validate(rawServerURL),
            let deviceID = userDefaults.string(forKey: Key.deviceID),
            !deviceID.isEmpty
        else {
            return nil
        }
        return PairingConfiguration(serverURL: serverURL, deviceID: deviceID)
    }

    func clear() {
        userDefaults.removeObject(forKey: Key.serverURL)
        userDefaults.removeObject(forKey: Key.deviceID)
    }
}

enum SecurePairingCommitError: Error, Equatable {
    case pendingOutboxForPreviousDevice
}

struct SecurePairingCommitter: @unchecked Sendable {
    typealias PendingCounter = @Sendable () async -> Int

    let pairingStore: PairingStoring
    let secretStore: SecretStoring
    let pendingCount: PendingCounter

    func commit(
        _ configuration: PairingConfiguration,
        secret: Data
    ) async throws {
        let previousConfiguration = pairingStore.load()
        let changesDevice = previousConfiguration?.deviceID != configuration.deviceID
        if changesDevice, await pendingCount() > 0 {
            throw SecurePairingCommitError.pendingOutboxForPreviousDevice
        }

        let previousCandidateSecret = try secretStore.load(for: configuration.deviceID)
        let previousDeviceSecret: Data?
        if let previousConfiguration, changesDevice {
            previousDeviceSecret = try secretStore.load(for: previousConfiguration.deviceID)
        } else {
            previousDeviceSecret = nil
        }

        do {
            try secretStore.save(secret, for: configuration.deviceID)
            try pairingStore.save(configuration)
            if let previousConfiguration, changesDevice {
                try secretStore.delete(for: previousConfiguration.deviceID)
            }
        } catch {
            if let previousConfiguration {
                try? pairingStore.save(previousConfiguration)
            } else {
                pairingStore.clear()
            }
            if let previousCandidateSecret {
                try? secretStore.save(previousCandidateSecret, for: configuration.deviceID)
            } else {
                try? secretStore.delete(for: configuration.deviceID)
            }
            if let previousConfiguration, let previousDeviceSecret, changesDevice {
                try? secretStore.save(previousDeviceSecret, for: previousConfiguration.deviceID)
            }
            throw error
        }
    }
}
