import Foundation
import Security

protocol SecretStoring {
    func save(_ secret: Data, for deviceID: String) throws
    func load(for deviceID: String) throws -> Data?
    func delete(for deviceID: String) throws
}

enum KeychainSecretStoreError: Error, Equatable {
    case unexpectedStatus(OSStatus)
    case invalidResult
}

final class KeychainSecretStore: SecretStoring {
    private let service: String

    init(service: String = "local.openhealthagent.HealthBridge.pairing-secret") {
        self.service = service
    }

    func save(_ secret: Data, for deviceID: String) throws {
        let query = baseQuery(for: deviceID)
        let attributes: [CFString: Any] = [
            kSecValueData: secret,
            kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        if status == errSecDuplicateItem {
            try check(
                SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            )
        } else {
            try check(status)
        }
    }

    func load(for deviceID: String) throws -> Data? {
        var query = baseQuery(for: deviceID)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        try check(status)
        guard let data = result as? Data else {
            throw KeychainSecretStoreError.invalidResult
        }
        return data
    }

    func delete(for deviceID: String) throws {
        let status = SecItemDelete(baseQuery(for: deviceID) as CFDictionary)
        if status != errSecItemNotFound {
            try check(status)
        }
    }

    private func baseQuery(for deviceID: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: deviceID,
        ]
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw KeychainSecretStoreError.unexpectedStatus(status)
        }
    }
}
