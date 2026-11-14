import CoreFoundation
import CryptoKit
import Foundation

public struct RelayResultPairing {
    public let identifiers: [String: String]
    public let recipientPublic: Data
    public let signingPublic: Data

    public init(identifiers: [String: String], recipientPublic: Data, signingPublic: Data) throws {
        guard Set(identifiers.keys) == Set(RelayResultEnvelope.scopeFields + RelayResultEnvelope.keyFields),
              identifiers.values.allSatisfy(RelayEnvelope.validUUID),
              recipientPublic.count == 32, recipientPublic != signingPublic,
              identifiers["result_recipient_key_id"] != identifiers["result_signing_key_id"] else {
            throw RelayError.invalidProtocol
        }
        _ = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: recipientPublic)
        try SigningPublicKeyPolicy.validate(signingPublic)
        self.identifiers = identifiers
        self.recipientPublic = recipientPublic
        self.signingPublic = signingPublic
    }
}

public struct RelayResultBinding: Codable, Equatable, Sendable {
    public let warehouseID: String
    public let deviceID: String
    public let epoch: String
    public let envelopeID: String
    public let batchID: String
    public let commitID: String
    public let envelopeSHA256: String

    public init(
        warehouseID: String, deviceID: String, epoch: String, envelopeID: String,
        batchID: String, commitID: String, envelopeSHA256: String
    ) {
        self.warehouseID = warehouseID
        self.deviceID = deviceID
        self.epoch = epoch
        self.envelopeID = envelopeID
        self.batchID = batchID
        self.commitID = commitID
        self.envelopeSHA256 = envelopeSHA256
    }

    fileprivate var wireFields: [String: String] {
        ["warehouse_id": warehouseID, "device_id": deviceID, "pairing_epoch": epoch,
         "envelope_id": envelopeID, "batch_id": batchID, "commit_id": commitID,
         "envelope_sha256": envelopeSHA256]
    }

    fileprivate func validate() throws {
        guard [warehouseID, deviceID, epoch, envelopeID, batchID, commitID].allSatisfy(RelayEnvelope.validUUID),
              envelopeSHA256.utf8.count == 64,
              envelopeSHA256.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil else {
            throw RelayError.invalidProtocol
        }
    }
}

public struct RelayResultDay: Equatable, Sendable, Identifiable {
    public let date: String
    public let stepsX100: Int64?
    public let sleepCentiHours: Int64?
    public var id: String { date }

    public init(date: String, stepsX100: Int64?, sleepCentiHours: Int64?) {
        self.date = date
        self.stepsX100 = stepsX100
        self.sleepCentiHours = sleepCentiHours
    }

    fileprivate var wireFields: [String: Any] {
        ["date": date,
         "steps_x100": stepsX100.map { NSNumber(value: $0) } as Any? ?? NSNull(),
         "sleep_centi_hours": sleepCentiHours.map { NSNumber(value: $0) } as Any? ?? NSNull()]
    }
}

public struct RelayResultBody: Equatable, Sendable {
    public let binding: RelayResultBinding
    public let completedAt: Int64
    public let dailyMetrics: [RelayResultDay]

    public init(binding: RelayResultBinding, completedAt: Int64, dailyMetrics: [RelayResultDay]) {
        self.binding = binding
        self.completedAt = completedAt
        self.dailyMetrics = dailyMetrics
    }
}

public struct VerifiedRelayResult: Equatable, Sendable {
    public let body: RelayResultBody
    public let expiresAt: Date
}

public enum RelayResultEnvelope {
    public static let maxBytes = 8_192
    static let scopeFields = ["warehouse_id", "device_id", "pairing_epoch"]
    static let keyFields = ["result_recipient_key_id", "result_signing_key_id"]
    private static let protocolName = "oha-relay-result-v1"
    private static let hpkeDomain = Data("OHA-RELAY-RESULT-HPKE-v1\n".utf8)
    private static let signatureDomain = Data("OHA-RELAY-RESULT-ENVELOPE-v1\n".utf8)
    private static let maxInteger: Int64 = 9_007_199_254_740_991
    private static let dayFields = Set(["date", "steps_x100", "sleep_centi_hours"])

    public static func seal(
        _ body: RelayResultBody, pairing: RelayResultPairing,
        signingKey: Curve25519.Signing.PrivateKey, expiresAt: Int64
    ) throws -> Data {
        guard signingKey.publicKey.rawRepresentation == pairing.signingPublic,
              scopeFields.allSatisfy({ body.binding.wireFields[$0] == pairing.identifiers[$0] }) else {
            throw RelayError.invalidProtocol
        }
        try validate(body, expiresAt: expiresAt)
        var header: [String: Any] = pairing.identifiers
        header["protocol"] = protocolName
        header["suite"] = RelayEnvelope.suiteName
        header["envelope_id"] = body.binding.envelopeID
        header["expires_at"] = expiresAt
        let aad = try CanonicalJSON.encode(header)
        var plaintext: [String: Any] = body.binding.wireFields
        plaintext["completed_at"] = body.completedAt
        plaintext["daily_metrics"] = body.dailyMetrics.map(\.wireFields)
        var sender = try HPKE.Sender(
            recipientKey: Curve25519.KeyAgreement.PublicKey(rawRepresentation: pairing.recipientPublic),
            ciphersuite: .Curve25519_SHA256_ChachaPoly, info: hpkeDomain + aad
        )
        var envelope: [String: Any] = [
            "header": header, "enc": RelayEnvelope.base64(sender.encapsulatedKey),
            "ciphertext": RelayEnvelope.base64(try sender.seal(CanonicalJSON.encode(plaintext), authenticating: aad))
        ]
        envelope["signature"] = RelayEnvelope.base64(try signingKey.signature(
            for: signatureDomain + CanonicalJSON.encode(envelope)
        ))
        let raw = try CanonicalJSON.encode(envelope)
        guard raw.count <= maxBytes else { throw RelayError.invalidProtocol }
        return raw
    }

    public static func open(
        _ raw: Data, pairing: RelayResultPairing, key: Curve25519.KeyAgreement.PrivateKey,
        binding: RelayResultBinding, now: Date
    ) throws -> VerifiedRelayResult {
        try binding.validate()
        var envelope = try CanonicalJSON.object(raw, limit: maxBytes)
        guard Set(envelope.keys) == Set(["header", "enc", "ciphertext", "signature"]),
              let header = envelope["header"] as? [String: Any],
              Set(header.keys) == Set(scopeFields + keyFields + ["protocol", "suite", "envelope_id", "expires_at"]),
              header["protocol"] as? String == protocolName,
              header["suite"] as? String == RelayEnvelope.suiteName,
              pairing.identifiers.allSatisfy({ header[$0.key] as? String == $0.value }),
              scopeFields.allSatisfy({ header[$0] as? String == binding.wireFields[$0] }),
              header["envelope_id"] as? String == binding.envelopeID,
              key.publicKey.rawRepresentation == pairing.recipientPublic else {
            throw RelayError.invalidProtocol
        }
        let expiresAt = try integer(header["expires_at"])
        let expiry = Date(timeIntervalSince1970: Double(expiresAt))
        guard expiresAt > 0, now < expiry else { throw RelayError.invalidProtocol }
        let signature = try RelayEnvelope.unbase64(envelope.removeValue(forKey: "signature"), length: 64)
        let signer = try Curve25519.Signing.PublicKey(rawRepresentation: pairing.signingPublic)
        guard signer.isValidSignature(signature, for: signatureDomain + (try CanonicalJSON.encode(envelope))) else {
            throw RelayError.invalidProtocol
        }
        let aad = try CanonicalJSON.encode(header)
        let enc = try RelayEnvelope.unbase64(envelope["enc"], length: 32)
        let ciphertext = try RelayEnvelope.unbase64(envelope["ciphertext"])
        guard ciphertext.count >= 16 else { throw RelayError.invalidProtocol }
        var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                                           info: hpkeDomain + aad, encapsulatedKey: enc)
        let plaintext = try CanonicalJSON.object(recipient.open(ciphertext, authenticating: aad), limit: maxBytes)
        guard Set(plaintext.keys) == Set(binding.wireFields.keys).union(["completed_at", "daily_metrics"]),
              binding.wireFields.allSatisfy({ plaintext[$0.key] as? String == $0.value }),
              let metrics = plaintext["daily_metrics"] as? [[String: Any]], metrics.count <= 7 else {
            throw RelayError.invalidProtocol
        }
        let days = try metrics.map { day in
            guard Set(day.keys) == dayFields, let date = day["date"] as? String else {
                throw RelayError.invalidProtocol
            }
            return try RelayResultDay(date: date, stepsX100: nullableInteger(day["steps_x100"]),
                                      sleepCentiHours: nullableInteger(day["sleep_centi_hours"]))
        }
        let body = try RelayResultBody(binding: binding, completedAt: integer(plaintext["completed_at"]), dailyMetrics: days)
        try validate(body, expiresAt: expiresAt)
        return VerifiedRelayResult(body: body, expiresAt: expiry)
    }

    private static func validate(_ body: RelayResultBody, expiresAt: Int64) throws {
        try body.binding.validate()
        let dates = body.dailyMetrics.map(\.date)
        guard (1...maxInteger).contains(expiresAt), (1...expiresAt).contains(body.completedAt),
              dates.count <= 7, dates == dates.sorted(), Set(dates).count == dates.count,
              body.dailyMetrics.allSatisfy({
                  validDate($0.date) && [$0.stepsX100, $0.sleepCentiHours].compactMap { $0 }.allSatisfy { (0...maxInteger).contains($0) }
              }) else { throw RelayError.invalidProtocol }
    }

    private static func integer(_ value: Any?) throws -> Int64 {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let integer = Int64(exactly: number.doubleValue), (0...maxInteger).contains(integer) else {
            throw RelayError.invalidProtocol
        }
        return integer
    }

    private static func nullableInteger(_ value: Any?) throws -> Int64? {
        if value is NSNull { return nil }
        return try integer(value)
    }

    private static func validDate(_ value: String) -> Bool {
        guard value.utf8.count == 10,
              value.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"#, options: .regularExpression) != nil else {
            return false
        }
        let parts = value.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return false }
        let (year, month, day) = (parts[0], parts[1], parts[2])
        guard year > 0, (1...12).contains(month), day > 0 else { return false }
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        return day <= [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30][month - 1]
    }
}
