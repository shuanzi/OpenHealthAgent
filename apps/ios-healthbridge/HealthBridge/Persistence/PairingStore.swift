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
