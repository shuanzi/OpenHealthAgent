import Foundation
import RelaySecurity

public struct PhoneResultKeys: Codable, Equatable, Sendable {
    public let recipientKeyID: String
    public let recipientPublic: Data
    public let signingKeyID: String
    public let signingPublic: Data

    public init(recipientKeyID: String, recipientPublic: Data, signingKeyID: String, signingPublic: Data) {
        self.recipientKeyID = recipientKeyID
        self.recipientPublic = recipientPublic
        self.signingKeyID = signingKeyID
        self.signingPublic = signingPublic
    }
}

/// Public, locally verified pairing information. Upload and signing secrets are stored separately.
public struct PhonePairing: Codable, Equatable, Sendable {
    public let origin: URL
    public let warehouseID: String
    public let deviceID: String
    public let epoch: String
    public let recipientKeyID: String
    public let deviceSigningKeyID: String
    public let receiptKeyID: String
    public let uploadPrincipalID: String
    public let uploadKeyID: String
    public let recipientPublic: Data
    public let devicePublic: Data
    public let receiptPublic: Data
    public let resultKeys: PhoneResultKeys?
    public let family: PhoneFamilyBinding?
    public var resultsEnabled: Bool { resultKeys != nil }

    public init(
        origin: URL, warehouseID: String, deviceID: String, epoch: String,
        recipientKeyID: String, deviceSigningKeyID: String, receiptKeyID: String,
        uploadPrincipalID: String, uploadKeyID: String, recipientPublic: Data,
        devicePublic: Data, receiptPublic: Data, resultKeys: PhoneResultKeys? = nil,
        family: PhoneFamilyBinding? = nil,
        allowLoopbackHTTP: Bool = false
    ) throws {
        self.origin = try Self.normalizedOrigin(origin, allowLoopbackHTTP: allowLoopbackHTTP)
        self.warehouseID = warehouseID
        self.deviceID = deviceID
        self.epoch = epoch
        self.recipientKeyID = recipientKeyID
        self.deviceSigningKeyID = deviceSigningKeyID
        self.receiptKeyID = receiptKeyID
        self.uploadPrincipalID = uploadPrincipalID
        self.uploadKeyID = uploadKeyID
        self.recipientPublic = recipientPublic
        self.devicePublic = devicePublic
        self.receiptPublic = receiptPublic
        self.resultKeys = resultKeys
        self.family = family
        try validate(allowLoopbackHTTP: allowLoopbackHTTP)
    }

    public func validate(allowLoopbackHTTP: Bool = false) throws {
        guard try Self.normalizedOrigin(origin, allowLoopbackHTTP: allowLoopbackHTTP) == origin,
              RelayEnvelope.validUUID(uploadPrincipalID), RelayEnvelope.validUUID(uploadKeyID) else {
            throw PhoneOutboxError.invalidPairing
        }
        _ = try cryptoPairing()
        if let family {
            guard !resultsEnabled else { throw PhoneOutboxError.invalidPairing }
            try family.validate()
        }
        if let resultKeys {
            let ids = Set([recipientKeyID, receiptKeyID, deviceSigningKeyID, uploadKeyID,
                           resultKeys.recipientKeyID, resultKeys.signingKeyID])
            let existingKeys = [recipientPublic, receiptPublic, devicePublic]
            guard ids.count == 6, !existingKeys.contains(resultKeys.recipientPublic),
                  !existingKeys.contains(resultKeys.signingPublic) else { throw PhoneOutboxError.invalidPairing }
            _ = try resultPairing(resultKeys)
        }
    }

    public static func normalizedOrigin(_ value: URL, allowLoopbackHTTP: Bool = false) throws -> URL {
        guard value.baseURL == nil,
              var parts = URLComponents(url: value, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), let host = parts.host?.lowercased(),
              let encodedHost = parts.percentEncodedHost,
              encodedHost.lowercased() == host,
              host.range(of: #"^[a-z0-9.-]+$|^\[[a-f0-9:.]+\]$"#, options: .regularExpression) != nil,
              parts.user == nil, parts.password == nil, parts.percentEncodedQuery == nil,
              parts.percentEncodedFragment == nil, ["", "/"].contains(parts.percentEncodedPath),
              parts.port.map({ (1...65535).contains($0) }) ?? true,
              scheme == "https" || (allowLoopbackHTTP && scheme == "http" && host == "127.0.0.1") else {
            throw PhoneOutboxError.invalidPairing
        }
        parts.scheme = scheme
        parts.host = host
        parts.path = ""
        if scheme == "https" && parts.port == 443 { parts.port = nil }
        guard let origin = parts.url else { throw PhoneOutboxError.invalidPairing }
        return origin
    }

    func cryptoPairing() throws -> RelayPairing {
        do {
            return try RelayPairing(
                identifiers: [
                    "warehouse_id": warehouseID, "device_id": deviceID, "pairing_epoch": epoch,
                    "recipient_key_id": recipientKeyID, "device_signing_key_id": deviceSigningKeyID,
                    "receipt_key_id": receiptKeyID
                ],
                recipientPublic: recipientPublic, devicePublic: devicePublic, receiptPublic: receiptPublic
            )
        } catch {
            throw PhoneOutboxError.invalidPairing
        }
    }

    func hasSameOwner(as other: PhonePairing) -> Bool {
        origin == other.origin && warehouseID == other.warehouseID && deviceID == other.deviceID
            && epoch == other.epoch && recipientKeyID == other.recipientKeyID
            && deviceSigningKeyID == other.deviceSigningKeyID && receiptKeyID == other.receiptKeyID
            && recipientPublic == other.recipientPublic && devicePublic == other.devicePublic
            && receiptPublic == other.receiptPublic && resultKeys == other.resultKeys && family == other.family
    }

    func resultPairing(_ keys: PhoneResultKeys) throws -> RelayResultPairing {
        return try RelayResultPairing(identifiers: [
            "warehouse_id": warehouseID, "device_id": deviceID, "pairing_epoch": epoch,
            "result_recipient_key_id": keys.recipientKeyID, "result_signing_key_id": keys.signingKeyID
        ], recipientPublic: keys.recipientPublic, signingPublic: keys.signingPublic)
    }
}

public protocol PhoneKeyAccess: Sendable {
    func saveNew(_ data: Data, warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws
    func load(warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws -> Data
    func delete(warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws
}

public struct PhoneKeychain: PhoneKeyAccess {
    public init() {}

    public func saveNew(_ data: Data, warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws {
        try RelayKeychain(warehouseID: warehouseID).saveNew(data, purpose: purpose, keyID: keyID)
    }

    public func load(warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws -> Data {
        try RelayKeychain(warehouseID: warehouseID).load(purpose: purpose, keyID: keyID)
    }

    public func delete(warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws {
        try RelayKeychain(warehouseID: warehouseID).delete(purpose: purpose, keyID: keyID)
    }
}

public enum PhoneOutboxError: Error, Equatable {
    case storageUnavailable
    case capacity
    case batchTooLarge
    case invalidBatch
    case invalidPairing
    case expiredFamilyInvite
    case pairingRequired
    case ownerMismatch
    case familyRebindOwnerMismatch
    case familyRebindRequiresDisconnect
    case familyUpgradeAwaitingA2
    case credentialUnavailable
    case busy
    case removalPending
    case invalidRelayResponse
    case relayRejected
    case transportUnavailable
}
