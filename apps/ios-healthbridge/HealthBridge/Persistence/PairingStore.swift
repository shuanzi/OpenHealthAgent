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
    typealias PendingDeviceIDsReader = @Sendable () async -> Set<String>

    let pairingStore: PairingStoring
    let secretStore: SecretStoring
    let pendingDeviceIDs: PendingDeviceIDsReader

    func commit(
        _ configuration: PairingConfiguration,
        secret: Data
    ) async throws {
        let previousConfiguration = pairingStore.load()
        let changesDevice = previousConfiguration?.deviceID != configuration.deviceID
        // Queue ownership survives disconnect in the batches, independently of active pairing.
        let queuedDeviceIDs = await pendingDeviceIDs()
        guard queuedDeviceIDs.allSatisfy({ $0 == configuration.deviceID }) else {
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

// This controls only HealthBridge-owned data. It never writes to HealthKit.
enum BridgeRemovalAction: String, Sendable {
    case disconnect
    case deleteLocal
}

enum BridgeRemovalError: Error { case incompatibleRetry }

final class BridgeRemovalController: @unchecked Sendable {
    private let defaults: UserDefaults
    private let pairing: PairingStoring
    private let secrets: SecretStoring
    private let deleteFiles: @Sendable () async throws -> Void
    private let disconnectAdditional: @Sendable () async throws -> Void
    private static let pendingKey = "privacy.pendingRemoval"
    private static let pausedKey = "privacy.paused"

    init(defaults: UserDefaults = .standard, pairing: PairingStoring,
         secrets: SecretStoring,
         disconnectAdditional: @escaping @Sendable () async throws -> Void = {},
         deleteFiles: @escaping @Sendable () async throws -> Void) {
        self.defaults = defaults
        self.pairing = pairing
        self.secrets = secrets
        self.deleteFiles = deleteFiles
        self.disconnectAdditional = disconnectAdditional
    }

    var hasPendingRemoval: Bool { defaults.string(forKey: Self.pendingKey) != nil }
    var isPaused: Bool { hasPendingRemoval || defaults.bool(forKey: Self.pausedKey) }

    func savePaused(_ paused: Bool) { defaults.set(paused, forKey: Self.pausedKey) }

    func perform(_ requested: BridgeRemovalAction) async throws {
        // A retry cannot silently downgrade a pending deletion to disconnect.
        let action = defaults.string(forKey: Self.pendingKey).flatMap { BridgeRemovalAction(rawValue: $0) } ?? requested
        guard action == requested else { throw BridgeRemovalError.incompatibleRetry }
        savePaused(true)
        defaults.set(action.rawValue, forKey: Self.pendingKey)
        if action == .disconnect { try await disconnectAdditional() }
        if let configuration = pairing.load() {
            try secrets.delete(for: configuration.deviceID)
        }
        // Keep the pairing identifier until deletion succeeds so a failed Keychain deletion can retry.
        if action == .deleteLocal { try await deleteFiles() }
        pairing.clear()
        defaults.removeObject(forKey: Self.pendingKey)
    }
}
