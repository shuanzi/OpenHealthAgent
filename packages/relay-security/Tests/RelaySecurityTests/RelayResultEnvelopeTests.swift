import CryptoKit
import Foundation
import XCTest
@testable import RelaySecurity

final class RelayResultEnvelopeTests: XCTestCase {
    func testPythonVectorAndLocalSeal() throws {
        let fixture = try Fixture()
        let opened = try fixture.open()
        XCTAssertEqual(opened.expiresAt, Date(timeIntervalSince1970: Double(fixture.expiry)))
        XCTAssertEqual(opened.body.completedAt, 1_800_000_000)
        XCTAssertEqual(opened.body.dailyMetrics, [
            RelayResultDay(date: "2027-01-12", stepsX100: 123_400, sleepCentiHours: nil),
            RelayResultDay(date: "2027-01-14", stepsX100: 0, sleepCentiHours: 100)
        ])
        let sealed = try RelayResultEnvelope.seal(opened.body, pairing: fixture.pairing,
                                                  signingKey: fixture.signer, expiresAt: fixture.expiry)
        XCTAssertEqual(try fixture.open(sealed), opened)
        XCTAssertNotEqual(sealed, fixture.envelope)
    }

    func testRejectsWrongRecipientBindingSignatureAndExpiry() throws {
        let fixture = try Fixture()
        XCTAssertThrowsError(try fixture.open(key: Curve25519.KeyAgreement.PrivateKey()))
        XCTAssertThrowsError(try fixture.open(now: Date(timeIntervalSince1970: Double(fixture.expiry))))

        let real = fixture.binding
        for binding in [
            RelayResultBinding(warehouseID: real.warehouseID, deviceID: real.deviceID, epoch: uuid(),
                envelopeID: real.envelopeID, batchID: real.batchID, commitID: real.commitID, envelopeSHA256: real.envelopeSHA256),
            RelayResultBinding(warehouseID: real.warehouseID, deviceID: real.deviceID, epoch: real.epoch,
                envelopeID: real.envelopeID, batchID: real.batchID, commitID: uuid(), envelopeSHA256: real.envelopeSHA256),
            RelayResultBinding(warehouseID: real.warehouseID, deviceID: real.deviceID, epoch: real.epoch,
                envelopeID: real.envelopeID, batchID: real.batchID, commitID: real.commitID,
                envelopeSHA256: String(repeating: "f", count: 64))
        ] {
            XCTAssertThrowsError(try fixture.open(binding: binding))
        }

        var tampered = try CanonicalJSON.object(fixture.envelope)
        tampered["signature"] = RelayEnvelope.base64(Data(repeating: 0, count: 64))
        XCTAssertThrowsError(try fixture.open(CanonicalJSON.encode(tampered)))
        var header = try XCTUnwrap(tampered["header"] as? [String: Any])
        for (field, value) in [("protocol", "oha-relay-v1"), ("result_signing_key_id", uuid())] {
            header[field] = value
            tampered["header"] = header
            // Sign again with the real pinned key to isolate protocol/binding failures.
            tampered.removeValue(forKey: "signature")
            tampered["signature"] = RelayEnvelope.base64(try fixture.signer.signature(
                for: Data("OHA-RELAY-RESULT-ENVELOPE-v1\n".utf8) + CanonicalJSON.encode(tampered)
            ))
            XCTAssertThrowsError(try fixture.open(CanonicalJSON.encode(tampered)))
            header = try XCTUnwrap(CanonicalJSON.object(fixture.envelope)["header"] as? [String: Any])
        }
    }

    func testRejectsInvalidDateAndUnsortedOrNegativeMetrics() throws {
        let fixture = try Fixture()
        let body = try fixture.open().body
        for days in [
            [RelayResultDay(date: "2027-02-29", stepsX100: nil, sleepCentiHours: nil)],
            [RelayResultDay(date: "2027-01-12", stepsX100: -1, sleepCentiHours: nil)],
            Array(body.dailyMetrics.reversed()),
            Array(repeating: body.dailyMetrics[0], count: 2)
        ] {
            XCTAssertThrowsError(try RelayResultEnvelope.seal(
                RelayResultBody(binding: body.binding, completedAt: body.completedAt, dailyMetrics: days),
                pairing: fixture.pairing, signingKey: fixture.signer, expiresAt: fixture.expiry
            ))
        }
    }

    private func uuid() -> String { UUID().uuidString.lowercased() }
}

private struct Fixture {
    let pairing: RelayResultPairing
    let binding: RelayResultBinding
    let key: Curve25519.KeyAgreement.PrivateKey
    let signer: Curve25519.Signing.PrivateKey
    let envelope: Data
    let expiry: Int64

    init() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../fixtures/relay_result_v1_vectors.json")
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let registration = try XCTUnwrap(fixture["pairing"] as? [String: String])
        let fields = Set(RelayResultEnvelope.scopeFields + RelayResultEnvelope.keyFields)
        pairing = try RelayResultPairing(identifiers: registration.filter { fields.contains($0.key) },
                                         recipientPublic: RelayEnvelope.unbase64(registration["result_recipient_public"], length: 32),
                                         signingPublic: RelayEnvelope.unbase64(registration["result_signing_public"], length: 32))
        let receipt = try XCTUnwrap(fixture["receipt"] as? [String: String])
        binding = try RelayResultBinding(
            warehouseID: XCTUnwrap(receipt["warehouse_id"]), deviceID: XCTUnwrap(receipt["device_id"]),
            epoch: XCTUnwrap(receipt["pairing_epoch"]), envelopeID: XCTUnwrap(receipt["envelope_id"]),
            batchID: XCTUnwrap(receipt["batch_id"]), commitID: XCTUnwrap(receipt["commit_id"]),
            envelopeSHA256: XCTUnwrap(receipt["envelope_sha256"])
        )
        key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: RelayEnvelope.unbase64(fixture["recipient_private_b64u"], length: 32))
        signer = try Curve25519.Signing.PrivateKey(rawRepresentation: RelayEnvelope.unbase64(fixture["signing_private_b64u"], length: 32))
        envelope = try RelayEnvelope.unbase64(fixture["envelope_b64u"])
        expiry = try XCTUnwrap(fixture["expires_at"] as? Int64)
    }

    func open(
        _ bytes: Data? = nil, key: Curve25519.KeyAgreement.PrivateKey? = nil,
        binding: RelayResultBinding? = nil, now: Date? = nil
    ) throws -> VerifiedRelayResult {
        try RelayResultEnvelope.open(bytes ?? envelope, pairing: pairing, key: key ?? self.key, binding: binding ?? self.binding,
                                     now: now ?? Date(timeIntervalSince1970: Double(expiry - 1)))
    }
}
