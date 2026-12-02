import CoreFoundation
import CryptoKit
import Foundation
import RelaySecurity

public struct PhoneFamilyInvite: Sendable {
    private static let protocolName = "oha-family-pair-v1"
    private static let identifiers = [
        "invite_id", "warehouse_id", "member_id", "pairing_epoch", "device_id",
        "upload_principal_id", "upload_key_id", "recipient_key_id", "receipt_key_id"
    ]
    private static let fields = Set(identifiers + [
        "protocol", "kind", "expires_at", "relay_origin", "upload_secret", "recipient_public", "receipt_public"
    ])

    public let warehouseID: String
    public let uploadSecret: Data
    public var mailbox: PhoneFamilyMailbox? { binding.mailbox }
    let binding: PhoneFamilyBinding
    private let origin: URL
    private let deviceID: String
    private let epoch: String
    private let uploadPrincipalID: String
    private let uploadKeyID: String
    private let recipientKeyID: String
    private let recipientPublic: Data
    private let receiptKeyID: String
    private let receiptPublic: Data
    private let allowLoopbackHTTP: Bool

    public init(text: String, now: Date = Date(), allowLoopbackHTTP: Bool = false) throws {
        let scanned = Data(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        // The invite is a JCS object. Equality to its canonical bytes also rejects
        // duplicate keys, including keys written with JSON escapes.
        let envelope = try CanonicalJSON.object(scanned, limit: 8192)
        let raw: Data
        let object: [String: Any]
        let mailbox: PhoneFamilyMailbox?
        if envelope["protocol"] as? String == PhoneFamilyMailbox.protocolName {
            guard Set(envelope.keys) == ["protocol", "invite", "mailbox"],
                  let invite = envelope["invite"] as? [String: Any],
                  let metadata = envelope["mailbox"] as? [String: Any] else {
                throw PhoneOutboxError.invalidPairing
            }
            object = invite
            raw = try CanonicalJSON.encode(invite)
            mailbox = try PhoneFamilyMailbox(wire: metadata)
        } else {
            object = envelope
            raw = scanned
            mailbox = nil
        }
        guard Set(object.keys) == Self.fields,
              object["protocol"] as? String == Self.protocolName, object["kind"] as? String == "invite",
              let seconds = object["expires_at"] as? NSNumber,
              CFGetTypeID(seconds) != CFBooleanGetTypeID(),
              seconds.doubleValue == Double(seconds.int64Value),
              (1...9_007_199_254_740_991).contains(seconds.int64Value),
              let address = object["relay_origin"] as? String,
              let url = URL(string: address), url.absoluteString == address,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.percentEncodedPath.isEmpty,
              components.scheme?.lowercased() != "http" || components.port != nil else {
            throw PhoneOutboxError.invalidPairing
        }
        let expiresAt = Date(timeIntervalSince1970: seconds.doubleValue)
        guard expiresAt > now else { throw PhoneOutboxError.expiredFamilyInvite }

        var ids: [String: String] = [:]
        for field in Self.identifiers {
            guard let value = object[field] as? String, RelayEnvelope.validUUID(value) else {
                throw PhoneOutboxError.invalidPairing
            }
            ids[field] = value
        }
        guard let inviteID = ids["invite_id"], let warehouseID = ids["warehouse_id"],
              let memberID = ids["member_id"], let epoch = ids["pairing_epoch"],
              let deviceID = ids["device_id"], let principal = ids["upload_principal_id"],
              let uploadKey = ids["upload_key_id"], let recipientKey = ids["recipient_key_id"],
              let receiptKey = ids["receipt_key_id"] else { throw PhoneOutboxError.invalidPairing }
        origin = try PhonePairing.normalizedOrigin(url, allowLoopbackHTTP: allowLoopbackHTTP)
        self.warehouseID = warehouseID
        self.deviceID = deviceID
        self.epoch = epoch
        uploadPrincipalID = principal
        uploadKeyID = uploadKey
        recipientKeyID = recipientKey
        receiptKeyID = receiptKey
        self.allowLoopbackHTTP = allowLoopbackHTTP
        binding = PhoneFamilyBinding(inviteID: inviteID, memberID: memberID,
            inviteSHA256: PhoneRelayHTTP.digest(raw), expiresAt: expiresAt, mailbox: mailbox)
        uploadSecret = try RelayEnvelope.unbase64(object["upload_secret"], length: 32)
        recipientPublic = try RelayEnvelope.unbase64(object["recipient_public"], length: 32)
        receiptPublic = try RelayEnvelope.unbase64(object["receipt_public"], length: 32)
    }

    public func pairing(signingKeyID: String, signingPublic: Data) throws -> PhonePairing {
        try PhonePairing(origin: origin, warehouseID: warehouseID, deviceID: deviceID, epoch: epoch,
            recipientKeyID: recipientKeyID, deviceSigningKeyID: signingKeyID, receiptKeyID: receiptKeyID,
            uploadPrincipalID: uploadPrincipalID, uploadKeyID: uploadKeyID, recipientPublic: recipientPublic,
            devicePublic: signingPublic, receiptPublic: receiptPublic, family: binding,
            allowLoopbackHTTP: allowLoopbackHTTP)
    }
}

public struct PhoneFamilyBinding: Codable, Equatable, Sendable {
    public let inviteID: String
    public let memberID: String
    public let inviteSHA256: String
    public let expiresAt: Date
    public let mailbox: PhoneFamilyMailbox?

    func validate() throws {
        guard RelayEnvelope.validUUID(inviteID), RelayEnvelope.validUUID(memberID),
              inviteSHA256.utf8.count == 64,
              inviteSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              (1...9_007_199_254_740_991).contains(expiresAt.timeIntervalSince1970) else {
            throw PhoneOutboxError.invalidPairing
        }
        try mailbox?.validate()
    }
}

public struct PhoneFamilyResponse: Equatable, Sendable {
    private static let domain = Data("OHA-FAMILY-DEVICE-v1\n".utf8)
    public let json: String
    public let confirmationCode: String

    public init(pairing: PhonePairing, privateKey: Data) throws {
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: privateKey)
        guard key.publicKey.rawRepresentation == pairing.devicePublic else {
            throw PhoneOutboxError.credentialUnavailable
        }
        var object = try Self.fields(for: pairing)
        let proof = try key.signature(for: Self.domain + CanonicalJSON.encode(object))
        object["proof"] = RelayEnvelope.base64(proof)
        self.init(canonical: try CanonicalJSON.encode(object))
    }

    /// Restore the original proof and short code after an interruption.
    public init(pairing: PhonePairing, persistedJSON: Data) throws {
        let raw = try CanonicalJSON.object(persistedJSON, limit: 8192)
        guard var object = raw as? [String: String] else { throw PhoneOutboxError.invalidPairing }
        let proof = try RelayEnvelope.unbase64(object.removeValue(forKey: "proof"), length: 64)
        guard try object == Self.fields(for: pairing) else { throw PhoneOutboxError.invalidPairing }
        let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: pairing.devicePublic)
        guard try publicKey.isValidSignature(proof, for: Self.domain + CanonicalJSON.encode(object)) else {
            throw PhoneOutboxError.invalidPairing
        }
        self.init(canonical: persistedJSON)
    }

    private static func fields(for pairing: PhonePairing) throws -> [String: String] {
        guard let invite = pairing.family else { throw PhoneOutboxError.invalidPairing }
        return [
            "protocol": "oha-family-pair-v1", "kind": "device_response", "invite_id": invite.inviteID,
            "invite_sha256": invite.inviteSHA256, "device_id": pairing.deviceID, "pairing_epoch": pairing.epoch,
            "device_signing_key_id": pairing.deviceSigningKeyID,
            "device_signing_public": RelayEnvelope.base64(pairing.devicePublic)
        ]
    }

    private init(canonical encoded: Data) {
        json = String(decoding: encoded, as: UTF8.self)
        let firstEight = SHA256.hash(data: encoded).prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        confirmationCode = String(format: "%06llu", firstEight % 1_000_000)
    }
}
