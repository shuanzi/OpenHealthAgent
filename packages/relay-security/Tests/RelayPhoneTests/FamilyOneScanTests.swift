import CryptoKit
import Foundation
import XCTest
import RelaySecurity
@testable import RelayPhone

final class FamilyOneScanTests: XCTestCase {
    func testCombinedResponseUsesIndependentProofAndEntireResponseDigest() throws {
        let f = try OneScanFixture()
        defer { f.clear() }
        let draft = PhoneFamilyDailyDraft(directory: f.draft, keys: f.keys)
        let confirmation = try draft.prepare(pairing: f.pairing, scope: XCTUnwrap(f.invite.dailyScope), now: f.now)
        let response = try PhoneFamilyResponse(pairing: f.pairing, privateKey: f.device.rawRepresentation, dailyResponse: confirmation)
        var fields = try CanonicalJSON.object(Data(response.json.utf8))
        XCTAssertEqual(fields["protocol"] as? String, "oha-family-pair-v2")
        let daily = try XCTUnwrap(fields["daily_response"] as? String)
        XCTAssertFalse(daily.contains("="))
        XCTAssertEqual(try RelayEnvelope.unbase64(daily), Data(confirmation.json.utf8))
        let proof = try RelayEnvelope.unbase64(fields.removeValue(forKey: "proof"), length: 64)
        XCTAssertTrue(try f.device.publicKey.isValidSignature(proof, for: Data("OHA-FAMILY-DEVICE-v2\n".utf8) + CanonicalJSON.encode(fields)))
        XCTAssertEqual(try PhoneFamilyResponse(pairing: f.pairing, persistedJSON: Data(response.json.utf8)), response)
        let sealed = try XCTUnwrap(f.pairing.family?.mailbox).sealResponse(pairing: f.pairing, response: response)
        XCTAssertLessThanOrEqual(try RelayEnvelope.unbase64(sealed.sealedResponse).count, 2048)
        XCTAssertEqual(sealed.responseSHA256, PhoneRelayHTTP.digest(Data(response.json.utf8)))
        fields["daily_response"] = ""
        fields["proof"] = RelayEnvelope.base64(proof)
        XCTAssertThrowsError(try PhoneFamilyResponse(pairing: f.pairing, persistedJSON: CanonicalJSON.encode(fields)))
    }

    func testExplicitSyncOnlyAndV1RemainSeparate() throws {
        let f = try OneScanFixture()
        defer { f.clear() }
        let response = try PhoneFamilyResponse(pairing: f.pairing, privateKey: f.device.rawRepresentation)
        XCTAssertEqual(try CanonicalJSON.object(Data(response.json.utf8))["daily_response"] as? String, "")
        var inner = f.inner
        inner["protocol"] = "oha-family-pair-v1"
        inner.removeValue(forKey: "daily_offer")
        let invite = try PhoneFamilyInvite(text: String(decoding: CanonicalJSON.encode(inner), as: UTF8.self), now: f.now)
        XCTAssertNil(invite.dailyScope)
        let pairing = try invite.pairing(signingKeyID: f.pairing.deviceSigningKeyID, signingPublic: f.device.publicKey.rawRepresentation)
        let legacy = try PhoneFamilyResponse(pairing: pairing, privateKey: f.device.rawRepresentation)
        XCTAssertNil(try CanonicalJSON.object(Data(legacy.json.utf8))["daily_response"])
        XCTAssertThrowsError(try PhoneFamilyResponse(pairing: pairing, privateKey: f.device.rawRepresentation,
            dailyResponse: DailyConfirmation(json: "{}")))
    }

    func testDraftRestartActivationAndIndependentRevocation() async throws {
        let f = try OneScanFixture()
        defer { f.clear() }
        let chosen = DailyScope(groups: ["sleep", "heart"], days: 14, briefs: false, hideScores: true)
        let draft = PhoneFamilyDailyDraft(directory: f.draft, keys: f.keys)
        let first = try draft.prepare(pairing: f.pairing, scope: chosen, now: f.now)
        XCTAssertEqual(try PhoneFamilyDailyDraft(directory: f.draft, keys: f.keys).prepare(pairing: f.pairing, scope: chosen, now: f.now), first)
        let box = PhoneOutbox(root: f.root.appendingPathComponent("outbox"), keys: f.keys)
        try await box.activateFamily(f.pairing, dailyDraftDirectory: f.draft, now: f.now)
        let pending = try await box.dailyEnrollment()
        XCTAssertEqual(pending, .pendingFamily(chosen))
        try await box.activateFamily(f.pairing, dailyDraftDirectory: f.draft, now: f.now)
        try await box.removeDailyAccess()
        let removed = try await box.dailyEnrollment()
        XCTAssertNil(removed)
        let active = try await box.activePairing()
        XCTAssertNotNil(active)
        XCTAssertEqual(f.keys.values.count, 2)
        // Consumed setup cannot restore revoked analysis after another activation call.
        try await box.activateFamily(f.pairing, dailyDraftDirectory: f.draft, now: f.now)
        let stillRemoved = try await box.dailyEnrollment()
        XCTAssertNil(stillRemoved)
    }

    func testCancelOnlyDeletesCandidateDailyKeyAndBriefsRequireFullVisibleScope() throws {
        let f = try OneScanFixture(briefs: true)
        defer { f.clear() }
        let draft = PhoneFamilyDailyDraft(directory: f.draft, keys: f.keys)
        for scope in [DailyScope(groups: ["heart"], days: 60, briefs: true, hideScores: false),
                      DailyScope(groups: f.invite.dailyScope!.groups, days: 60, briefs: true, hideScores: true)] {
            XCTAssertThrowsError(try draft.prepare(pairing: f.pairing, scope: scope, now: f.now))
        }
        _ = try draft.prepare(pairing: f.pairing, scope: XCTUnwrap(f.invite.dailyScope), now: f.now)
        XCTAssertEqual(f.keys.values.count, 3)
        try draft.discard(pairing: f.pairing)
        try draft.discard(pairing: f.pairing)
        XCTAssertEqual(f.keys.values.count, 2)
    }

    func testInterruptedDailyTransferResumesAndCannotReviveAfterRemoval() async throws {
        let f = try OneScanFixture()
        defer { f.clear() }
        let scope = try XCTUnwrap(f.invite.dailyScope)
        let draft = PhoneFamilyDailyDraft(directory: f.draft, keys: f.keys)
        _ = try draft.prepare(pairing: f.pairing, scope: scope, now: f.now)
        let candidate = try Data(contentsOf: f.draft.appendingPathComponent("daily.plist"))
        let boxRoot = f.root.appendingPathComponent("outbox")
        let interrupted = PhoneOutbox(root: boxRoot, keys: f.keys, resultHooks: .init(beforePublishing: { _, path in
            if path.lastPathComponent == "daily.plist" { throw PhoneOutboxError.storageUnavailable }
        })) { _ in throw PhoneOutboxError.transportUnavailable }
        do {
            try await interrupted.activateFamily(f.pairing, dailyDraftDirectory: f.draft, now: f.now)
            XCTFail("expected interrupted analysis handoff")
        } catch PhoneOutboxError.storageUnavailable {}
        let active = try await interrupted.activePairing()
        XCTAssertEqual(active, f.pairing, "analysis failure must leave upload pairing active")
        let resumed = PhoneOutbox(root: boxRoot, keys: f.keys)
        try await resumed.resumeFamilyDailyDraft(directory: f.draft)
        let enrollment = try await resumed.dailyEnrollment()
        XCTAssertEqual(enrollment, .pendingFamily(scope))
        // Simulate a stale setup file left by an interrupted cleanup.
        try PhoneFiles(root: f.draft).write(candidate, to: "daily.plist")
        try await resumed.removeDailyAccess()
        try await resumed.resumeFamilyDailyDraft(directory: f.draft)
        let removed = try await resumed.dailyEnrollment()
        XCTAssertNil(removed)
    }

    func testMissingCandidateKeyCanRecoverBeforeOuterResponseAndRoutingRejectsResponses() throws {
        let f = try OneScanFixture()
        defer { f.clear() }
        let draft = PhoneFamilyDailyDraft(directory: f.draft, keys: f.keys)
        let scope = try XCTUnwrap(f.invite.dailyScope)
        let first = try draft.prepare(pairing: f.pairing, scope: scope, now: f.now)
        let rid = try XCTUnwrap(CanonicalJSON.object(Data(first.json.utf8))["daily_recipient_key_id"] as? String)
        f.keys.values[rid] = nil
        let replacement = try draft.prepare(pairing: f.pairing, scope: scope, now: f.now)
        XCTAssertNotEqual(first, replacement)
        XCTAssertEqual(f.keys.values.count, 3)
        let response = try PhoneFamilyResponse(pairing: f.pairing, privateKey: f.device.rawRepresentation)
        XCTAssertThrowsError(try PhoneMacInvitationKind.identify(response.json))
        XCTAssertEqual(try PhoneMacInvitationKind.identify("{\"protocol\":\"oha-daily-offer-v1\"}"), .daily)
    }
}

private final class OneScanKeys: PhoneKeyAccess, @unchecked Sendable {
    var values: [String: Data] = [:]
    func saveNew(_ data: Data, warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws { values[keyID] = data }
    func load(warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws -> Data {
        guard let data = values[keyID] else { throw RelayError.unavailableKeychain(errSecItemNotFound) }
        return data
    }
    func delete(warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws { values[keyID] = nil }
}

private struct OneScanFixture {
    let now = Date()
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var draft: URL { root.appendingPathComponent("draft") }
    let device = Curve25519.Signing.PrivateKey()
    let keys = OneScanKeys()
    let inner: [String: Any]
    let invite: PhoneFamilyInvite
    let pairing: PhonePairing
    init(briefs: Bool = false) throws {
        func id() -> String { UUID().uuidString.lowercased() }
        func signingPublic() -> String { RelayEnvelope.base64(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation) }
        let secret = Data(repeating: 15, count: 32)
        inner = ["protocol": "oha-family-pair-v2", "kind": "invite", "invite_id": id(), "warehouse_id": id(),
            "member_id": id(), "device_id": id(), "pairing_epoch": id(), "upload_principal_id": id(), "upload_key_id": id(),
            "recipient_key_id": id(), "receipt_key_id": id(), "upload_secret": RelayEnvelope.base64(secret),
            "recipient_public": RelayEnvelope.base64(Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation),
            "receipt_public": signingPublic(), "expires_at": Int(now.timeIntervalSince1970) + 600, "relay_origin": "https://relay.example",
            "daily_offer": ["grant_id": id(), "daily_signing_key_id": id(), "daily_signing_public": signingPublic(),
                "scope": ["groups": ["activity", "body", "heart", "optionalEnhanced", "sleep"], "days": 60, "briefs": briefs, "hide_scores": false]]]
        let outer: [String: Any] = ["protocol": "oha-family-pair-mailbox-v1", "invite": inner,
            "mailbox": ["mailbox_id": id(), "admin_key_id": id(), "admin_public_key": signingPublic(), "mailbox_secret": RelayEnvelope.base64(Data(repeating: 8, count: 32))]]
        invite = try PhoneFamilyInvite(text: String(decoding: CanonicalJSON.encode(outer), as: UTF8.self), now: now)
        pairing = try invite.pairing(signingKeyID: id(), signingPublic: device.publicKey.rawRepresentation)
        try keys.saveNew(secret, warehouseID: pairing.warehouseID, purpose: .upload, keyID: pairing.uploadKeyID)
        try keys.saveNew(device.rawRepresentation, warehouseID: pairing.warehouseID, purpose: .deviceSignature, keyID: pairing.deviceSigningKeyID)
    }
    func clear() { try? FileManager.default.removeItem(at: root) }
}
