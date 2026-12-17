import CryptoKit
import Foundation

/// A verified daily projection is never persisted in plaintext.
public struct DailyEnvelope: Sendable {
    public struct Reference: Codable, Equatable, Sendable {
        public let revision: Int
        public let sha256: String
    }

    public let policy: Int
    public let reference: Reference
    public let history: Reference?
    public let expiresAt: Date
    public let projection: Data
    public static let currentLimit = 48 * 1024
    public static let historyLimit = 704 * 1024

    private static let ids: Set<String> = ["warehouse_id", "device_id", "pairing_epoch", "grant_id",
                                           "daily_signing_key_id", "daily_recipient_key_id"]

    private struct Header: Decodable {
        let policy_version, revision, issued_at, expires_at: Int
        let history_ref: Reference?
    }

    public static func validateSigningKey(_ key: Data) throws {
        try SigningPublicKeyPolicy.validate(key)
    }

    public static func open(_ raw: Data, slot: String, identifiers: [String: String], signing: Data,
                            recipient: Data, now: Date) throws -> Self {
        let current = slot == "current"
        var object = try CanonicalJSON.object(raw, limit: current ? currentLimit : historyLimit)
        guard current || slot == "history",
              Set(object.keys) == ["header", "enc", "ciphertext", "signature"],
              let header = object["header"] as? [String: Any],
              Set(header.keys) == ids.union(["protocol","suite","slot","revision","policy_version",
                                             "issued_at","expires_at","history_ref"]),
              Set(identifiers.keys) == ids,
              identifiers.allSatisfy({ RelayEnvelope.validUUID($0.value) && header[$0.key] as? String == $0.value }),
              identifiers["daily_signing_key_id"] != identifiers["daily_recipient_key_id"],
              header["protocol"] as? String == "oha-daily-v1",
              header["suite"] as? String == RelayEnvelope.suiteName, header["slot"] as? String == slot else {
            throw RelayError.invalidProtocol
        }
        let aad = try CanonicalJSON.encode(header)
        let h = try JSONDecoder().decode(Header.self, from: aad)
        guard [h.policy_version, h.revision, h.issued_at, h.expires_at].allSatisfy(Self.positive),
              h.issued_at < h.expires_at, h.expires_at - h.issued_at <= (current ? 172800 : 259200),
              Double(h.issued_at) <= now.timeIntervalSince1970 + 300,
              now.timeIntervalSince1970 < Double(h.expires_at) else { throw RelayError.invalidProtocol }
        if let ref = h.history_ref {
            guard current, let wire = header["history_ref"] as? [String:Any],
                  Set(wire.keys) == ["revision","sha256"], positive(ref.revision),
                  ref.sha256.utf8.count == 64,
                  ref.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw RelayError.invalidProtocol
            }
        }
        try validateSigningKey(signing)
        let signature = try RelayEnvelope.unbase64(object.removeValue(forKey: "signature"), length: 64)
        let signer = try Curve25519.Signing.PublicKey(rawRepresentation: signing)
        let signatureInput = Data("OHA-DAILY-ENVELOPE-v1\n".utf8) + (try CanonicalJSON.encode(object))
        guard signer.isValidSignature(signature, for: signatureInput) else { throw RelayError.invalidProtocol }
        let ciphertext = try RelayEnvelope.unbase64(object["ciphertext"])
        let maxPlain = (current ? 32 : 512) * 1024
        guard (16...maxPlain + 16).contains(ciphertext.count) else { throw RelayError.invalidProtocol }
        let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: recipient)
        var receiver = try HPKE.Recipient(privateKey: key, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                                          info: Data("OHA-DAILY-HPKE-v1\n".utf8) + aad,
                                          encapsulatedKey: RelayEnvelope.unbase64(object["enc"], length: 32))
        let projection = try receiver.open(ciphertext, authenticating: aad)
        _ = try CanonicalJSON.object(projection, limit: maxPlain)
        let hash = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
        return Self(policy: h.policy_version, reference: Reference(revision: h.revision, sha256: hash),
                    history: h.history_ref, expiresAt: Date(timeIntervalSince1970: Double(h.expires_at)),
                    projection: projection)
    }

    private static func positive(_ n: Int) -> Bool { (1...9_007_199_254_740_991).contains(n) }
}
