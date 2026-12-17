import Foundation
import Security
import LocalAuthentication

public enum RelayKeyPurpose: String, CaseIterable {
    case warehouse, recipient, receipt, deviceSignature, upload, consumer, worker
    case resultRecipient = "result_recipient"
    case admin
    case resultSigning = "result_signing"
    case dailySigning = "daily_signing"
    case dailyRecipient = "daily_recipient"
}

// The data-protection implementation requires an appropriately signed host on Mac.
// No fallback to login/file keychains, environment variables, or plaintext files.
protocol KeychainAccess {
    func add(_ query: [CFString: Any]) -> OSStatus
    func read(_ query: [CFString: Any]) -> (OSStatus, Data?)
    func delete(_ query: [CFString: Any]) -> OSStatus
}
struct SystemKeychain: KeychainAccess {
    func add(_ query: [CFString: Any]) -> OSStatus { SecItemAdd(query as CFDictionary, nil) }
    func read(_ query: [CFString: Any]) -> (OSStatus, Data?) {
        var result: CFTypeRef?
        let status=SecItemCopyMatching(query as CFDictionary, &result)
        return (status,result as? Data)
    }
    func delete(_ query: [CFString: Any]) -> OSStatus { SecItemDelete(query as CFDictionary) }
}

public final class RelayKeychain {
    private let warehouseID: String
    private let backend: KeychainAccess
    private let accessGroup: String?
    public convenience init(warehouseID: String, accessGroup: String? = nil) throws { try self.init(warehouseID:warehouseID,backend:SystemKeychain(),accessGroup:accessGroup) }
    init(warehouseID: String, backend: KeychainAccess, accessGroup: String? = nil) throws {
        guard RelayEnvelope.validUUID(warehouseID) else { throw RelayError.invalidProtocol }
        self.warehouseID=warehouseID;self.backend=backend;self.accessGroup=accessGroup
    }
    private func query(_ purpose: RelayKeyPurpose, _ keyID: String) throws -> [CFString: Any] {
        guard RelayEnvelope.validUUID(keyID) else { throw RelayError.invalidProtocol }
        let context=LAContext()
        context.interactionNotAllowed=true
        var value:[CFString:Any]=[kSecClass:kSecClassGenericPassword,
                kSecAttrService:"local.openhealthagent.relay.v1."+warehouseID,
                kSecAttrAccount:purpose.rawValue+":"+keyID,
                kSecAttrSynchronizable:false,
                kSecUseDataProtectionKeychain:true,
                kSecUseAuthenticationContext:context]
        if let group=accessGroup { value[kSecAttrAccessGroup]=group }
        return value
    }
    public func saveNew(_ value: Data, purpose: RelayKeyPurpose, keyID: String) throws {
        guard value.count==32 else { throw RelayError.invalidProtocol }
        var q=try query(purpose,keyID)
        q[kSecAttrAccessible]=kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        q[kSecValueData]=value
        let status=backend.add(q)
        // A duplicate must never silently rotate an existing key.
        guard status==errSecSuccess else { throw RelayError.unavailableKeychain(status) }
    }
    public func load(purpose: RelayKeyPurpose, keyID: String) throws -> Data {
        var q=try query(purpose,keyID);q[kSecReturnData]=true;q[kSecMatchLimit]=kSecMatchLimitOne
        let (status,data)=backend.read(q)
        guard status==errSecSuccess else { throw RelayError.unavailableKeychain(status) }
        guard let data=data,data.count==32 else { throw RelayError.invalidProtocol }
        return data
    }
    public func delete(purpose: RelayKeyPurpose, keyID: String) throws {
        // Caller must first satisfy queue-drain/explicit-cleanup policy.
        let status=backend.delete(try query(purpose,keyID))
        guard status==errSecSuccess || status==errSecItemNotFound else { throw RelayError.unavailableKeychain(status) }
    }
}
