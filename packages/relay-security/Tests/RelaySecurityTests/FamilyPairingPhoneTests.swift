import CryptoKit
import Foundation
import RelaySecurity
import Security
import XCTest
@testable import RelayPhone

final class FamilyPairingPhoneTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_900_000_000)
    private let signingID = "00000000-0000-4000-8000-000000000022"
    // Generated independently with Python rfc8785, hashlib and cryptography's Ed25519.
    private let invitation = #"{"device_id":"00000000-0000-4000-8000-000000000005","expires_at":1900000600,"invite_id":"00000000-0000-4000-8000-000000000001","kind":"invite","member_id":"00000000-0000-4000-8000-000000000003","pairing_epoch":"00000000-0000-4000-8000-000000000004","protocol":"oha-family-pair-v1","receipt_key_id":"00000000-0000-4000-8000-000000000009","receipt_public":"Kay64UG8yvCyLhqU000LxzYeUm0L_hLIl5S8kyKWbdc","recipient_key_id":"00000000-0000-4000-8000-000000000008","recipient_public":"eaYx7t4b-cmPEgMs3q3Q56B5OY_HhriMyEbsia-FpRo","relay_origin":"https://relay.example:9443","upload_key_id":"00000000-0000-4000-8000-000000000007","upload_principal_id":"00000000-0000-4000-8000-000000000006","upload_secret":"YGFiY2RlZmdoaWprbG1ub3BxcnN0dXZ3eHl6e3x9fn8","warehouse_id":"00000000-0000-4000-8000-000000000002"}"#
    private let expectedResponse = #"{"device_id":"00000000-0000-4000-8000-000000000005","device_signing_key_id":"00000000-0000-4000-8000-000000000022","device_signing_public":"A6EHv_POEL4dcN0Y50vAmWfk1jCbpQ1fHdyGZBJVMbg","invite_id":"00000000-0000-4000-8000-000000000001","invite_sha256":"a12b9190d2d42f2f57202745661c73a56fdd73e510468eddd00f2d40b00309b2","kind":"device_response","pairing_epoch":"00000000-0000-4000-8000-000000000004","proof":"LofWOiASRyk-mciiYovcJUuHhj52ounC-KMKRgFyBzW_orLE8fmnhNaYPzIFsuacAKuh4RK_hAuaUaPEDVhoDg","protocol":"oha-family-pair-v1"}"#

    func testCanonicalResponseAndLeadingZeroCodeMatchMacVector() throws {
        let (invite, pairing, key) = try fixture()
        XCTAssertEqual(pairing.origin.absoluteString, "https://relay.example:9443")
        XCTAssertEqual(pairing.family?.memberID, "00000000-0000-4000-8000-000000000003")
        XCTAssertEqual(invite.uploadSecret, Data(96..<128))
        XCTAssertFalse(pairing.resultsEnabled)
        let macVector = try PhoneFamilyResponse(pairing: pairing, persistedJSON: Data(expectedResponse.utf8))
        XCTAssertEqual(macVector.json, expectedResponse)
        XCTAssertEqual(macVector.confirmationCode, "079986")
        let response = try PhoneFamilyResponse(pairing: pairing, privateKey: key.rawRepresentation)
        XCTAssertEqual(try PhoneFamilyResponse(pairing: pairing, persistedJSON: Data(response.json.utf8)), response)
        var object = try CanonicalJSON.object(Data(response.json.utf8))
        let proof = try RelayEnvelope.unbase64(object.removeValue(forKey: "proof"), length: 64)
        let signed = Data("OHA-FAMILY-DEVICE-v1\n".utf8) + (try CanonicalJSON.encode(object))
        XCTAssertTrue(key.publicKey.isValidSignature(proof, for: signed))
        object["invite_sha256"] = String(repeating: "0", count: 64)
        let tampered = Data("OHA-FAMILY-DEVICE-v1\n".utf8) + (try CanonicalJSON.encode(object))
        XCTAssertFalse(key.publicKey.isValidSignature(proof, for: tampered))
        object["proof"] = RelayEnvelope.base64(proof)
        XCTAssertThrowsError(try PhoneFamilyResponse(pairing: pairing, persistedJSON: CanonicalJSON.encode(object)))

        let changed = invitation.replacingOccurrences(of: "relay.example", with: "other.example")
        let modified = try PhoneFamilyInvite(text: changed, now: now)
        let other = try modified.pairing(signingKeyID: signingID, signingPublic: key.publicKey.rawRepresentation)
        XCTAssertNotEqual(other.family?.inviteSHA256, pairing.family?.inviteSHA256)
        XCTAssertThrowsError(try PhoneFamilyResponse(pairing: other, persistedJSON: Data(response.json.utf8)))
        XCTAssertThrowsError(try PhoneFamilyResponse(pairing: pairing,
                                                      privateKey: Curve25519.Signing.PrivateKey().rawRepresentation))
    }

    func testRejectsExpiredMalformedUnknownAndDuplicateInvitationFields() throws {
        XCTAssertThrowsError(try PhoneFamilyInvite(text: invitation, now: now + 600)) {
            XCTAssertEqual($0 as? PhoneOutboxError, .expiredFamilyInvite)
        }
        let invalid = [
            invitation.replacingOccurrences(of: #"{"device_id""#, with: #"{"device_id":"x","device_id""#),
            invitation.replacingOccurrences(of: #"{"device_id""#, with: #"{"device\u005fid":"x","device_id""#),
            invitation.replacingOccurrences(of: #"{"device_id""#, with: #"{"unknown":"x","device_id""#),
            invitation.replacingOccurrences(of: #"1900000600"#, with: #"1900000600.5"#),
            invitation.replacingOccurrences(of: #"1900000600"#, with: #"true"#),
            invitation.replacingOccurrences(of: "00000000-0000-4000-8000-000000000003", with: "not-a-member-id"),
            invitation.replacingOccurrences(of: "e3x9fn8", with: "e3x9fn8="),
            invitation.replacingOccurrences(of: "9443", with: "9443/"),
            invitation.replacingOccurrences(of: "9443", with: "9443?q=1"),
            invitation.replacingOccurrences(of: "9443", with: "9443#fragment"),
            invitation.replacingOccurrences(of: "https://", with: "https://user@"),
            expectedResponse
        ]
        for text in invalid {
            XCTAssertThrowsError(try PhoneFamilyInvite(text: text, now: now))
        }
        let loopback = invitation.replacingOccurrences(of: "https://relay.example", with: "http://127.0.0.1")
        XCTAssertThrowsError(try PhoneFamilyInvite(text: loopback, now: now))
        XCTAssertNoThrow(try PhoneFamilyInvite(text: loopback, now: now, allowLoopbackHTTP: true))
        let noPort = loopback.replacingOccurrences(of: ":9443", with: "")
        XCTAssertThrowsError(try PhoneFamilyInvite(text: noPort, now: now, allowLoopbackHTTP: true))
    }

    func testFamilyUploadsPollsAndReleasesOnA2WithoutQueryingResults() async throws {
        let (invite, pairing, key) = try fixture()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = FamilyTestKeys()
        try keys.saveNew(invite.uploadSecret, warehouseID: pairing.warehouseID, purpose: .upload, keyID: pairing.uploadKeyID)
        try keys.saveNew(key.rawRepresentation, warehouseID: pairing.warehouseID, purpose: .deviceSignature,
                         keyID: pairing.deviceSigningKeyID)
        let relay = FamilyTestRelay(pairing: pairing, now: now)
        let batch = "00000000-0000-4000-8000-000000000033"
        let interrupted = PhoneOutbox(root: root, keys: keys, fileHooks: .init(beforeRemoving: { url in
            if url.lastPathComponent == batch + ".plist" { throw PhoneOutboxError.storageUnavailable }
        }), send: { try await relay.send($0) })
        try await interrupted.activateFamily(pairing)
        let requestCountBeforeUpload = await relay.paths.count
        XCTAssertEqual(requestCountBeforeUpload, 0)
        let body = try CanonicalJSON.encode(["batch_id": batch, "device_id": pairing.deviceID])
        _ = try await interrupted.enqueue(batch: body, checkpoint: nil, now: now)
        let a1 = try await interrupted.synchronize(now: now)
        XCTAssertEqual(a1.awaitingMac, 1)
        XCTAssertEqual(a1.committedCount, 0)
        XCTAssertNotNil(a1.lastSyncedAt)
        let resultsAfterA1 = try await interrupted.processingResults(refresh: true)
        XCTAssertNil(resultsAfterA1)

        do {
            _ = try await interrupted.synchronize(now: now + 61)
            XCTFail("The simulated interruption should leave the acknowledged batch on disk")
        } catch let error as PhoneOutboxError {
            XCTAssertEqual(error, .storageUnavailable)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(batch + ".plist").path))
        let reopened = PhoneOutbox(root: root, keys: keys, send: { try await relay.send($0) })
        let a2 = try await reopened.synchronize(now: now + 62)
        XCTAssertEqual(a2.committedCount, 1)
        XCTAssertEqual(a2.unconfirmedCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(batch + ".plist").path))
        let resultsAfterA2 = try await reopened.processingResults(refresh: true)
        XCTAssertNil(resultsAfterA2)
        let paths = await relay.paths
        XCTAssertEqual(paths.count, 2)
        XCTAssertEqual(paths.first, "/relay/v1/envelopes")
        XCTAssertTrue(paths.last?.hasPrefix("/relay/v1/envelopes/") == true)
        XCTAssertFalse(paths.contains { $0.hasSuffix("/result") })
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathExtension("results").path))
    }

    func testInactiveFamilyRebindResendsPendingAndA1BatchesUnderNewGeneration() async throws {
        for collectedA1 in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let keys = FamilyTestKeys()
            let recipient = Curve25519.KeyAgreement.PrivateKey()
            let first = try registeredPairing(keys: keys, overrides: ["recipient_public": RelayEnvelope.base64(recipient.publicKey.rawRepresentation)])
            let second = try registeredPairing(keys: keys, overrides: [
                "recipient_public": RelayEnvelope.base64(recipient.publicKey.rawRepresentation),
                "pairing_epoch": UUID().uuidString.lowercased()
            ])
            let oldRelay = FamilyTestRelay(pairing: first, now: now)
            let outbox = PhoneOutbox(root: root, keys: keys, send: { try await oldRelay.send($0) })
            try await outbox.activateFamily(first)
            let id = UUID().uuidString.lowercased()
            let batch = try CanonicalJSON.encode(["batch_id": id, "device_id": first.deviceID, "sample": "fixture"])
            let checkpoint = collectedA1 ? nil : Data([1, 2, 3])
            try await outbox.enqueue(batch: batch, checkpoint: checkpoint, now: now)
            if collectedA1 {
                let snapshot = try await outbox.synchronize(now: now)
                XCTAssertEqual(snapshot.awaitingMac, 1)
            }
            let original = try storedEntry(id, in: root)
            try await outbox.disconnect()
            XCTAssertThrowsError(try keys.load(warehouseID: first.warehouseID, purpose: .upload, keyID: first.uploadKeyID))
            XCTAssertNoThrow(try keys.load(warehouseID: first.warehouseID, purpose: .deviceSignature, keyID: first.deviceSigningKeyID))

            let relay = FamilyTestRelay(pairing: second, now: now)
            let reopened = PhoneOutbox(root: root, keys: keys, send: { try await relay.send($0) })
            XCTAssertFalse(reopened.initialIsActive)
            XCTAssertEqual(reopened.initialOwner, first)
            try await reopened.activateFamily(second, now: now + 1)
            let renewed = try storedEntry(id, in: root)
            XCTAssertEqual(renewed["batch"] as? Data, batch)
            XCTAssertEqual(renewed["checkpoint"] as? Data, checkpoint)
            XCTAssertNotEqual(renewed["envelopeID"] as? String, original["envelopeID"] as? String)
            let wire = try XCTUnwrap(renewed["envelope"] as? Data)
            let plaintext = try RelayEnvelope.open(wire, pairing: second.cryptoPairing(), key: recipient)
            XCTAssertEqual(plaintext["pairing_epoch"] as? String, second.epoch)
            XCTAssertEqual(try CanonicalJSON.encode(XCTUnwrap(plaintext["batch"])), batch)

            let afterActivationRestart = PhoneOutbox(root: root, keys: keys, send: { try await relay.send($0) })
            XCTAssertTrue(afterActivationRestart.initialIsActive)
            XCTAssertEqual(afterActivationRestart.initialOwner, second)
            XCTAssertThrowsError(try keys.load(warehouseID: first.warehouseID, purpose: .deviceSignature, keyID: first.deviceSigningKeyID))
            let pending = try await afterActivationRestart.snapshot()
            XCTAssertEqual(pending.pendingUpload, 1)
            XCTAssertEqual(pending.awaitingMac, 0)
            if checkpoint != nil { try await afterActivationRestart.markCheckpointCommitted(id) }
            let a1 = try await afterActivationRestart.synchronize(now: now + 2)
            XCTAssertEqual(a1.awaitingMac, 1)
            let a2 = try await afterActivationRestart.synchronize(now: now + 63)
            XCTAssertEqual(a2.committedCount, 1)
            XCTAssertEqual(a2.unconfirmedCount, 0)
            let paths = await relay.paths
            XCTAssertEqual(paths, ["/relay/v1/envelopes", "/relay/v1/envelopes/" + (try XCTUnwrap(renewed["envelopeID"] as? String))])
        }
    }

    func testInterruptedFamilyRebindKeepsInactiveOwnerAndResumesOnlyUnfinishedEntries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = FamilyTestKeys()
        let first = try registeredPairing(keys: keys)
        let second = try registeredPairing(keys: keys, overrides: ["pairing_epoch": UUID().uuidString.lowercased()])
        let ids = [UUID().uuidString.lowercased(), UUID().uuidString.lowercased()].sorted()
        let oldOutbox = PhoneOutbox(root: root, keys: keys)
        try await oldOutbox.activateFamily(first)
        for id in ids {
            let batch = try CanonicalJSON.encode(["batch_id": id, "device_id": first.deviceID])
            try await oldOutbox.enqueue(batch: batch, checkpoint: nil, now: now)
        }
        let before = try ids.map { try storedEntry($0, in: root) }
        try await oldOutbox.disconnect()
        let interrupted = PhoneOutbox(root: root, keys: keys, fileHooks: .init(beforePublishing: { _, path in
            if path.lastPathComponent == ids[1] + ".plist" { throw PhoneOutboxError.storageUnavailable }
        }), send: { _ in throw PhoneOutboxError.relayRejected })
        do {
            try await interrupted.activateFamily(second, now: now)
            XCTFail("Expected the second envelope rewrite to fail")
        } catch PhoneOutboxError.storageUnavailable {}
        let partial = try ids.map { try storedEntry($0, in: root) }
        XCTAssertNotEqual(partial[0]["envelopeID"] as? String, before[0]["envelopeID"] as? String)
        XCTAssertEqual(partial[1]["envelopeID"] as? String, before[1]["envelopeID"] as? String)

        let reopened = PhoneOutbox(root: root, keys: keys)
        XCTAssertFalse(reopened.initialIsActive)
        XCTAssertEqual(reopened.initialOwner, first)
        for field in ["warehouse_id", "device_id", "member_id"] {
            let unrelated = try registeredPairing(keys: keys, overrides: [field: UUID().uuidString.lowercased()])
            do {
                try await reopened.requireFamilyDraft(unrelated)
                XCTFail("Expected to reject a change to \(field)")
            } catch PhoneOutboxError.familyRebindOwnerMismatch {}
        }
        try await reopened.activateFamily(second, now: now + 1)
        let active = try await reopened.activePairing()
        XCTAssertEqual(active, second)
        let final = try ids.map { try storedEntry($0, in: root) }
        XCTAssertEqual(final[0]["envelopeID"] as? String, partial[0]["envelopeID"] as? String)
        XCTAssertNotEqual(final[1]["envelopeID"] as? String, partial[1]["envelopeID"] as? String)
        XCTAssertEqual(final.map { $0["batch"] as? Data }, before.map { $0["batch"] as? Data })
    }

    func testLegacyResultsPairingUpgradesAfterA2AndRemovesOldResultState() async throws {
        for interruptedRemoval in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let resultRoot = root.appendingPathExtension("results")
            defer {
                try? FileManager.default.removeItem(at: root)
                try? FileManager.default.removeItem(at: resultRoot)
            }
            let keys = FamilyTestKeys()
            let (old, secret) = try legacyPairing(keys: keys)
            let resultKeys = try XCTUnwrap(old.resultKeys)
            let relay = FamilyTestRelay(pairing: old, now: now)
            let oldBatch = UUID().uuidString.lowercased()
            let outbox = PhoneOutbox(root: root, keys: keys, fileHooks: .init(beforeRemoving: { url in
                if interruptedRemoval && url.lastPathComponent == oldBatch + ".plist" {
                    throw PhoneOutboxError.storageUnavailable
                }
            }), send: { try await relay.send($0) })
            try await outbox.activate(old, uploadKey: secret, now: now)
            try await outbox.enqueue(batch: CanonicalJSON.encode(["batch_id": oldBatch, "device_id": old.deviceID]),
                                     checkpoint: nil, now: now)
            let oldA1 = try await outbox.synchronize(now: now)
            XCTAssertEqual(oldA1.awaitingMac, 1)
            if interruptedRemoval {
                await expectError(.storageUnavailable) { _ = try await outbox.synchronize(now: self.now + 61) }
                XCTAssertNotNil(try storedEntry(oldBatch, in: root)["verifiedReceipt"] as? Data)
            } else {
                _ = try await outbox.synchronize(now: now + 61)
            }
            let drained = try await outbox.snapshot()
            XCTAssertEqual(drained.unconfirmedCount, 0)
            XCTAssertNotNil(drained.lastCommittedAt)
            let results = PhoneResultStore(root: resultRoot, hooks: .init())
            XCTAssertEqual(try results.load(for: old, now: now + 62).anchors.count, 1)
            try results.markDenied(for: old)
            try await outbox.disconnect()
            XCTAssertTrue(try results.isDenied(for: old))

            let family = try registeredPairing(keys: keys)
            let familyRelay = FamilyTestRelay(pairing: family, now: now)
            let switched = PhoneOutbox(root: root, keys: keys, send: { try await familyRelay.send($0) })
            XCTAssertFalse(switched.initialIsActive)
            try await switched.requireFamilyDraft(family)
            try await switched.activateFamily(family, now: now + 62)
            let owner = try await switched.activePairing()
            XCTAssertEqual(owner, family)
            XCTAssertTrue(try results.load(for: old, now: now + 62).anchors.isEmpty)
            XCTAssertFalse(try results.isDenied(for: old))
            XCTAssertThrowsError(try keys.load(warehouseID: old.warehouseID, purpose: .resultRecipient, keyID: resultKeys.recipientKeyID))
            XCTAssertThrowsError(try keys.load(warehouseID: old.warehouseID, purpose: .deviceSignature, keyID: old.deviceSigningKeyID))
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(oldBatch + ".plist").path))

            let reopened = PhoneOutbox(root: root, keys: keys, send: { try await familyRelay.send($0) })
            XCTAssertEqual(reopened.initialOwner, family)
            XCTAssertTrue(reopened.initialIsActive)
            let newBatch = UUID().uuidString.lowercased()
            try await reopened.enqueue(batch: CanonicalJSON.encode(["batch_id": newBatch, "device_id": family.deviceID]),
                                       checkpoint: nil, now: now + 62)
            let newA1 = try await reopened.synchronize(now: now + 62)
            XCTAssertEqual(newA1.awaitingMac, 1)
            let newA2 = try await reopened.synchronize(now: now + 123)
            XCTAssertEqual(newA2.unconfirmedCount, 0)
            XCTAssertEqual(newA2.committedCount, 1)
        }
    }

    func testLegacyUpgradeRejectsActiveUndrainedAndMismatchedOwners() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = FamilyTestKeys()
        let (old, secret) = try legacyPairing(keys: keys)
        let family = try registeredPairing(keys: keys)
        let relay = FamilyTestRelay(pairing: old, now: now)
        let outbox = PhoneOutbox(root: root, keys: keys, send: { try await relay.send($0) })
        try await outbox.activate(old, uploadKey: secret, now: now)
        await expectError(.familyRebindRequiresDisconnect) { try await outbox.requireFamilyDraft(family) }
        await expectError(.familyRebindRequiresDisconnect) { try await outbox.activateFamily(family) }
        let id = UUID().uuidString.lowercased()
        try await outbox.enqueue(batch: CanonicalJSON.encode(["batch_id": id, "device_id": old.deviceID]),
                                 checkpoint: nil, now: now)
        let a1 = try await outbox.synchronize(now: now)
        XCTAssertEqual(a1.awaitingMac, 1)
        try await outbox.disconnect()
        let original = try storedEntry(id, in: root)["envelope"] as? Data
        for field in ["warehouse_id", "device_id", "recipient_key_id", "recipient_public", "receipt_key_id", "receipt_public"] {
            let value = field.hasSuffix("_public")
                ? RelayEnvelope.base64(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
                : UUID().uuidString.lowercased()
            let wrong = try registeredPairing(keys: keys, overrides: [field: value])
            await expectError(.familyRebindOwnerMismatch) { try await outbox.requireFamilyDraft(wrong) }
        }
        await expectError(.familyUpgradeAwaitingA2) { try await outbox.requireFamilyDraft(family) }
        await expectError(.familyUpgradeAwaitingA2) { try await outbox.activateFamily(family) }
        let owner = try await outbox.owner()
        XCTAssertEqual(owner, old)
        let pending = try await outbox.snapshot()
        XCTAssertEqual(pending.awaitingMac, 1)
        XCTAssertEqual(try storedEntry(id, in: root)["envelope"] as? Data, original)
    }

    private func expectError(_ expected: PhoneOutboxError, operation: () async throws -> Void,
                             file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await operation()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? PhoneOutboxError, expected, file: file, line: line)
        }
    }

    private func legacyPairing(keys: FamilyTestKeys) throws -> (PhonePairing, Data) {
        let (_, shared, _) = try fixture()
        let signing = Curve25519.Signing.PrivateKey(), recipient = Curve25519.KeyAgreement.PrivateKey()
        let resultKeys = PhoneResultKeys(recipientKeyID: UUID().uuidString.lowercased(),
            recipientPublic: recipient.publicKey.rawRepresentation, signingKeyID: UUID().uuidString.lowercased(),
            signingPublic: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        let legacy = try PhonePairing(origin: shared.origin, warehouseID: shared.warehouseID,
            deviceID: shared.deviceID, epoch: UUID().uuidString.lowercased(), recipientKeyID: shared.recipientKeyID,
            deviceSigningKeyID: UUID().uuidString.lowercased(), receiptKeyID: shared.receiptKeyID,
            uploadPrincipalID: UUID().uuidString.lowercased(), uploadKeyID: UUID().uuidString.lowercased(),
            recipientPublic: shared.recipientPublic, devicePublic: signing.publicKey.rawRepresentation,
            receiptPublic: shared.receiptPublic, resultKeys: resultKeys)
        try keys.saveNew(signing.rawRepresentation, warehouseID: legacy.warehouseID,
                         purpose: .deviceSignature, keyID: legacy.deviceSigningKeyID)
        try keys.saveNew(recipient.rawRepresentation, warehouseID: legacy.warehouseID,
                         purpose: .resultRecipient, keyID: resultKeys.recipientKeyID)
        let upload = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        return (legacy, upload)
    }

    private func registeredPairing(keys: FamilyTestKeys, overrides: [String: String] = [:]) throws -> PhonePairing {
        var fields = try CanonicalJSON.object(Data(invitation.utf8))
        for field in ["invite_id", "upload_key_id", "upload_principal_id"] {
            fields[field] = UUID().uuidString.lowercased()
        }
        fields["upload_secret"] = SymmetricKey(size: .bits256).withUnsafeBytes { RelayEnvelope.base64(Data($0)) }
        for (field, value) in overrides { fields[field] = value }
        let invite = try PhoneFamilyInvite(text: String(decoding: CanonicalJSON.encode(fields), as: UTF8.self), now: now)
        let key = Curve25519.Signing.PrivateKey()
        let pairing = try invite.pairing(signingKeyID: UUID().uuidString.lowercased(), signingPublic: key.publicKey.rawRepresentation)
        try keys.saveNew(invite.uploadSecret, warehouseID: pairing.warehouseID, purpose: .upload, keyID: pairing.uploadKeyID)
        try keys.saveNew(key.rawRepresentation, warehouseID: pairing.warehouseID, purpose: .deviceSignature, keyID: pairing.deviceSigningKeyID)
        return pairing
    }

    private func storedEntry(_ id: String, in root: URL) throws -> [String: Any] {
        let bytes = try Data(contentsOf: root.appendingPathComponent(id + ".plist"))
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any])
    }

    private func fixture() throws -> (PhoneFamilyInvite, PhonePairing, Curve25519.Signing.PrivateKey) {
        let invite = try PhoneFamilyInvite(text: "\n\(invitation)\n", now: now)
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(0..<32))
        return (invite, try invite.pairing(signingKeyID: signingID, signingPublic: key.publicKey.rawRepresentation), key)
    }
}

private final class FamilyTestKeys: PhoneKeyAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [String: Data] = [:]

    func saveNew(_ data: Data, warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws {
        lock.withLock { keys[warehouseID + purpose.rawValue + keyID] = data }
    }

    func load(warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws -> Data {
        try lock.withLock {
            guard let data = keys[warehouseID + purpose.rawValue + keyID] else {
                throw RelayError.unavailableKeychain(errSecItemNotFound)
            }
            return data
        }
    }

    func delete(warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws {
        lock.withLock { _ = keys.removeValue(forKey: warehouseID + purpose.rawValue + keyID) }
    }
}

private actor FamilyTestRelay {
    let pairing: PhonePairing
    let now: Date
    private var envelope: Data?
    private(set) var paths: [String] = []

    init(pairing: PhonePairing, now: Date) {
        self.pairing = pairing
        self.now = now
    }

    func send(_ request: URLRequest) throws -> PhoneHTTPResult {
        paths.append(try XCTUnwrap(request.url?.path))
        if request.httpMethod == "POST" { envelope = request.httpBody }
        guard let envelope else {
            return PhoneHTTPResult(status: 404, body: Data(#"{"error":"relay_request_rejected"}"#.utf8))
        }
        let header = try XCTUnwrap(CanonicalJSON.object(envelope)["header"] as? [String: Any])
        let identifier = try XCTUnwrap(header["envelope_id"] as? String)
        let accepted = Int(now.timeIntervalSince1970)
        var object: [String: Any] = [
            "protocol": "oha-relay-status-v1", "envelope_id": identifier,
            "envelope_sha256": PhoneRelayHTTP.digest(envelope),
            "first_accepted_at": accepted, "expires_at": accepted + 72 * 3600
        ]
        if request.httpMethod == "POST" {
            XCTAssertEqual(paths.last, "/relay/v1/envelopes")
            object["status"] = "queued"
            return PhoneHTTPResult(status: 202, body: try CanonicalJSON.encode(object))
        }

        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(paths.last, "/relay/v1/envelopes/" + identifier)
        let receiptKey = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(32..<64))
        let receipt = try RelayEnvelope.signReceipt(envelope, pairing: pairing.cryptoPairing(), key: receiptKey,
            commitID: "00000000-0000-4000-8000-000000000044")
        object["status"] = "committed"
        object["receipt"] = try CanonicalJSON.object(receipt)
        return PhoneHTTPResult(status: 200, body: try CanonicalJSON.encode(object))
    }
}
