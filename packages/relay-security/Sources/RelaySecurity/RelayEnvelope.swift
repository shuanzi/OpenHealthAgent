import Foundation
import CryptoKit

public struct RelayPairing {
    public let identifiers: [String: String]
    public let recipientPublic: Data
    public let devicePublic: Data
    public let receiptPublic: Data
    public let revoked: Bool
    public init(identifiers: [String: String], recipientPublic: Data, devicePublic: Data,
                receiptPublic: Data, revoked: Bool = false) throws {
        guard Set(identifiers.keys) == Set(RelayEnvelope.bindingFields + ["receipt_key_id"]),
              identifiers.values.allSatisfy(RelayEnvelope.validUUID),
              [recipientPublic, devicePublic, receiptPublic].allSatisfy({ $0.count == 32 }),
              devicePublic != receiptPublic else {
            throw RelayError.invalidProtocol
        }
        try SigningPublicKeyPolicy.validate(devicePublic)
        try SigningPublicKeyPolicy.validate(receiptPublic)
        self.identifiers=identifiers; self.recipientPublic=recipientPublic
        self.devicePublic=devicePublic; self.receiptPublic=receiptPublic; self.revoked=revoked
    }
}

public enum RelayEnvelope {
    static let bindingFields = ["warehouse_id","device_id","pairing_epoch","recipient_key_id","device_signing_key_id"]
    static let protocolName = "oha-relay-v1"
    static let suiteName = "x25519-hkdf-sha256-chacha20poly1305"
    static let envelopeDomain = Data("OHA-RELAY-ENVELOPE-v1\n".utf8)
    static let receiptDomain = Data("OHA-RELAY-RECEIPT-v1\n".utf8)
    static let hpkeDomain = Data("OHA-RELAY-HPKE-v1\n".utf8)
    public static func validUUID(_ value: String) -> Bool { UUID(uuidString: value)?.uuidString.lowercased() == value }
    public static func base64(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    public static func unbase64(_ value: Any?, length: Int? = nil) throws -> Data {
        guard let text = value as? String, !text.isEmpty,
              text.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil,
              let data = Data(base64Encoded: text.replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/") + String(repeating: "=", count: (4-text.count%4)%4)),
              base64(data)==text, length == nil || data.count == length else { throw RelayError.invalidProtocol }
        return data
    }
    public static func verify(_ raw: Data, pairing: RelayPairing) throws -> [String: Any] {
        guard !pairing.revoked else { throw RelayError.invalidProtocol }
        var env = try CanonicalJSON.object(raw)
        guard Set(env.keys)==Set(["header","enc","ciphertext","signature"]),
              let header=env["header"] as? [String:String],
              Set(header.keys)==Set(bindingFields + ["protocol","suite","batch_id","envelope_id"]),
              header["protocol"]==protocolName, header["suite"]==suiteName,
              bindingFields.allSatisfy({header[$0]==pairing.identifiers[$0]}),
              validUUID(header["batch_id"] ?? ""), validUUID(header["envelope_id"] ?? "") else {
            throw RelayError.invalidProtocol
        }
        _ = try unbase64(env["enc"], length: 32)
        let ct = try unbase64(env["ciphertext"])
        guard (16...524304).contains(ct.count) else { throw RelayError.invalidProtocol }
        let signature = try unbase64(env.removeValue(forKey: "signature"), length: 64)
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: pairing.devicePublic)
        guard key.isValidSignature(signature, for: envelopeDomain + (try CanonicalJSON.encode(env))) else {
            throw RelayError.invalidProtocol
        }
        return env
    }
    public static func seal(batch: [String:Any], pairing: RelayPairing,
                            signingKey: Curve25519.Signing.PrivateKey, envelopeID: String = UUID().uuidString.lowercased()) throws -> Data {
        guard !pairing.revoked, signingKey.publicKey.rawRepresentation == pairing.devicePublic,
              batch["device_id"] as? String == pairing.identifiers["device_id"],
              let batchID=batch["batch_id"] as? String, validUUID(batchID),validUUID(envelopeID) else {
            throw RelayError.invalidProtocol
        }
        var header = pairing.identifiers.filter { bindingFields.contains($0.key) }
        header["protocol"]=protocolName; header["suite"]=suiteName
        header["batch_id"]=batchID; header["envelope_id"]=envelopeID
        var plaintext: [String:Any] = header.filter { ["warehouse_id","device_id","pairing_epoch","batch_id"].contains($0.key) }
        plaintext["batch"]=batch
        let body=try CanonicalJSON.encode(plaintext)
        guard body.count<=524288 else { throw RelayError.invalidProtocol }
        let aad=try CanonicalJSON.encode(header)
        var sender=try HPKE.Sender(recipientKey: Curve25519.KeyAgreement.PublicKey(rawRepresentation: pairing.recipientPublic),
                                   ciphersuite: .Curve25519_SHA256_ChachaPoly, info: hpkeDomain+aad)
        var env: [String:Any] = ["header":header,"enc":base64(sender.encapsulatedKey),
                                "ciphertext":base64(try sender.seal(body,authenticating:aad))]
        env["signature"]=base64(try signingKey.signature(for:envelopeDomain + CanonicalJSON.encode(env)))
        let raw=try CanonicalJSON.encode(env)
        _=try verify(raw,pairing:pairing)
        return raw
    }
    public static func open(_ raw: Data, pairing: RelayPairing, key: Curve25519.KeyAgreement.PrivateKey) throws -> [String:Any] {
        let env=try verify(raw,pairing:pairing)
        guard key.publicKey.rawRepresentation==pairing.recipientPublic,
              let header=env["header"] as? [String:String] else { throw RelayError.invalidProtocol }
        let aad=try CanonicalJSON.encode(header)
        var recipient=try HPKE.Recipient(privateKey:key,ciphersuite:.Curve25519_SHA256_ChachaPoly,
                                         info:hpkeDomain+aad,encapsulatedKey:unbase64(env["enc"],length:32))
        let body=try CanonicalJSON.object(recipient.open(unbase64(env["ciphertext"]),authenticating:aad),limit:524288)
        guard Set(body.keys)==Set(["warehouse_id","device_id","pairing_epoch","batch_id","batch"]),
              ["warehouse_id","device_id","pairing_epoch","batch_id"].allSatisfy({body[$0] as? String==header[$0]}),
              let batch=body["batch"] as? [String:Any], batch["device_id"] as? String==header["device_id"],
              batch["batch_id"] as? String==header["batch_id"] else { throw RelayError.invalidProtocol }
        return body
    }
    static func receiptBinding(_ raw:Data, pairing:RelayPairing) throws -> [String:String] {
        let env=try verify(raw,pairing:pairing)
        guard let h=env["header"] as? [String:String] else { throw RelayError.invalidProtocol }
        var result=h.filter { ["warehouse_id","device_id","pairing_epoch","batch_id","envelope_id"].contains($0.key) }
        result["protocol"]="oha-relay-receipt-v1"; result["status"]="durably_committed"
        result["envelope_sha256"]=SHA256.hash(data:raw).map{String(format:"%02x",$0)}.joined()
        result["receipt_key_id"]=pairing.identifiers["receipt_key_id"]
        return result
    }
    public static func signReceipt(_ raw:Data,pairing:RelayPairing,key:Curve25519.Signing.PrivateKey,commitID:String) throws -> Data {
        guard key.publicKey.rawRepresentation==pairing.receiptPublic, validUUID(commitID) else { throw RelayError.invalidProtocol }
        var body=try receiptBinding(raw,pairing:pairing);body["commit_id"]=commitID
        body["signature"]=base64(try key.signature(for:receiptDomain+CanonicalJSON.encode(body)))
        return try CanonicalJSON.encode(body)
    }
    @discardableResult
    public static func verifyReceipt(_ receipt:Data,envelope:Data,pairing:RelayPairing) throws -> [String: String] {
        guard var body=try CanonicalJSON.object(receipt,limit:8192) as? [String:String] else { throw RelayError.invalidProtocol }
        let expected=try receiptBinding(envelope,pairing:pairing)
        guard Set(body.keys)==Set(expected.keys).union(["commit_id","signature"]),
              expected.allSatisfy({body[$0.key]==$0.value}),validUUID(body["commit_id"] ?? "") else { throw RelayError.invalidProtocol }
        let signature=try unbase64(body.removeValue(forKey:"signature"),length:64)
        let key=try Curve25519.Signing.PublicKey(rawRepresentation:pairing.receiptPublic)
        guard key.isValidSignature(signature,for:receiptDomain+(try CanonicalJSON.encode(body))) else { throw RelayError.invalidProtocol }
        return body
    }
}
