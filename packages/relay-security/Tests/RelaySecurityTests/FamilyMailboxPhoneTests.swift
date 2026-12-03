import CryptoKit
import Foundation
import RelaySecurity
import XCTest
@testable import RelayPhone

final class FamilyMailboxPhoneTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 1_900_000_000)

    private struct Vector {
        let raw: [String: Any]
        let invite: PhoneFamilyInvite
        let mailbox: PhoneFamilyMailbox
        let pairing: PhonePairing
        let response: PhoneFamilyResponse

        init() throws {
            let repository = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in
                url.deletingLastPathComponent()
            }
            let url = repository.appendingPathComponent("services/health-server/tests/fixtures/ftue_mailbox_v1.json")
            let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            self.raw = raw
            let payload = try Self.envelope(raw)
            invite = try PhoneFamilyInvite(text: String(decoding: payload, as: UTF8.self), now: FamilyMailboxPhoneTests.now)
            mailbox = try XCTUnwrap(invite.mailbox)
            let response = try XCTUnwrap(raw["device_response"] as? [String: String])
            pairing = try invite.pairing(
                signingKeyID: XCTUnwrap(response["device_signing_key_id"]),
                signingPublic: RelayEnvelope.unbase64(response["device_signing_public"], length: 32))
            self.response = try PhoneFamilyResponse(pairing: pairing, persistedJSON: CanonicalJSON.encode(response))
        }

        static func envelope(_ raw: [String: Any]) throws -> Data {
            try CanonicalJSON.encode([
                "invite": XCTUnwrap(raw["invite"]),
                "mailbox": XCTUnwrap(raw["mailbox"]),
                "protocol": "oha-family-pair-mailbox-v1"
            ])
        }

        func text(_ key: String) throws -> String { try XCTUnwrap(raw[key] as? String) }

        func poll(activation: Any?, status: String = "completed", mailbox: String? = nil) throws -> PhoneHTTPResult {
            let payload: [String: Any] = [
                "status": status, "mailbox_id": mailbox ?? self.mailbox.mailboxID, "expires_at": 1_900_000_600,
                "activation": activation ?? NSNull()
            ]
            // Relay responses are ordinary JSON, so key order and whitespace may vary.
            return try PhoneHTTPResult(status: 200, body: JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]))
        }
    }

    func testSharedPythonVectorAndBackwardCompatibleEnvelope() throws {
        let v = try Vector()
        let keys = v.mailbox.deriveKeys()
        XCTAssertEqual(RelayEnvelope.base64(keys.submitToken), try v.text("submit_token"))
        XCTAssertEqual(RelayEnvelope.base64(keys.aeadKey), try v.text("aead_key"))
        XCTAssertEqual(try String(decoding: v.mailbox.authenticatedData(pairing: v.pairing), as: UTF8.self), try v.text("aad"))
        let nonce = try ChaChaPoly.Nonce(data: RelayEnvelope.unbase64(v.raw["nonce"], length: 12))
        let sealed = try v.mailbox.sealResponse(pairing: v.pairing, response: v.response, nonce: nonce)
        XCTAssertEqual(sealed.responseSHA256, try v.text("response_sha256"))
        XCTAssertEqual(sealed.sealedResponse, try v.text("sealed_response"))
        let message = try v.mailbox.activationMessage(pairing: v.pairing, digest: sealed.responseSHA256)
        XCTAssertEqual(String(decoding: message, as: UTF8.self), try v.text("activation_message"))
        let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: RelayEnvelope.unbase64(v.raw["admin_seed"], length: 32))
        XCTAssertEqual(privateKey.publicKey.rawRepresentation, v.mailbox.adminPublicKey)
        // CryptoKit signing randomizes the proof. Both fixed proofs must verify the exact same message.
        for field in ["activation_signature", "cryptokit_activation_signature"] {
            let signature = try RelayEnvelope.unbase64(v.raw[field], length: 64)
            XCTAssertTrue(privateKey.publicKey.isValidSignature(signature, for: message))
        }
        XCTAssertEqual(v.response.confirmationCode, "079986")

        let naked = try PhoneFamilyInvite(
            text: String(decoding: CanonicalJSON.encode(XCTUnwrap(v.raw["invite"])), as: UTF8.self), now: Self.now)
        XCTAssertNil(naked.mailbox)
        let offlinePairing = try naked.pairing(signingKeyID: v.pairing.deviceSigningKeyID, signingPublic: v.pairing.devicePublic)
        XCTAssertEqual(offlinePairing.family?.inviteSHA256, v.pairing.family?.inviteSHA256)
        XCTAssertEqual(try PhoneFamilyResponse(pairing: offlinePairing, persistedJSON: Data(v.response.json.utf8)), v.response)
        let restored = try JSONDecoder().decode(PhonePairing.self, from: JSONEncoder().encode(v.pairing))
        try restored.validate()
        XCTAssertEqual(restored, v.pairing)
        let legacy = try JSONDecoder().decode(PhonePairing.self, from: JSONEncoder().encode(offlinePairing))
        XCTAssertNil(legacy.family?.mailbox)
        let outer = try String(decoding: Vector.envelope(v.raw), as: UTF8.self)
        let malformed = outer.replacingOccurrences(of: #""admin_key_id":"#, with: #""unused":"extra","admin_key_id":"#)
        XCTAssertThrowsError(try PhoneFamilyInvite(text: malformed, now: Self.now))
    }

    func testNativeBridgeAcceptsOnlyBoundFamilyActivationPayloads() throws {
        let v = try Vector()
        let domain = "OHA-FAMILY-ACTIVATE-v1\n"
        let payload = Data(try v.text("activation_message").utf8)
        let body = try CanonicalJSON.object(Data(payload.dropFirst(domain.utf8.count)))
        func parse(_ payload: Data, purpose: String = "admin") throws -> NativeBridgeRequest {
            let request: [String: Any] = [
                "personal": true, "action": "sign", "purpose": purpose,
                "warehouse_id": v.pairing.warehouseID, "key_id": v.mailbox.adminKeyID,
                "payload": RelayEnvelope.base64(payload),
            ]
            return try NativeBridgeRequest(arguments: ["bridge", "--personal-keychain-bridge"],
                                           data: JSONSerialization.data(withJSONObject: request))
        }
        let accepted = try XCTUnwrap(parse(payload).payload)
        XCTAssertEqual(accepted, payload)
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: RelayEnvelope.unbase64(v.raw["admin_seed"], length: 32))
        let signature = try key.signature(for: accepted)
        let activation = try [
            "device_id": v.pairing.deviceID, "pairing_epoch": v.pairing.epoch,
            "response_sha256": v.text("response_sha256"), "admin_key_id": v.mailbox.adminKeyID,
            "activation_signature": RelayEnvelope.base64(signature),
        ]
        guard case .completed = try PhoneFamilyMailboxClient.decodePoll(
            v.poll(activation: activation), pairing: v.pairing, response: v.response, now: Self.now
        ) else { return XCTFail("Expected verified activation") }

        func reject(_ body: [String: Any]) throws {
            let altered = Data(domain.utf8) + (try CanonicalJSON.encode(body))
            XCTAssertThrowsError(try parse(altered))
        }
        for field in body.keys {
            var missing = body
            missing.removeValue(forKey: field)
            try reject(missing)
        }
        var extra = body
        extra["unexpected"] = true
        try reject(extra)
        for field in ["device_id", "invite_id", "mailbox_id", "pairing_epoch", "warehouse_id"] {
            var altered = body
            altered[field] = "AAAAAAAA-AAAA-4AAA-AAAA-AAAAAAAAAAAA"
            try reject(altered)
            altered[field] = 1
            try reject(altered)
        }
        var wrongWarehouse = body
        wrongWarehouse["warehouse_id"] = "aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa"
        try reject(wrongWarehouse)
        for digest in [String(repeating: "a", count: 63), String(repeating: "A", count: 64),
                       String(repeating: "g", count: 64)] {
            var altered = body
            altered["response_sha256"] = digest
            try reject(altered)
        }
        let encoded = try CanonicalJSON.encode(body)
        XCTAssertThrowsError(try parse(Data("OHA-UNKNOWN-v1\n".utf8) + encoded))
        XCTAssertThrowsError(try parse(Data(domain.utf8) + Data("[]".utf8)))
        XCTAssertThrowsError(try parse(encoded))
        XCTAssertThrowsError(try parse(payload, purpose: "result_signing"))
    }

    func testPollFailsClosedForForgedActivationAndWrongDraft() throws {
        let v = try Vector()
        let proof = try [
            "device_id": v.pairing.deviceID, "pairing_epoch": v.pairing.epoch,
            "response_sha256": v.text("response_sha256"), "admin_key_id": v.mailbox.adminKeyID,
            "activation_signature": v.text("activation_signature")
        ]
        let result = try PhoneFamilyMailboxClient.decodePoll(
            v.poll(activation: proof), pairing: v.pairing, response: v.response, now: Self.now)
        guard case .completed(let verified) = result else { return XCTFail("Expected verified activation") }
        XCTAssertEqual(verified.activationSignature, try v.text("activation_signature"))
        for field in proof.keys {
            var altered = proof
            altered[field] = "invalid"
            XCTAssertThrowsError(try PhoneFamilyMailboxClient.decodePoll(
                v.poll(activation: altered), pairing: v.pairing, response: v.response, now: Self.now))
        }
        for field in ["invite_id", "warehouse_id"] {
            var raw = v.raw
            var invite = try XCTUnwrap(raw["invite"] as? [String: Any])
            invite[field] = UUID().uuidString.lowercased()
            raw["invite"] = invite
            let changed = try PhoneFamilyInvite(text: String(decoding: Vector.envelope(raw), as: UTF8.self), now: Self.now)
            let device = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(0..<32))
            let other = try changed.pairing(signingKeyID: v.pairing.deviceSigningKeyID, signingPublic: device.publicKey.rawRepresentation)
            let otherResponse = try PhoneFamilyResponse(pairing: other, privateKey: device.rawRepresentation)
            var altered = proof
            altered["response_sha256"] = PhoneRelayHTTP.digest(Data(otherResponse.json.utf8))
            XCTAssertThrowsError(try PhoneFamilyMailboxClient.decodePoll(
                v.poll(activation: altered), pairing: other, response: otherResponse, now: Self.now))
        }
        XCTAssertThrowsError(try PhoneFamilyMailboxClient.decodePoll(
            v.poll(activation: proof, mailbox: UUID().uuidString.lowercased()), pairing: v.pairing,
            response: v.response, now: Self.now))
        XCTAssertEqual(try PhoneFamilyMailboxClient.decodePoll(
            v.poll(activation: nil, status: "waiting_device"), pairing: v.pairing, response: v.response, now: Self.now),
            .waitingDevice)
        XCTAssertEqual(try PhoneFamilyMailboxClient.decodePoll(
            v.poll(activation: nil, status: "responded"), pairing: v.pairing, response: v.response, now: Self.now), .responded)
        XCTAssertThrowsError(try PhoneFamilyMailboxClient.decodePoll(
            v.poll(activation: nil), pairing: v.pairing, response: v.response, now: Self.now))
        XCTAssertThrowsError(try PhoneFamilyMailboxClient.decodePoll(
            v.poll(activation: proof), pairing: v.pairing, response: v.response, now: Self.now + 600))
    }

    func testSubmissionPersistsCiphertextForRetryAfterRestart() async throws {
        let vector = try Vector()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = PhoneFamilyMailboxClient(draftDirectory: root)
        let initial = try await first.prepareSubmission(pairing: vector.pairing, response: vector.response, now: Self.now)
        let restored = try JSONDecoder().decode(PhonePairing.self, from: JSONEncoder().encode(vector.pairing))
        let restarted = PhoneFamilyMailboxClient(draftDirectory: root)
        let retry = try await restarted.prepareSubmission(pairing: restored, response: vector.response, now: Self.now)
        XCTAssertEqual(retry, initial)
        try await restarted.discardMailboxSubmission(for: restored)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        let newSubmission = try await restarted.prepareSubmission(pairing: restored, response: vector.response, now: Self.now)
        XCTAssertNotEqual(initial.sealedResponse, newSubmission.sealedResponse)
        XCTAssertEqual(initial.responseSHA256, newSubmission.responseSHA256)
    }

    func testDiscardRemovesInterruptedMailboxWritesWithOrWithoutPublishedSubmission() async throws {
        let v = try Vector()
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let unrelated = root.appendingPathComponent("setup.json")
        try Data().write(to: unrelated)
        let client = PhoneFamilyMailboxClient(draftDirectory: root)
        for published in [false, true] {
            if published {
                _ = try await client.prepareSubmission(pairing: v.pairing, response: v.response, now: Self.now)
            }
            let stage = root.appendingPathComponent(".relay-stage-" + UUID().uuidString.lowercased())
            try Data(v.text("sealed_response").utf8).write(to: stage)
            try await client.discardMailboxSubmission(for: v.pairing)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), [unrelated.lastPathComponent])
        }
    }
}
