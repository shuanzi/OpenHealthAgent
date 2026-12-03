import CryptoKit
import Foundation
import RelaySecurity

/// The invite pins the owner's admin identity and contains an expiring mailbox secret.
public struct PhoneFamilyMailbox: Codable, Equatable, Sendable {
    static let protocolName = "oha-family-pair-mailbox-v1"
    public let mailboxID: String
    public let adminKeyID: String
    public let adminPublicKey: Data
    private let secret: Data

    init(wire: [String: Any]) throws {
        guard Set(wire.keys) == ["mailbox_id", "mailbox_secret", "admin_key_id", "admin_public_key"],
              let mailboxID = wire["mailbox_id"] as? String,
              let adminKeyID = wire["admin_key_id"] as? String else {
            throw PhoneOutboxError.invalidPairing
        }
        self.mailboxID = mailboxID
        self.adminKeyID = adminKeyID
        secret = try RelayEnvelope.unbase64(wire["mailbox_secret"], length: 32)
        adminPublicKey = try RelayEnvelope.unbase64(wire["admin_public_key"], length: 32)
        try validate()
    }

    func validate() throws {
        guard RelayEnvelope.validUUID(mailboxID), RelayEnvelope.validUUID(adminKeyID),
              secret.count == 32, adminPublicKey.count == 32, adminPublicKey.contains(where: { $0 != 0 }) else {
            throw PhoneOutboxError.invalidPairing
        }
        _ = try Curve25519.Signing.PublicKey(rawRepresentation: adminPublicKey)
    }

    public func deriveKeys() -> (submitToken: Data, aeadKey: Data) {
        let salt = Data(mailboxID.utf8)
        let input = SymmetricKey(data: secret)
        func derive(_ info: String) -> Data {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: input, salt: salt, info: Data(info.utf8),
                                   outputByteCount: 32).withUnsafeBytes { Data($0) }
        }
        return (derive("OHA-MAILBOX-SUBMIT-v1"), derive("OHA-MAILBOX-AEAD-v1"))
    }

    public func authenticatedData(pairing: PhonePairing) throws -> Data {
        let binding = try bound(to: pairing)
        return try CanonicalJSON.encode([
            "expires_at": Int64(binding.expiresAt.timeIntervalSince1970),
            "invite_id": binding.inviteID, "mailbox_id": mailboxID, "pairing_epoch": pairing.epoch,
            "protocol": Self.protocolName, "warehouse_id": pairing.warehouseID
        ])
    }

    public func sealResponse(pairing: PhonePairing, response: PhoneFamilyResponse) throws -> PhoneFamilyMailboxSubmission {
        try sealResponse(pairing: pairing, response: response, nonce: ChaChaPoly.Nonce())
    }

    func sealResponse(
        pairing: PhonePairing, response: PhoneFamilyResponse, nonce: ChaChaPoly.Nonce
    ) throws -> PhoneFamilyMailboxSubmission {
        let plaintext = Data(response.json.utf8)
        _ = try PhoneFamilyResponse(pairing: pairing, persistedJSON: plaintext)
        let aad = try authenticatedData(pairing: pairing)
        let sealed = try ChaChaPoly.seal(plaintext, using: SymmetricKey(data: deriveKeys().aeadKey),
                                        nonce: nonce, authenticating: aad).combined
        guard (29...2048).contains(sealed.count) else { throw PhoneOutboxError.invalidPairing }
        return PhoneFamilyMailboxSubmission(mailboxID: mailboxID, responseSHA256: PhoneRelayHTTP.digest(plaintext),
                                            sealedResponse: RelayEnvelope.base64(sealed))
    }

    func activationMessage(pairing: PhonePairing, digest: String) throws -> Data {
        let binding = try bound(to: pairing)
        let fields = [
            "device_id": pairing.deviceID, "invite_id": binding.inviteID, "mailbox_id": mailboxID,
            "pairing_epoch": pairing.epoch, "response_sha256": digest, "warehouse_id": pairing.warehouseID
        ]
        return try Data("OHA-FAMILY-ACTIVATE-v1\n".utf8) + CanonicalJSON.encode(fields)
    }

    public func verifyActivation(
        _ activation: PhoneFamilyMailboxActivation, pairing: PhonePairing, response: PhoneFamilyResponse
    ) throws {
        let raw = Data(response.json.utf8)
        _ = try PhoneFamilyResponse(pairing: pairing, persistedJSON: raw)
        let digest = PhoneRelayHTTP.digest(raw)
        guard activation.deviceID == pairing.deviceID, activation.pairingEpoch == pairing.epoch,
              activation.adminKeyID == adminKeyID, activation.responseSHA256 == digest else {
            throw PhoneOutboxError.invalidRelayResponse
        }
        let signature = try RelayEnvelope.unbase64(activation.activationSignature, length: 64)
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: adminPublicKey)
        guard try key.isValidSignature(signature, for: activationMessage(pairing: pairing, digest: digest)) else {
            throw PhoneOutboxError.invalidRelayResponse
        }
    }

    private func bound(to pairing: PhonePairing) throws -> PhoneFamilyBinding {
        guard let binding = pairing.family, binding.mailbox == self else { throw PhoneOutboxError.invalidPairing }
        try binding.validate()
        return binding
    }
}

public struct PhoneFamilyMailboxSubmission: Codable, Equatable, Sendable {
    public let mailboxID: String
    public let responseSHA256: String
    public let sealedResponse: String
}

public struct PhoneFamilyMailboxActivation: Equatable, Sendable {
    public let deviceID: String
    public let pairingEpoch: String
    public let responseSHA256: String
    public let adminKeyID: String
    public let activationSignature: String
}

public enum PhoneFamilyMailboxStatus: Equatable, Sendable {
    case waitingDevice
    case responded
    /// The client returns this case only after verifying the owner's signature.
    case completed(PhoneFamilyMailboxActivation)
}

public actor PhoneFamilyMailboxClient {
    private static let submissionFile = "family-mailbox-response.json"
    private let files: PhoneFiles
    private let http: PhoneRelayHTTP

    /// Use the phone controller's protected setup directory, separate from the outbox.
    public init(draftDirectory: URL, resourceTimeout: TimeInterval = 5) {
        files = PhoneFiles(root: draftDirectory)
        http = PhoneRelayHTTP(resourceTimeout: resourceTimeout)
    }

    public func prepareSubmission(
        pairing: PhonePairing, response: PhoneFamilyResponse, now: Date = Date()
    ) throws -> PhoneFamilyMailboxSubmission {
        let (_, mailbox) = try Self.mailbox(for: pairing, now: now)
        try files.discardInterruptedWrites()
        if let data = try files.read(Self.submissionFile, limit: 4096) {
            let saved = try JSONDecoder().decode(PhoneFamilyMailboxSubmission.self, from: data)
            if saved.mailboxID == mailbox.mailboxID {
                let raw = Data(response.json.utf8)
                _ = try PhoneFamilyResponse(pairing: pairing, persistedJSON: raw)
                guard saved.responseSHA256 == PhoneRelayHTTP.digest(raw),
                      try (29...2048).contains(RelayEnvelope.unbase64(saved.sealedResponse).count) else {
                    throw PhoneOutboxError.invalidPairing
                }
                return saved
            }
        }
        let submission = try mailbox.sealResponse(pairing: pairing, response: response)
        try files.write(JSONEncoder().encode(submission), to: Self.submissionFile)
        return submission
    }

    public func discardMailboxSubmission(for pairing: PhonePairing) throws {
        try files.discardInterruptedWrites()
        guard let mailbox = pairing.family?.mailbox,
              let data = try files.read(Self.submissionFile, limit: 4096),
              try JSONDecoder().decode(PhoneFamilyMailboxSubmission.self, from: data).mailboxID == mailbox.mailboxID else {
            return
        }
        try files.remove(Self.submissionFile)
    }

    public func submitMailboxResponse(
        pairing: PhonePairing, response: PhoneFamilyResponse, now: Date = Date()
    ) async throws {
        let (_, mailbox) = try Self.mailbox(for: pairing, now: now)
        let submission = try prepareSubmission(pairing: pairing, response: response, now: now)
        let request = try Self.request(pairing: pairing, mailbox: mailbox, action: "respond", fields: [
            "response_sha256": submission.responseSHA256, "sealed_response": submission.sealedResponse
        ])
        let result = try await http.send(request, limit: 4096)
        try Self.checkStatus(result.status)
        var parser = try StatusJSON(result.body)
        let object = try parser.parse()
        guard Set(object.keys) == ["status"], object["status"]?.string == "responded" else {
            throw PhoneOutboxError.invalidRelayResponse
        }
    }

    public func pollMailboxActivation(
        pairing: PhonePairing, response: PhoneFamilyResponse, now: Date = Date()
    ) async throws -> PhoneFamilyMailboxStatus {
        let (_, mailbox) = try Self.mailbox(for: pairing, now: now)
        let request = try Self.request(pairing: pairing, mailbox: mailbox, action: "poll", fields: [:])
        let result = try await http.send(request, limit: 4096)
        return try Self.decodePoll(result, pairing: pairing, response: response, now: now)
    }

    static func decodePoll(
        _ result: PhoneHTTPResult, pairing: PhonePairing, response: PhoneFamilyResponse, now: Date
    ) throws -> PhoneFamilyMailboxStatus {
        let (binding, mailbox) = try Self.mailbox(for: pairing, now: now)
        try Self.checkStatus(result.status)
        var parser = try StatusJSON(result.body, allowNull: true)
        let object = try parser.parse()
        guard Set(object.keys) == ["status", "mailbox_id", "expires_at", "activation"],
              object["mailbox_id"]?.string == mailbox.mailboxID,
              object["expires_at"]?.integer == Int64(binding.expiresAt.timeIntervalSince1970),
              let status = object["status"]?.string else { throw PhoneOutboxError.invalidRelayResponse }
        if case .null = object["activation"] {
            if status == "waiting_device" { return .waitingDevice }
            if status == "responded" { return .responded }
        }
        guard status == "completed", let activation = object["activation"]?.object,
              Set(activation.keys) == ["device_id", "pairing_epoch", "response_sha256", "admin_key_id", "activation_signature"],
              let deviceID = activation["device_id"]?.string, let epoch = activation["pairing_epoch"]?.string,
              let digest = activation["response_sha256"]?.string, let keyID = activation["admin_key_id"]?.string,
              let signature = activation["activation_signature"]?.string else {
            throw PhoneOutboxError.invalidRelayResponse
        }
        let proof = PhoneFamilyMailboxActivation(deviceID: deviceID, pairingEpoch: epoch, responseSHA256: digest,
                                               adminKeyID: keyID, activationSignature: signature)
        do {
            try mailbox.verifyActivation(proof, pairing: pairing, response: response)
        } catch {
            throw PhoneOutboxError.invalidRelayResponse
        }
        return .completed(proof)
    }

    private static func mailbox(for pairing: PhonePairing, now: Date) throws -> (PhoneFamilyBinding, PhoneFamilyMailbox) {
        guard let binding = pairing.family, let mailbox = binding.mailbox else { throw PhoneOutboxError.invalidPairing }
        try binding.validate()
        guard binding.expiresAt > now else { throw PhoneOutboxError.expiredFamilyInvite }
        return (binding, mailbox)
    }

    private static func request(
        pairing: PhonePairing, mailbox: PhoneFamilyMailbox, action: String, fields: [String: String]
    ) throws -> URLRequest {
        var parts = URLComponents(url: pairing.origin, resolvingAgainstBaseURL: false)
        parts?.path = "/relay/v1/pairing-mailboxes/" + action
        guard let url = parts?.url else { throw PhoneOutboxError.invalidPairing }
        var payload = fields
        payload["mailbox_id"] = mailbox.mailboxID
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = try CanonicalJSON.encode(payload)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue(RelayEnvelope.base64(mailbox.deriveKeys().submitToken), forHTTPHeaderField: "X-OHA-Mailbox-Token")
        return request
    }

    private static func checkStatus(_ status: Int) throws {
        switch status {
        case 200: return
        case 404: throw PhoneOutboxError.expiredFamilyInvite
        case 429: throw PhoneOutboxError.busy
        case 500...599: throw PhoneOutboxError.transportUnavailable
        default: throw PhoneOutboxError.relayRejected
        }
    }
}
