import CryptoKit
import Foundation
import RelaySecurity
import Security
import XCTest
@testable import RelayPhone

final class PhoneOutboxTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_900_000_000)

    func testPayloadPreflightAndEnqueueHonorExactWrappedLimitRawLimitAndLowercaseUUID() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        func wrappedSize(_ raw: Data) throws -> Int {
            let body = try CanonicalJSON.object(CanonicalJSON.normalize(raw))
            return try CanonicalJSON.encode(["warehouse_id": fixture.pairing.warehouseID,
                "device_id": fixture.pairing.deviceID, "pairing_epoch": fixture.pairing.epoch,
                "batch_id": try XCTUnwrap(body["batch_id"]), "batch": body]).count
        }
        let exactID = uuid()
        let padding = try 512 * 1024 - wrappedSize(fixture.batch(exactID, padding: 0))
        let exact = fixture.batch(exactID, padding: padding)
        XCTAssertEqual(try wrappedSize(exact), 512 * 1024)
        try PhoneOutbox.validateBatchPayload(exact, pairing: fixture.pairing)
        let queued = try await box.enqueue(batch: exact, checkpoint: nil, now: now)
        XCTAssertEqual(queued, exactID)
        let plusOne = fixture.batch(uuid(), padding: padding + 1)
        XCTAssertEqual(try wrappedSize(plusOne), 512 * 1024 + 1)
        let rawTooLarge = Data(repeating: 0x20, count: 1024 * 1024 + 1)
        let uppercase = fixture.batch("AAAAAAAA-AAAA-4AAA-AAAA-AAAAAAAAAAAA")
        for (raw, expected) in [(plusOne, PhoneOutboxError.batchTooLarge),
                                (rawTooLarge, .batchTooLarge), (uppercase, .invalidBatch)] {
            XCTAssertThrowsError(try PhoneOutbox.validateBatchPayload(raw, pairing: fixture.pairing)) {
                XCTAssertEqual($0 as? PhoneOutboxError, expected)
            }
            await expect(expected) { try await box.enqueue(batch: raw, checkpoint: nil, now: self.now) }
        }
    }

    func testPayloadPreflightMatchesEnqueueForBinary64NumbersAndUnicode() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        for value in ["0.056116920884138145", "1e-7", "9007199254740991", "9007199254740992"] {
            let id = uuid()
            let raw = Data(#"{"batch_id":"\#(id)","device_id":"\#(fixture.pairing.deviceID)","value":\#(value),"source":"合成🧪"}"#.utf8)
            let before = try await box.snapshot()
            try PhoneOutbox.validateBatchPayload(raw, pairing: fixture.pairing)
            let after = try await box.snapshot()
            XCTAssertEqual(after, before, "preflight must have no side effects")
            let queued = try await box.enqueue(batch: raw, checkpoint: Data([1]), now: now)
            XCTAssertEqual(queued, id)
            let checkpoint = try await box.checkpoint(for: id)
            XCTAssertEqual(checkpoint, Data([1]))
        }
    }

    func testPayloadPreflightAndEnqueueRejectInvalidNumbersIdentityUnicodeAndSizeEqually() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        let id = uuid()
        let invalidValues = ["NaN", "Infinity", "-Infinity", "1e999", #""\ud800""#]
        var cases = invalidValues.map { value in
            (Data(#"{"batch_id":"\#(id)","device_id":"\#(fixture.pairing.deviceID)","value":\#(value)}"#.utf8), PhoneOutboxError.invalidBatch)
        }
        cases.append((Data(#"{"batch_id":"\#(id)","device_id":"wrong-device"}"#.utf8), .invalidBatch))
        cases.append((fixture.batch(id, padding: 512 * 1024), .batchTooLarge))
        // The batch alone fits; its required identity wrapper crosses the plaintext limit.
        cases.append((fixture.batch(id, padding: 512 * 1024 - 200), .batchTooLarge))
        for (raw, expected) in cases {
            XCTAssertThrowsError(try PhoneOutbox.validateBatchPayload(raw, pairing: fixture.pairing)) {
                XCTAssertEqual($0 as? PhoneOutboxError, expected)
            }
            await expect(expected) { try await box.enqueue(batch: raw, checkpoint: nil, now: self.now) }
        }
        let after = try await box.snapshot()
        XCTAssertEqual(after.unconfirmedCount, 0)
    }

    func testNativeUnsafeIntegersRemainRejectedBeforePayloadSerialization() throws {
        // Preserve the existing distinction: native unsafe integers are rejected, binary64 is supported.
        // Raw JSON has no native Int/Double distinction once normalized; do not change the JCS contract.
        let fixture = try makeFixture()
        for value in [Int64(9_007_199_254_740_992), Int64(9_007_199_254_740_993)] {
            let object: [String: Any] = ["device_id": fixture.pairing.deviceID, "batch_id": uuid(), "value": value]
            XCTAssertThrowsError(try CanonicalJSON.encode(object))
        }
        XCTAssertThrowsError(try CanonicalJSON.encode(["value": NSDecimalNumber(string: "9007199254740993")]))
    }

    func testEqualTimestampBatchesUploadInEnqueueOrderAfterRestart() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        let first = "ffffffff-ffff-4fff-bfff-ffffffffffff"
        let second = "00000000-0000-4000-8000-000000000000"
        try await box.enqueue(batch: fixture.batch(first), checkpoint: nil, now: now)
        try await box.enqueue(batch: fixture.batch(second), checkpoint: nil, now: now)
        let reopened = fixture.outbox()
        _ = try await reopened.synchronize(now: now)
        let requests = await fixture.relay.requests
        let uploaded = try requests.compactMap { request -> String? in
            guard let body = request.httpBody else { return nil }
            let object = try CanonicalJSON.object(body)
            let header = try XCTUnwrap(object["header"] as? [String: Any])
            return try XCTUnwrap(header["batch_id"] as? String)
        }
        XCTAssertEqual(uploaded, [first, second])
    }

    func testLegacyPlistsAndStaleCounterRetainReadyOrderWithoutDelayingUploads() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        let first = "ffffffff-ffff-4fff-bfff-ffffffffffff"
        let second = "eeeeeeee-eeee-4eee-beee-eeeeeeeeeeee"
        let third = "00000000-0000-4000-8000-000000000000"
        try await box.enqueue(batch: fixture.batch(first), checkpoint: nil, now: now)
        func rewrite(_ url: URL, _ update: (inout [String: Any]) -> Void) throws {
            var object = try XCTUnwrap(PropertyListSerialization.propertyList(
                from: Data(contentsOf: url), options: [], format: nil) as? [String: Any])
            update(&object)
            try PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0).write(to: url)
        }
        let owner = fixture.root.appendingPathComponent("owner.plist")
        try rewrite(owner) { $0.removeValue(forKey: "nextSequence") }
        try rewrite(fixture.entry(first)) { $0.removeValue(forKey: "sequence") }
        let reopened = fixture.outbox()
        try await reopened.enqueue(batch: fixture.batch(second), checkpoint: nil, now: now)
        // A persisted entry remains authoritative when the control counter lags.
        try rewrite(fixture.entry(second)) { $0["sequence"] = UInt64(9) }
        try rewrite(owner) { $0["nextSequence"] = UInt64(1) }
        try await reopened.enqueue(batch: fixture.batch(third), checkpoint: nil, now: now)
        _ = try await fixture.outbox().synchronize(now: now)
        let requests = await fixture.relay.requests
        let uploaded = try requests.compactMap { request -> String? in
            guard let body = request.httpBody else { return nil }
            let object = try CanonicalJSON.object(body)
            let header = try XCTUnwrap(object["header"] as? [String: Any])
            return try XCTUnwrap(header["batch_id"] as? String)
        }
        XCTAssertEqual(uploaded, [first, second, third])
    }

    func testAcknowledgementCannotOverwriteSequenceAllocatedDuringNetworkWait() async throws {
        let fixture = try makeFixture()
        let gate = HeldResponse()
        let hold = LockedFlag()
        let box = PhoneOutbox(root: fixture.root, keys: fixture.keys, send: { request in
            if hold.value && request.httpMethod == "GET" { await gate.wait() }
            return try await fixture.relay.send(request)
        })
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now)
        _ = try await box.synchronize(now: now)
        let envelope = try await fixture.firstEnvelope()
        await fixture.relay.set(.committed(try fixture.receipt(for: envelope)))
        hold.value = true
        let instant = now + 61
        let running = Task { try await box.synchronize(now: instant) }
        await gate.waitUntilStarted()
        try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: instant)
        await gate.release()
        _ = try await running.value
        let owner = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: fixture.root.appendingPathComponent("owner.plist")),
            options: [], format: nil) as? [String: Any])
        XCTAssertEqual(owner["nextSequence"] as? UInt64, 3)
    }

    func testResultsAnchorPrecedesA2ReleaseAndRejectsKnownDenialEvenIfCleanupFails() async throws {
        let fixture = try makeFixture(resultEnabled: true)
        let fail = LockedFlag()
        let box = fixture.outbox(resultHooks: .init(beforePublishing: { _, target in
            if fail.value && target.pathExtension == "plist" {
                throw PhoneOutboxError.storageUnavailable
            }
        }))
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        let before = try await box.processingResults(refresh: true, now: { self.now })
        XCTAssertEqual(before?.availability, .noResult)
        let id = uuid()
        try await box.enqueue(batch: fixture.batch(id), checkpoint: nil, now: now)
        let a1 = try await box.synchronize(now: now)
        XCTAssertEqual(a1.unconfirmedCount, 1)
        let afterA1 = try await box.processingResults(refresh: true, now: { self.now })
        XCTAssertEqual(afterA1?.availability, .noResult)
        let resultRequests = await fixture.relay.resultRequests
        XCTAssertTrue(resultRequests.isEmpty)

        let envelope = try await fixture.firstEnvelope()
        let receipt = try fixture.receipt(for: envelope)
        await fixture.relay.set(.committed(receipt))
        fail.value = true
        await expect(.storageUnavailable) { try await box.synchronize(now: self.now + 61) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.entry(id).path))
        fail.value = false
        let a2 = try await box.synchronize(now: now + 62)
        XCTAssertEqual(a2.unconfirmedCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.entry(id).path))
        let instant = now + 65
        let waiting = try await box.processingResults(refresh: true, now: { instant })
        XCTAssertEqual(waiting?.availability, .waiting)
        XCTAssertNil(waiting?.latest)

        let (binding, wire) = try fixture.result(for: receipt, readyAt: now + 63, steps: 123_400)
        await fixture.relay.setResult(envelopeID: binding.envelopeID, body: wire)
        let retrieved = try await box.processingResults(refresh: true, now: { instant })
        XCTAssertEqual(retrieved?.latest?.binding, binding)
        XCTAssertEqual(retrieved?.latest?.dailyMetrics.first?.stepsX100, 123_400)
        #if DEBUG
        let nativeEvidence = try await box.resultAcceptanceEvidence(for: retrieved?.latest, now: instant)
        let object = try CanonicalJSON.object(XCTUnwrap(nativeEvidence))
        let proof = try XCTUnwrap(object["proof"] as? [String: Any])
        XCTAssertEqual(proof["ciphertext_sha256"] as? String, PhoneRelayHTTP.digest(wire))
        XCTAssertEqual(proof["order"] as? Int, 1)
        XCTAssertEqual(proof["commit_sha256"] as? String, PhoneRelayHTTP.digest(Data(binding.commitID.utf8)))
        let mismatched = RelayResultBody(binding: binding, completedAt: 1, dailyMetrics: [])
        let unverified = try await box.resultAcceptanceEvidence(for: mismatched, now: instant)
        XCTAssertNil(unverified)
        #endif
        let resultFile = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: fixture.root.appendingPathExtension("results"), includingPropertiesForKeys: [.isExcludedFromBackupKey]
        ).first)
        let raw = try Data(contentsOf: resultFile)
        XCTAssertNotNil(raw.range(of: wire))
        XCTAssertNil(raw.range(of: receipt))
        XCTAssertNil(raw.range(of: Data("steps_x100".utf8)))
        XCTAssertEqual(try resultFile.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)

        // Receive an actual sync 401 while the result cache is present, then fail only its purge write.
        try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now + 66)
        await fixture.relay.set(.rejected(401))
        fail.value = true
        await expect(.storageUnavailable) { try await box.synchronize(now: self.now + 66) }
        let denied = await box.processingResultsAuthorizationDenied()
        XCTAssertTrue(denied)
        XCTAssertTrue(FileManager.default.fileExists(atPath: resultFile.path))
        let reopened = fixture.outbox()
        for actor in [box, reopened] {
            let reply = try await actor.processingResults(refresh: true, now: { instant })
            XCTAssertEqual(reply?.availability, .authorizationDenied)
            XCTAssertNil(reply?.latest)
        }
        fail.value = false
        try await box.disconnect()
        try await box.deleteLocalData(clearCheckpoint: {})
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: resultFile.deletingLastPathComponent().path), [])
        let resultKey = try XCTUnwrap(fixture.pairing.resultKeys?.recipientKeyID)
        XCTAssertThrowsError(try fixture.keys.load(warehouseID: fixture.pairing.warehouseID,
                                                  purpose: .resultRecipient, keyID: resultKey))
    }

    func testResultsRefreshUsesA2OrderAndDisconnectRetainsOnlyBindingAndIdentity() async throws {
        let fixture = try makeFixture(resultEnabled: true)
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: now)
        var bindings: [RelayResultBinding] = []
        var wires: [Data] = []
        for offset in [0.0, 120.0] {
            let start = now + offset
            await fixture.relay.set(.accepted)
            try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: start)
            _ = try await box.synchronize(now: start)
            let requests = await fixture.relay.requests
            let envelope = try XCTUnwrap(requests.last?.httpBody)
            let receipt = try fixture.receipt(for: envelope)
            await fixture.relay.set(.committed(receipt))
            _ = try await box.synchronize(now: start + 61)
            // The older A2 has a later processing time. It must not win the display order.
            let (binding, wire) = try fixture.result(for: receipt, readyAt: start + (offset == 0 ? 500 : 63), steps: Int64(offset))
            bindings.append(binding)
            wires.append(wire)
        }
        let clock = now + 600
        await fixture.relay.setResult(envelopeID: bindings[0].envelopeID, body: wires[0])
        let older = try await box.processingResults(refresh: true, now: { clock })
        XCTAssertTrue(older?.waitingForMoreRecent == true)
        XCTAssertEqual(older?.latest?.binding, bindings[0])
        await fixture.relay.setResult(envelopeID: bindings[1].envelopeID, body: wires[1])
        let newer = try await box.processingResults(refresh: true, now: { clock })
        XCTAssertEqual(newer?.latest?.binding, bindings[1])
        XCTAssertLessThan(try XCTUnwrap(newer?.latest?.completedAt), try XCTUnwrap(older?.latest?.completedAt))
        try await box.disconnect()
        let detached = try await box.processingResults()
        XCTAssertNil(detached)
        let keyID = try XCTUnwrap(fixture.pairing.resultKeys?.recipientKeyID)
        XCTAssertNoThrow(try fixture.keys.load(warehouseID: fixture.pairing.warehouseID, purpose: .resultRecipient, keyID: keyID))
        try await box.activate(fixture.pairing, uploadKey: fixture.upload, now: clock)
        await fixture.relay.setResult(envelopeID: bindings[1].envelopeID, body: nil)
        let requestCountBeforeReconnectRead = await fixture.relay.resultRequests.count
        let stale = try await box.processingResults(refresh: true, now: { clock })
        XCTAssertNil(stale?.latest)
        XCTAssertEqual(stale?.availability, .noResult)
        let requests = await fixture.relay.resultRequests
        XCTAssertEqual(requests.count, requestCountBeforeReconnectRead + 1)
        XCTAssertEqual(requests.last?.url?.path, "/relay/v1/envelopes/\(bindings[1].envelopeID)/result")
        XCTAssertTrue(requests.allSatisfy { $0.httpMethod == "GET" && $0.httpBody == nil })
        XCTAssertEqual(Set(requests.compactMap { $0.value(forHTTPHeaderField: "X-Relay-Nonce") }).count, requests.count)
        try await box.deleteLocalData(clearCheckpoint: {})
    }

    func testQuarantineKeepsPollingForA2AndExpiryWithoutPhoneReset() async throws {
        for expires in [false, true] {
            let fixture = try makeFixture()
            let box = fixture.outbox()
            try await box.activate(fixture.pairing, uploadKey: fixture.upload)
            let id = uuid()
            try await box.enqueue(batch: fixture.batch(id), checkpoint: nil, now: now)
            _ = try await box.synchronize(now: now)
            let envelope = try await fixture.firstEnvelope()
            await fixture.relay.set(.quarantined)
            let quarantine = try await box.synchronize(now: now + 61)
            XCTAssertEqual(quarantine.needsAttention, 1)
            if expires { await fixture.relay.set(.rejected(410)) }
            else { await fixture.relay.set(.committed(try fixture.receipt(for: envelope))) }
            let resumed = try await box.synchronize(now: now + 122)
            XCTAssertEqual(resumed.needsAttention, 0)
            XCTAssertEqual(resumed.unconfirmedCount, expires ? 1 : 0)
            XCTAssertEqual(resumed.pendingUpload, expires ? 1 : 0)
        }
    }

    func testInterruptedActivationCannotReplaceRetryableRegistration() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        let initial = try await box.canRenewTransportRegistration()
        XCTAssertTrue(initial)
        try fixture.keys.saveNew(Data(repeating: 7, count: 32), warehouseID: fixture.pairing.warehouseID,
                                 purpose: .upload, keyID: fixture.pairing.uploadKeyID)
        await expect(.credentialUnavailable) { try await box.activate(fixture.pairing, uploadKey: fixture.upload) }
        let active = try await box.activePairing()
        XCTAssertNil(active)
        let incomplete = try await box.canRenewTransportRegistration()
        XCTAssertFalse(incomplete)
        let reopened = fixture.outbox()
        let stillIncomplete = try await reopened.canRenewTransportRegistration()
        XCTAssertFalse(stillIncomplete)
        try await reopened.disconnect()
        let disconnected = try await reopened.canRenewTransportRegistration()
        XCTAssertTrue(disconnected)
    }

    func testRejectedCredentialDoesNotPublishActivePairingOrPersistUploadKey() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        await fixture.relay.setActivationStatus(401)
        await expect(.relayRejected) { try await box.activate(fixture.pairing, uploadKey: fixture.upload) }
        let active = try await box.activePairing()
        XCTAssertNil(active)
        let owner = try await box.owner()
        XCTAssertNil(owner)
        XCTAssertThrowsError(try fixture.keys.load(warehouseID: fixture.pairing.warehouseID, purpose: .upload,
                                                  keyID: fixture.pairing.uploadKeyID))
        let challenge = await fixture.relay.activationRequests.first
        XCTAssertEqual(challenge?.httpMethod, "GET")
        XCTAssertNil(challenge?.httpBody)
        XCTAssertTrue(RelayEnvelope.validUUID(challenge?.url?.lastPathComponent ?? ""))
        await fixture.relay.setActivationStatus(404)
        try await box.activate(fixture.pairing, uploadKey: fixture.upload)
        let recovered = try await box.activePairing()
        XCTAssertEqual(recovered, fixture.pairing)
    }

    func testCheckpointA1AndForgedOrWrongEnvelopeA2RetainBatch() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload)
        let batchID = uuid()
        let checkpoint = Data("synthetic-checkpoint".utf8)
        try await box.enqueue(batch: fixture.batch(batchID), checkpoint: checkpoint, now: now)

        let beforeCheckpoint = try await box.synchronize(now: now)
        XCTAssertEqual(beforeCheckpoint.pendingUpload, 1)
        let notSent = await fixture.relay.requests
        XCTAssertTrue(notSent.isEmpty)
        let storedCheckpoint = try await box.checkpoint(for: batchID)
        XCTAssertEqual(storedCheckpoint, checkpoint)
        try await box.markCheckpointCommitted(batchID)

        let afterA1 = try await box.synchronize(now: now)
        XCTAssertEqual(afterA1.awaitingMac, 1)
        XCTAssertNil(afterA1.lastCommittedAt)
        let envelope = try await fixture.firstEnvelope()
        let correctReceipt = try fixture.receipt(for: envelope)
        var forged = try CanonicalJSON.object(correctReceipt)
        forged["signature"] = RelayEnvelope.base64(Data(repeating: 9, count: 64))
        await fixture.relay.set(.committed(try CanonicalJSON.encode(forged)))
        await expect(.invalidRelayResponse) { try await box.synchronize(now: self.now + 61) }
        let afterForgery = try await box.snapshot()
        XCTAssertEqual(afterForgery.needsAttention, 1)
        XCTAssertNil(afterForgery.lastCommittedAt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.entry(batchID).path))

        let wrongEnvelope = try RelayEnvelope.seal(
            batch: CanonicalJSON.object(CanonicalJSON.normalize(fixture.batch(batchID))),
            pairing: fixture.pairing.cryptoPairing(), signingKey: fixture.device
        )
        try await box.retryAttention()
        await fixture.relay.set(.committed(try fixture.receipt(for: wrongEnvelope)))
        await expect(.invalidRelayResponse) { try await box.synchronize(now: self.now + 62) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.entry(batchID).path))

        try await box.retryAttention()
        await fixture.relay.set(.committed(correctReceipt))
        let committed = try await box.synchronize(now: now + 63)
        XCTAssertEqual(committed.unconfirmedCount, 0)
        XCTAssertNotNil(committed.lastCommittedAt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.entry(batchID).path))
        let requests = await fixture.relay.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["POST", "GET", "GET", "GET"])
        XCTAssertEqual(Set(requests.compactMap { $0.value(forHTTPHeaderField: "X-Relay-Nonce") }).count, 4)
    }

    func testCorrectlySignedWrongEpochReceiptDoesNotReleaseBatch() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload)
        let batchID = uuid()
        try await box.enqueue(batch: fixture.batch(batchID), checkpoint: nil, now: now)
        let a1 = try await box.synchronize(now: now)
        XCTAssertEqual(a1.awaitingMac, 1)

        let envelope = try await fixture.firstEnvelope()
        let valid = try fixture.receipt(for: envelope)
        var wrong = try CanonicalJSON.object(valid)
        wrong.removeValue(forKey: "signature")
        wrong["pairing_epoch"] = uuid()
        let message = Data("OHA-RELAY-RECEIPT-v1\n".utf8) + (try CanonicalJSON.encode(wrong))
        let signature = try fixture.receiptKey.signature(for: message)
        XCTAssertTrue(fixture.receiptKey.publicKey.isValidSignature(signature, for: message))
        wrong["signature"] = RelayEnvelope.base64(signature)
        await fixture.relay.set(.committed(try CanonicalJSON.encode(wrong)))
        await expect(.invalidRelayResponse) { try await box.synchronize(now: self.now + 61) }
        let retained = try await box.snapshot()
        XCTAssertEqual(retained.unconfirmedCount, 1)
        XCTAssertNil(retained.lastCommittedAt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.entry(batchID).path))

        try await box.retryAttention()
        await fixture.relay.set(.committed(valid))
        let committed = try await box.synchronize(now: now + 62)
        XCTAssertEqual(committed.unconfirmedCount, 0)
        XCTAssertNotNil(committed.lastCommittedAt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.entry(batchID).path))
    }

    func testPersistedVerifiedReceiptFinishesCleanupAfterRestart() async throws {
        let fixture = try makeFixture()
        let id = uuid()
        let failOnce = OneShotFault()
        let box = fixture.outbox(hooks: .init(beforeRemoving: { file in
            if file.lastPathComponent == id + ".plist" { try failOnce.trigger() }
        }))
        try await box.activate(fixture.pairing, uploadKey: fixture.upload)
        try await box.enqueue(batch: fixture.batch(id), checkpoint: nil, now: now)
        _ = try await box.synchronize(now: now)
        let envelope = try await fixture.firstEnvelope()
        await fixture.relay.set(.committed(try fixture.receipt(for: envelope)))
        await expect(.storageUnavailable) { try await box.synchronize(now: self.now + 61) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.entry(id).path))

        let reopened = fixture.outbox()
        let before = try await reopened.snapshot()
        XCTAssertEqual(before.unconfirmedCount, 0)
        XCTAssertNotNil(before.lastCommittedAt)
        let after = try await reopened.synchronize(now: now + 62)
        XCTAssertEqual(after, before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.entry(id).path))
        let requests = await fixture.relay.requests
        XCTAssertEqual(requests.count, 2)
    }

    func testTemporaryFailureReusesEnvelopeAndPersistent404Or410RenewsWithLimit() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload)
        let id = uuid()
        let batch = fixture.batch(id)
        try await box.enqueue(batch: batch, checkpoint: nil, now: now)
        await fixture.relay.set(.unavailable)
        await expect(.transportUnavailable) { try await box.synchronize(now: self.now) }
        await fixture.relay.set(.accepted)
        _ = try await box.synchronize(now: now + 6)
        let firstEnvelope = try await fixture.firstEnvelope()
        let firstID = try envelopeID(firstEnvelope)
        let firstRequests = await fixture.relay.requests
        XCTAssertEqual(firstRequests.compactMap(\.httpBody), [firstEnvelope, firstEnvelope])

        await fixture.relay.set(.rejected(404))
        for elapsed in [67.0, 200.0, 968.0] {
            _ = try await box.synchronize(now: now + elapsed)
        }
        let missingRequests = await fixture.relay.requests
        XCTAssertEqual(missingRequests.suffix(3).map { $0.url?.lastPathComponent }, [firstID, firstID, firstID])
        await fixture.relay.set(.accepted)
        _ = try await box.synchronize(now: now + 969)

        await fixture.relay.set(.rejected(410))
        _ = try await box.synchronize(now: now + 1030)
        await fixture.relay.set(.accepted)
        _ = try await box.synchronize(now: now + 1031)
        await fixture.relay.set(.rejected(410))
        let exhausted = try await box.synchronize(now: now + 1092)
        XCTAssertEqual(exhausted.needsAttention, 1)
        let exhaustedRequests = await fixture.relay.requests
        let envelopes = exhaustedRequests.compactMap(\.httpBody)
        let distinct = Array(envelopes.dropFirst())
        XCTAssertEqual(Set(try distinct.map(envelopeID)).count, 3)
        for envelope in distinct {
            let opened = try RelayEnvelope.open(envelope, pairing: fixture.pairing.cryptoPairing(),
                                                key: fixture.recipient)
            XCTAssertEqual(opened["batch_id"] as? String, id)
            XCTAssertEqual(try CanonicalJSON.encode(XCTUnwrap(opened["batch"])), try CanonicalJSON.normalize(batch))
        }
        _ = try await box.synchronize(now: now + 5000)
        let pausedRequests = await fixture.relay.requests
        XCTAssertEqual(pausedRequests.count, exhaustedRequests.count)

        try await box.retryAttention()
        _ = try await box.synchronize(now: now + 5001)
        await fixture.relay.set(.accepted)
        let explicitRetry = try await box.synchronize(now: now + 5002)
        XCTAssertEqual(explicitRetry.awaitingMac, 1)
        let afterRetry = await fixture.relay.requests
        XCTAssertEqual(Set(try afterRetry.compactMap(\.httpBody).map(envelopeID)).count, 4)
    }

    func testDisconnectRetainsOwnerAndSigningIdentityAcrossRestart() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload)
        try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now)
        fixture.keys.failDeletingUpload = true
        await expect(.credentialUnavailable) { try await box.disconnect() }

        let reopened = fixture.outbox()
        XCTAssertTrue(reopened.initialDisconnectPending)
        XCTAssertFalse(reopened.initialRemovalPending)
        XCTAssertFalse(reopened.initialIsActive)
        XCTAssertEqual(reopened.initialOwner, fixture.pairing)
        await expect(.removalPending) { try await reopened.synchronize(now: self.now) }
        fixture.keys.failDeletingUpload = false
        try await reopened.disconnect()
        let owner = try await reopened.owner()
        let inactive = try await reopened.activePairing()
        XCTAssertEqual(owner, fixture.pairing)
        XCTAssertNil(inactive)
        XCTAssertThrowsError(try fixture.keys.load(warehouseID: fixture.pairing.warehouseID, purpose: .upload,
                                                  keyID: fixture.pairing.uploadKeyID))
        XCTAssertEqual(try fixture.keys.load(warehouseID: fixture.pairing.warehouseID, purpose: .deviceSignature,
                                             keyID: fixture.pairing.deviceSigningKeyID), fixture.device.rawRepresentation)

        let wrong = try fixture.replacement(origin: URL(string: "https://other.example")!)
        await expect(.ownerMismatch) { try await reopened.activate(wrong, uploadKey: fixture.upload) }
        let rotated = try fixture.replacement(uploadKeyID: uuid())
        try await reopened.activate(rotated, uploadKey: fixture.upload)
        let resumed = try await reopened.synchronize(now: now + 1)
        XCTAssertEqual(resumed.awaitingMac, 1)
        let requests = await fixture.relay.requests
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "X-Relay-Key-Id"), rotated.uploadKeyID)
    }

    func testProtectedStagingFailedPublishAndCapacityDoNotAdvanceCheckpoint() async throws {
        let fixture = try makeFixture()
        let id = uuid()
        let failOnce = OneShotFault()
        let box = fixture.outbox(countLimit: 1, hooks: .init(
            beforeWriting: { stage in
                let attrs = try FileManager.default.attributesOfItem(atPath: stage.path)
                XCTAssertEqual(attrs[.size] as? Int, 0)
                #if os(iOS)
                XCTAssertEqual(attrs[.protectionKey] as? FileProtectionType, .complete)
                #endif
                XCTAssertEqual(try stage.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
            },
            beforePublishing: { _, destination in
                if destination.lastPathComponent == id + ".plist" { try failOnce.trigger() }
            }
        ))
        try await box.activate(fixture.pairing, uploadKey: fixture.upload)
        let checkpoint = Data("synthetic-state".utf8)
        await expect(.storageUnavailable) {
            try await box.enqueue(batch: fixture.batch(id), checkpoint: checkpoint, now: self.now)
        }
        let checkpointed = try await box.checkpointedIDs()
        XCTAssertTrue(checkpointed.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.entry(id).path))

        try await box.enqueue(batch: fixture.batch(id), checkpoint: checkpoint, now: now)
        await expect(.capacity) {
            try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: checkpoint, now: self.now)
        }
        let afterFull = try await box.checkpointedIDs()
        XCTAssertEqual(afterFull, [id])
        let recoveredCheckpoint = try await box.checkpoint(for: id)
        XCTAssertEqual(recoveredCheckpoint, checkpoint)

        let byteLimited = try makeFixture()
        let limitedBox = byteLimited.outbox(bytesLimit: 3 * 1024 * 1024)
        try await limitedBox.activate(byteLimited.pairing, uploadKey: byteLimited.upload)
        await expect(.capacity) {
            try await limitedBox.enqueue(batch: byteLimited.batch(uuid()), checkpoint: checkpoint, now: self.now)
        }
        let noWrites = try await limitedBox.snapshot()
        XCTAssertEqual(noWrites.unconfirmedCount, 0)

        let oversized = try makeFixture()
        let oversizedBox = oversized.outbox()
        try await oversizedBox.activate(oversized.pairing, uploadKey: oversized.upload)
        await expect(.batchTooLarge) {
            try await oversizedBox.enqueue(batch: oversized.batch(uuid(), padding: 512 * 1024),
                                            checkpoint: checkpoint, now: self.now)
        }
        let noOversizeCheckpoint = try await oversizedBox.checkpointedIDs()
        XCTAssertTrue(noOversizeCheckpoint.isEmpty)
    }

    func testUnavailableProtectedKeyStopsUploadAndEnvelopeCreation() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload)
        let id = uuid()
        try await box.enqueue(batch: fixture.batch(id), checkpoint: nil, now: now)
        fixture.keys.locked = true
        await expect(.credentialUnavailable) { try await box.synchronize(now: self.now) }
        await expect(.credentialUnavailable) {
            try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: Data([1]), now: self.now)
        }
        let requests = await fixture.relay.requests
        XCTAssertTrue(requests.isEmpty)
        let locked = try await box.snapshot()
        XCTAssertEqual(locked.pendingUpload, 1)
        fixture.keys.locked = false
        let afterUnlock = try await box.synchronize(now: now + 1)
        XCTAssertEqual(afterUnlock.awaitingMac, 1)
    }

    func testExplicitDeletionResumesAfterCheckpointCleanupFailureWhileDisconnected() async throws {
        let fixture = try makeFixture()
        let box = fixture.outbox()
        try await box.activate(fixture.pairing, uploadKey: fixture.upload)
        try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: Data([1]), now: now)
        try await box.disconnect()
        await expect(.storageUnavailable) {
            try await box.deleteLocalData { throw PhoneOutboxError.storageUnavailable }
        }

        let reopened = fixture.outbox()
        XCTAssertTrue(reopened.initialRemovalPending)
        XCTAssertFalse(reopened.initialDisconnectPending)
        XCTAssertEqual(reopened.initialOwner, fixture.pairing)
        await expect(.removalPending) { try await reopened.activate(fixture.pairing, uploadKey: fixture.upload) }
        try await reopened.deleteLocalData {}
        let cleared = try await reopened.owner()
        XCTAssertNil(cleared)
        XCTAssertThrowsError(try fixture.keys.load(warehouseID: fixture.pairing.warehouseID, purpose: .deviceSignature,
                                                  keyID: fixture.pairing.deviceSigningKeyID))
        let requests = await fixture.relay.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testPauseDuringNetworkKeepsRequestStateAndRejectsConcurrentRemoval() async throws {
        let fixture = try makeFixture()
        let gate = HeldResponse()
        let paused = LockedFlag()
        let box = PhoneOutbox(root: fixture.root, keys: fixture.keys, send: { request in
            if request.httpMethod == "POST" { await gate.wait() }
            return try await fixture.relay.send(request)
        })
        try await box.activate(fixture.pairing, uploadKey: fixture.upload)
        try await box.enqueue(batch: fixture.batch(uuid()), checkpoint: nil, now: now)
        let syncTime = now
        let running = Task { try await box.synchronize(shouldContinue: { !paused.value }, now: syncTime) }
        await gate.waitUntilStarted()
        await expect(.busy) { try await box.disconnect() }
        await expect(.busy) { try await box.deleteLocalData {} }
        paused.value = true
        await gate.release()
        let afterPause = try await running.value
        XCTAssertEqual(afterPause.pendingUpload, 1)
        XCTAssertEqual(afterPause.awaitingMac, 0)
        let oldRequests = await fixture.relay.requests
        let resumed = try await box.synchronize(now: now + 1)
        XCTAssertEqual(resumed.awaitingMac, 1)
        let resumedRequests = await fixture.relay.requests
        XCTAssertEqual(oldRequests[0].httpBody, resumedRequests[1].httpBody)
    }

    private func makeFixture(resultEnabled: Bool = false) throws -> Fixture {
        let fixture = try Fixture(resultEnabled: resultEnabled)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: fixture.root)
            try? FileManager.default.removeItem(at: fixture.root.appendingPathExtension("results"))
        }
        return fixture
    }

    private func expect<T>(_ error: PhoneOutboxError, _ action: () async throws -> T,
                           file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await action()
            XCTFail("Expected \(error)", file: file, line: line)
        } catch let failure as PhoneOutboxError {
            XCTAssertEqual(failure, error, file: file, line: line)
        } catch {
            XCTFail("Unexpected error type", file: file, line: line)
        }
    }
}

private struct Fixture: Sendable {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("oha-rm4-unit-" + uuid(), isDirectory: true)
    let keys = MemoryKeys()
    let relay = ScriptedRelay()
    let device = Curve25519.Signing.PrivateKey()
    let recipient = Curve25519.KeyAgreement.PrivateKey()
    let receiptKey = Curve25519.Signing.PrivateKey()
    let resultRecipient = Curve25519.KeyAgreement.PrivateKey()
    let resultSigner = Curve25519.Signing.PrivateKey()
    let upload = Data(repeating: 65, count: 32)
    let pairing: PhonePairing

    init(resultEnabled: Bool = false) throws {
        let resultKeys = resultEnabled ? PhoneResultKeys(
            recipientKeyID: uuid(), recipientPublic: resultRecipient.publicKey.rawRepresentation,
            signingKeyID: uuid(), signingPublic: resultSigner.publicKey.rawRepresentation
        ) : nil
        pairing = try PhonePairing(
            origin: XCTUnwrap(URL(string: "https://relay.example")), warehouseID: uuid(), deviceID: uuid(), epoch: uuid(),
            recipientKeyID: uuid(), deviceSigningKeyID: uuid(), receiptKeyID: uuid(), uploadPrincipalID: uuid(),
            uploadKeyID: uuid(), recipientPublic: recipient.publicKey.rawRepresentation,
            devicePublic: device.publicKey.rawRepresentation, receiptPublic: receiptKey.publicKey.rawRepresentation,
            resultKeys: resultKeys
        )
        try keys.saveNew(device.rawRepresentation, warehouseID: pairing.warehouseID, purpose: .deviceSignature,
                         keyID: pairing.deviceSigningKeyID)
        if let resultKeys {
            try keys.saveNew(resultRecipient.rawRepresentation, warehouseID: pairing.warehouseID,
                             purpose: .resultRecipient, keyID: resultKeys.recipientKeyID)
        }
    }

    func batch(_ id: String, padding: Int = 4) -> Data {
        Data(#" { "batch_id":"\#(id)", "device_id":"\#(pairing.deviceID)", "synthetic":"\#(String(repeating: "a", count: padding))" } "#.utf8)
    }

    func entry(_ id: String) -> URL { root.appendingPathComponent(id + ".plist") }

    func outbox(
        countLimit: Int = 1000, bytesLimit: Int = 200 * 1024 * 1024, hooks: PhoneFiles.Hooks = .init(),
        resultHooks: PhoneFiles.Hooks = .init()
    ) -> PhoneOutbox {
        PhoneOutbox(root: root, keys: keys, countLimit: countLimit, bytesLimit: bytesLimit, fileHooks: hooks,
                    resultHooks: resultHooks, send: { try await relay.send($0) })
    }

    func replacement(origin: URL? = nil, uploadKeyID: String? = nil) throws -> PhonePairing {
        try PhonePairing(
            origin: origin ?? pairing.origin, warehouseID: pairing.warehouseID, deviceID: pairing.deviceID,
            epoch: pairing.epoch, recipientKeyID: pairing.recipientKeyID, deviceSigningKeyID: pairing.deviceSigningKeyID,
            receiptKeyID: pairing.receiptKeyID, uploadPrincipalID: pairing.uploadPrincipalID,
            uploadKeyID: uploadKeyID ?? pairing.uploadKeyID, recipientPublic: pairing.recipientPublic,
            devicePublic: pairing.devicePublic, receiptPublic: pairing.receiptPublic
        )
    }

    func firstEnvelope() async throws -> Data {
        let requests = await relay.requests
        return try XCTUnwrap(requests.first?.httpBody)
    }

    func receipt(for envelope: Data) throws -> Data {
        try RelayEnvelope.signReceipt(envelope, pairing: pairing.cryptoPairing(), key: receiptKey, commitID: uuid())
    }

    func result(for receipt: Data, readyAt: Date, steps: Int64) throws -> (RelayResultBinding, Data) {
        let fields = try XCTUnwrap(CanonicalJSON.object(receipt) as? [String: String])
        let binding = try RelayResultBinding(warehouseID: pairing.warehouseID, deviceID: pairing.deviceID, epoch: pairing.epoch,
            envelopeID: XCTUnwrap(fields["envelope_id"]), batchID: XCTUnwrap(fields["batch_id"]),
            commitID: XCTUnwrap(fields["commit_id"]), envelopeSHA256: XCTUnwrap(fields["envelope_sha256"]))
        let seconds = Int64(readyAt.timeIntervalSince1970)
        let body = RelayResultBody(binding: binding, completedAt: seconds,
            dailyMetrics: [RelayResultDay(date: "2030-03-17", stepsX100: steps, sleepCentiHours: nil)])
        let resultPairing = try pairing.resultPairing(XCTUnwrap(pairing.resultKeys))
        return (binding, try RelayResultEnvelope.seal(body, pairing: resultPairing, signingKey: resultSigner, expiresAt: seconds + 600))
    }
}

private actor ScriptedRelay {
    enum Reply {
        case accepted, quarantined, committed(Data), rejected(Int), unavailable
    }

    private var reply = Reply.accepted
    private var saved: [String: Data] = [:]
    private var activationStatus = 404
    private(set) var requests: [URLRequest] = []
    private(set) var activationRequests: [URLRequest] = []
    private(set) var resultRequests: [URLRequest] = []
    private var results: [String: Data] = [:]

    func set(_ reply: Reply) { self.reply = reply }
    func setActivationStatus(_ code: Int) { activationStatus = code }
    func setResult(envelopeID: String, body: Data?) { results[envelopeID] = body }

    func send(_ request: URLRequest) throws -> PhoneHTTPResult {
        if request.url?.lastPathComponent == "result" {
            resultRequests.append(request)
            let envelopeID = try XCTUnwrap(request.url?.deletingLastPathComponent().lastPathComponent)
            if let result = results[envelopeID] { return PhoneHTTPResult(status: 200, body: result) }
            return PhoneHTTPResult(status: 404, body: Data(#"{"error":"relay_request_rejected"}"#.utf8))
        }
        let id: String
        if let body = request.httpBody {
            id = try envelopeID(body)
            saved[id] = body
        } else {
            id = try XCTUnwrap(request.url?.lastPathComponent)
            if saved[id] == nil {
                activationRequests.append(request)
                return PhoneHTTPResult(status: activationStatus, body: Data(#"{"error":"relay_request_rejected"}"#.utf8))
            }
        }
        requests.append(request)
        switch reply {
        case .unavailable:
            throw PhoneOutboxError.transportUnavailable
        case .rejected(let code):
            return PhoneHTTPResult(status: code, body: Data(#"{"error":"relay_request_rejected"}"#.utf8))
        case .accepted, .quarantined, .committed:
            let envelope = try XCTUnwrap(saved[id])
            let hash = PhoneRelayHTTP.digest(envelope)
            let status: String
            let code: Int
            let extra: String
            if case .committed(let receipt) = reply {
                status = "committed"
                code = 200
                extra = #", "receipt": \#(String(decoding: receipt, as: UTF8.self))"#
            } else {
                if case .quarantined = reply { status = "quarantined" } else { status = "queued" }
                code = request.httpMethod == "POST" ? 202 : 200
                extra = ""
            }
            let response = """
            {
              "protocol": "oha-relay-status-v1",
              "status": "\(status)",
              "first_accepted_at": 1900000000,
              "expires_at": 1900259200,
              "envelope_id": "\(id)",
              "envelope_sha256": "\(hash)"\(extra)
            }
            """
            return PhoneHTTPResult(status: code, body: Data(response.utf8))
        }
    }
}

private final class MemoryKeys: PhoneKeyAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    private var isLocked = false
    private var failUploadDelete = false

    var locked: Bool {
        get { lock.withLock { isLocked } }
        set { lock.withLock { isLocked = newValue } }
    }

    var failDeletingUpload: Bool {
        get { lock.withLock { failUploadDelete } }
        set { lock.withLock { failUploadDelete = newValue } }
    }

    func saveNew(_ data: Data, warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws {
        try lock.withLock {
            if isLocked { throw RelayError.unavailableKeychain(errSecInteractionNotAllowed) }
            let key = warehouseID + purpose.rawValue + keyID
            guard values[key] == nil else { throw RelayError.unavailableKeychain(errSecDuplicateItem) }
            values[key] = data
        }
    }

    func load(warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws -> Data {
        try lock.withLock {
            if isLocked { throw RelayError.unavailableKeychain(errSecInteractionNotAllowed) }
            guard let value = values[warehouseID + purpose.rawValue + keyID] else {
                throw RelayError.unavailableKeychain(errSecItemNotFound)
            }
            return value
        }
    }

    func delete(warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws {
        try lock.withLock {
            if isLocked || (purpose == .upload && failUploadDelete) {
                throw RelayError.unavailableKeychain(errSecInteractionNotAllowed)
            }
            values[warehouseID + purpose.rawValue + keyID] = nil
        }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private final class OneShotFault: @unchecked Sendable {
    private let lock = NSLock()
    private var didFail = false
    func trigger() throws {
        try lock.withLock {
            if !didFail {
                didFail = true
                throw PhoneOutboxError.storageUnavailable
            }
        }
    }
}

private actor HeldResponse {
    private var started = false
    private var resume: CheckedContinuation<Void, Never>?
    private var ready: CheckedContinuation<Void, Never>?

    func wait() async {
        if started { return }
        await withCheckedContinuation {
            resume = $0
            started = true
            ready?.resume()
            ready = nil
        }
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { ready = $0 }
    }

    func release() {
        resume?.resume()
        resume = nil
    }
}

private func uuid() -> String { UUID().uuidString.lowercased() }

private func envelopeID(_ raw: Data) throws -> String {
    let header = try CanonicalJSON.object(raw)["header"] as? [String: String]
    return try XCTUnwrap(header?["envelope_id"])
}
