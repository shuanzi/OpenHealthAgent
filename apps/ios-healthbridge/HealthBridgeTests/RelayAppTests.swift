import XCTest
import CryptoKit
import HealthKit
import Security
@testable import RelayPhone
import RelaySecurity
@testable import HealthBridge

@MainActor
final class RelayAppTests: XCTestCase {
    #if DEBUG && targetEnvironment(simulator)
    func testResultCacheEvictsAtDeadlineWhilePresentedOrClosedAndOnForeground() async throws {
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil,
                                               create: true).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = RelayAppKeys()
        let requests = ResultRequestCounter()
        let outboxRoot = root.appendingPathComponent("relay-outbox")
        var storage = PhoneFiles.Hooks()
        storage.simulateCompleteProtection = true
        let outbox = PhoneOutbox(root: outboxRoot, keys: keys, fileHooks: storage, resultHooks: storage) { _ in
            await requests.reject()
        }
        let controller = try RelayPhoneController(root: root, keys: keys, outbox: outbox)
        let signer = Curve25519.Signing.PrivateKey()
        var fields = offerFields()
        fields["protocol"] = "oha-relay-pairing-v2"
        fields["result_signing_key_id"] = UUID().uuidString.lowercased()
        fields["result_signing_public"] = RelayEnvelope.base64(signer.publicKey.rawRepresentation)
        let offer = try RelayMacOffer(text: String(decoding: CanonicalJSON.encode(fields), as: UTF8.self))
        _ = try await controller.prepare(offer: offer)
        let pairing = try XCTUnwrap(controller.draft)
        let resultKeys = try XCTUnwrap(pairing.resultKeys)
        try await outbox.activate(pairing, uploadKey: Data(repeating: 0x5a, count: 32))
        let resultRoot = outboxRoot.appendingPathExtension("results")
        let store = PhoneResultStore(root: resultRoot, hooks: storage)
        let resultFile = resultRoot.appendingPathComponent([pairing.warehouseID, pairing.deviceID, pairing.epoch].joined(separator: ".") + ".plist")
        let initialState = SyncViewState(isPaired: true, isRelay: true)
        let coordinator = SyncCoordinator(initialState: initialState, loadPairing: { nil }, loadSecret: { _ in nil },
            collect: { _, _ in throw CancellationError() }, synchronizeRemote: { _, _, _ in throw CancellationError() },
            localPendingCount: { 0 })
        let model = AppModel(coordinator: coordinator, initialState: initialState, authorizationRequest: { _ in [:] },
            selectionSave: { _ in }, pairingValidate: { _, _ in }, pairingCommit: { _, _ in }, retryFailedItems: {},
            relayController: controller)

        func seed(order: Int, expiresAt: Int64) throws -> Data {
            func uuid() -> String { UUID().uuidString.lowercased() }
            let binding = RelayResultBinding(warehouseID: pairing.warehouseID, deviceID: pairing.deviceID,
                epoch: pairing.epoch, envelopeID: uuid(), batchID: uuid(), commitID: uuid(),
                envelopeSHA256: String(repeating: "a", count: 64))
            let body = RelayResultBody(binding: binding, completedAt: expiresAt - 120, dailyMetrics: [])
            let wire = try RelayResultEnvelope.seal(body, pairing: pairing.resultPairing(resultKeys),
                                                   signingKey: signer, expiresAt: expiresAt)
            let anchor = PhoneResultStore.Anchor(binding: binding, confirmedAt: Date() - 1, order: order)
            let cache = PhoneResultStore.Cache(anchor: anchor, bytes: wire,
                                               expiresAt: Date(timeIntervalSince1970: Double(expiresAt)))
            try store.save(.init(anchors: [anchor], newestOrder: order, displayedOrder: order,
                                 displayedCommitID: binding.commitID, cache: cache), for: pairing)
            return wire
        }
        // Read the physical backing file directly so the assertion never triggers the purge.
        func inspectCache() throws -> Data? {
            try PropertyListDecoder().decode(PhoneResultStore.State.self, from: Data(contentsOf: resultFile)).cache?.bytes
        }
        func present() async throws {
            model.refreshProcessingResults()
            let deadline = ContinuousClock.now + .seconds(2)
            while model.resultRefreshing && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertFalse(model.resultRefreshing)
            XCTAssertNotNil(model.resultSnapshot?.latest)
        }
        func assertClockEvicted() async throws {
            let prior = await requests.count
            let deadline = ContinuousClock.now + .seconds(4)
            while try inspectCache() != nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertNil(try inspectCache())
            XCTAssertNil(model.resultSnapshot)
            let after = await requests.count
            XCTAssertEqual(after, prior)
        }

        let opening = try seed(order: 1, expiresAt: Int64(Date().timeIntervalSince1970) + 2)
        try await present()
        XCTAssertEqual(try inspectCache(), opening)
        try await assertClockEvicted()

        let oldDeadline = Int64(Date().timeIntervalSince1970) + 2
        _ = try seed(order: 2, expiresAt: oldDeadline)
        try await present()
        let newerDeadline = oldDeadline + 3
        let newer = try seed(order: 3, expiresAt: newerDeadline)
        try await present()
        // A stale expiry task must not clear the replacement at the old cutoff.
        let afterOldDeadline = Date(timeIntervalSince1970: Double(oldDeadline)) + 0.15
        try await Task.sleep(for: .seconds(max(0, afterOldDeadline.timeIntervalSinceNow)))
        XCTAssertEqual(try inspectCache(), newer)
        XCTAssertEqual(model.resultSnapshot?.expiresAt, Date(timeIntervalSince1970: Double(newerDeadline)))
        model.hideProcessingResults()
        XCTAssertNil(model.resultSnapshot)
        try await assertClockEvicted()

        let last = try seed(order: 4, expiresAt: Int64(Date().timeIntervalSince1970) - 5)
        XCTAssertEqual(try inspectCache(), last)
        model.setPaused(true)
        let prior = await requests.count
        await model.syncOnForeground()
        try await assertClockEvicted()
        let after = await requests.count
        XCTAssertEqual(after, prior)
    }
    #endif

    func testUnavailableProtectedStoresReopenAfterUnlockWithoutDiscardingModelEarly() {
        var available = false
        var builds = 0
        let host = ProtectedAppHost(stateName: nil, build: {
            builds += 1
            return .uiTest(stateName: builds == 1 ? "unavailable" : "relay-awaiting")
        }, dataAvailable: { available })
        host.reopenProtectedStores()
        XCTAssertEqual(builds, 1)
        XCTAssertFalse(host.model.isAvailable)
        available = true
        host.reopenProtectedStores()
        XCTAssertEqual(builds, 2)
        XCTAssertTrue(host.model.isAvailable)
        XCTAssertEqual(host.model.syncState.relayAwaitingMac, 1)
        host.reopenProtectedStores()
        XCTAssertEqual(builds, 2)
    }

    func testCanonicalOfferAliasCanReopenOriginalIdentityAndCleanupAfterRestart() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = RelayAppKeys()
        let offer = try macOffer(origin: "https://EXAMPLE.invalid:443/")
        let first = try RelayPhoneController(root: root, keys: keys)
        let registration = try await first.prepare(offer: offer)
        let reloaded = try RelayPhoneController(root: root, keys: keys)
        let same = try await reloaded.prepare(offer: offer)
        XCTAssertEqual(same, registration)
        XCTAssertTrue(reloaded.hasIdentity)
        XCTAssertEqual(keys.count, 1)
        try await reloaded.clear()
        XCTAssertFalse(reloaded.hasIdentity)
        XCTAssertEqual(keys.count, 0)
        let after = try RelayPhoneController(root: root, keys: keys)
        XCTAssertFalse(after.hasIdentity)
    }

    func testResultEnrollmentPinsMacSignerAndCreatesAndDeletesSeparateRecipient() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = RelayAppKeys()
        var fields = offerFields()
        fields["protocol"] = "oha-relay-pairing-v2"
        fields["result_signing_key_id"] = UUID().uuidString.lowercased()
        fields["result_signing_public"] = RelayEnvelope.base64(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        func parse(_ fields: [String: String]) throws -> RelayMacOffer {
            try RelayMacOffer(text: String(decoding: CanonicalJSON.encode(fields), as: UTF8.self))
        }
        XCTAssertThrowsError(try parse(fields.filter { $0.key != "result_signing_public" }))
        let offer = try parse(fields)
        let controller = try RelayPhoneController(root: root, keys: keys)
        let enrollment = try await controller.prepare(offer: offer)
        let publicFields = try CanonicalJSON.object(Data(enrollment.utf8))
        let pairing = try XCTUnwrap(controller.draft)
        let recipient = try XCTUnwrap(pairing.resultKeys)
        XCTAssertEqual(publicFields["protocol"] as? String, "oha-relay-device-enrollment-v2")
        XCTAssertEqual(publicFields["result_recipient_key_id"] as? String, recipient.recipientKeyID)
        XCTAssertEqual(try RelayEnvelope.unbase64(publicFields["result_recipient_public"], length: 32), recipient.recipientPublic)
        XCTAssertEqual(keys.count, 2)
        let secret = try keys.load(warehouseID: pairing.warehouseID, purpose: .resultRecipient, keyID: recipient.recipientKeyID)
        XCTAssertEqual(try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: secret).publicKey.rawRepresentation,
                       recipient.recipientPublic)
        XCTAssertThrowsError(try keys.load(warehouseID: pairing.warehouseID, purpose: .deviceSignature, keyID: recipient.recipientKeyID))
        let reopened = try RelayPhoneController(root: root, keys: keys)
        let again = try await reopened.prepare(offer: offer)
        XCTAssertEqual(again, enrollment)
        fields["result_signing_public"] = RelayEnvelope.base64(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        do { _ = try await reopened.prepare(offer: parse(fields)); XCTFail("Pinned Mac result key must not change") }
        catch PhoneOutboxError.ownerMismatch {}
        fields["protocol"] = "oha-relay-pairing-v1"
        XCTAssertThrowsError(try parse(fields))
        try await reopened.clear()
        XCTAssertEqual(keys.count, 0)
        XCTAssertFalse(reopened.hasIdentity)
    }

    func testTransportRotationRetainsPublicOwnerAndSurvivesReopen() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = RelayAppKeys()
        let offer = try macOffer()
        let first = try RelayPhoneController(root: root, keys: keys)
        _ = try await first.prepare(offer: offer)
        let old = try XCTUnwrap(first.draft)
        let export = try await first.renewTransportRegistration()
        let replacement = try XCTUnwrap(first.draft)
        XCTAssertEqual(old.deviceID, replacement.deviceID)
        XCTAssertEqual(old.deviceSigningKeyID, replacement.deviceSigningKeyID)
        XCTAssertEqual(old.devicePublic, replacement.devicePublic)
        XCTAssertNotEqual(old.uploadKeyID, replacement.uploadKeyID)
        XCTAssertEqual(keys.count, 1)
        let reopened = try RelayPhoneController(root: root, keys: keys)
        let stableExport = try await reopened.prepare(offer: offer)
        XCTAssertEqual(export, stableExport)
        try await reopened.clear()
        XCTAssertEqual(keys.count, 0)
    }

    func testFailedSigningKeyCreationKeepsClearableDraftAndNeverReplacesIdentity() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = RelayAppKeys()
        keys.refuseSave = true
        let controller = try RelayPhoneController(root: root, keys: keys)
        let offer = try macOffer()
        do { _ = try await controller.prepare(offer: offer); XCTFail("protected key must fail") } catch {}
        XCTAssertTrue(controller.hasIdentity)
        let oldID = controller.draft?.deviceID
        keys.refuseSave = false
        do { _ = try await controller.prepare(offer: offer); XCTFail("lost identity must not auto regenerate") } catch {}
        XCTAssertEqual(controller.draft?.deviceID, oldID)
        try await controller.clear()
        XCTAssertFalse(controller.hasIdentity)
    }

    func testSyntheticSourceHasFixedDataAndNeverRequestsHealthKitAuthorization() async throws {
        let source = SyntheticRelayHealthStore()
        let steps = try XCTUnwrap(HKObjectType.quantityType(forIdentifier: .stepCount))
        let first = try await source.anchoredChanges(for: steps, anchor: nil, limit: 1)
        XCTAssertEqual(first.records.count, 1)
        let next = try await source.anchoredChanges(for: steps, anchor: first.pageAnchor, limit: 1)
        XCTAssertTrue(next.records.isEmpty)
        do { try await source.requestReadAuthorization(readTypes: [steps]); XCTFail("must not call HealthKit") }
        catch is CancellationError {}
    }

    private func macOffer(origin: String = "https://example.invalid") throws -> RelayMacOffer {
        let data = try CanonicalJSON.encode(offerFields(origin: origin))
        return try RelayMacOffer(text: String(decoding: data, as: UTF8.self))
    }

    private func offerFields(origin: String = "https://example.invalid") -> [String: String] {
        [
            "protocol": "oha-relay-pairing-v1", "origin": origin,
            "warehouse_id": UUID().uuidString.lowercased(), "pairing_epoch": UUID().uuidString.lowercased(),
            "recipient_key_id": UUID().uuidString.lowercased(), "receipt_key_id": UUID().uuidString.lowercased(),
            "recipient_public": RelayEnvelope.base64(Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation),
            "receipt_public": RelayEnvelope.base64(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        ]
    }
    private func temporaryRoot() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
}

private actor ResultRequestCounter {
    private(set) var count = 0

    func reject() -> PhoneHTTPResult {
        count += 1
        return PhoneHTTPResult(status: 404, body: Data(#"{"error":"relay_request_rejected"}"#.utf8))
    }
}

private final class RelayAppKeys: PhoneKeyAccess, @unchecked Sendable {
    private var values: [String: Data] = [:]
    var refuseSave = false
    var count: Int { values.count }
    func saveNew(_ data: Data, warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws {
        if refuseSave { throw RelayError.unavailableKeychain(errSecInteractionNotAllowed) }
        values[warehouseID + purpose.rawValue + keyID] = data
    }
    func load(warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws -> Data {
        guard let value = values[warehouseID + purpose.rawValue + keyID] else { throw RelayError.unavailableKeychain(errSecItemNotFound) }
        return value
    }
    func delete(warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws {
        values.removeValue(forKey: warehouseID + purpose.rawValue + keyID)
    }
}

#if DEBUG
@MainActor
final class RM5QueueObservationTests: XCTestCase {
    func testResultsCollectionUsesTwoIndependentUploadSignals() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = UUID().uuidString.lowercased()
        let gate = RM5QueueObservation(session: session, directory: root, timeout: .seconds(1), testsResults: true)
        XCTAssertEqual(gate.beginCollection(groups: [.activity, .sleep]), [.activity])
        XCTAssertTrue(gate.blocksAutomaticUpload)
        let firstSignal = gate.commandURL
        try JSONSerialization.data(withJSONObject: ["session": session, "command": "upload"]).write(to: firstSignal)
        try await gate.waitForUpload()
        XCTAssertFalse(gate.blocksAutomaticUpload)
        XCTAssertEqual(gate.beginCollection(groups: [.activity, .sleep]), [.sleep])
        XCTAssertTrue(gate.blocksAutomaticUpload)
        XCTAssertNotEqual(gate.commandURL, firstSignal)
        let waiting = Task { try await gate.waitForUpload() }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(gate.blocksAutomaticUpload, "First upload signal must not release the second batch")
        try JSONSerialization.data(withJSONObject: ["session": session, "command": "upload_second"])
            .write(to: gate.commandURL, options: .atomic)
        try await waiting.value
        XCTAssertFalse(gate.blocksAutomaticUpload)
        XCTAssertEqual(gate.beginCollection(groups: [.activity, .sleep]), [])
        try gate.cleanup()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testObservationRequiresIsolatedAppAndCanonicalSession() {
        let id = UUID().uuidString.lowercased()
        XCTAssertNil(RM5QueueObservation.fromEnvironment(bundle: "local.openhealthagent.HealthBridge", environment: ["RM5_QUEUE_OBSERVATION": id]))
        XCTAssertNil(RM5QueueObservation.fromEnvironment(bundle: RM5QueueObservation.bundle, environment: ["RM5_QUEUE_OBSERVATION": "invalid"]))
        XCTAssertNotNil(RM5QueueObservation.fromEnvironment(bundle: RM5QueueObservation.bundle, environment: ["RM5_QUEUE_OBSERVATION": id]))
    }

    func testObservationWaitsForMatchingPublicSignalThenCleansIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString.lowercased()
        let gate = RM5QueueObservation(session: id, directory: root, timeout: .seconds(3))
        let waiting = Task { try await gate.waitForUpload() }
        try Data("{\"session\":".utf8).write(to: gate.commandURL)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(gate.blocksAutomaticUpload)
        try JSONSerialization.data(withJSONObject: ["session": id, "command": "upload"]).write(to: gate.commandURL, options: .atomic)
        try await waiting.value
        XCTAssertFalse(gate.blocksAutomaticUpload)
        XCTAssertTrue(FileManager.default.fileExists(atPath: gate.commandURL.path))
        try gate.cleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: gate.commandURL.path))
    }

    func testObservationTimeoutOrWrongSessionNeverReleasesUpload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for wrong in [false, true] {
            let gate = RM5QueueObservation(session: UUID().uuidString.lowercased(), directory: root, timeout: .milliseconds(100))
            if wrong { try Data("{\"session\":\"other\",\"command\":\"upload\"}".utf8).write(to: gate.commandURL) }
            do { try await gate.waitForUpload(); XCTFail("must remain held") } catch {}
            XCTAssertTrue(gate.blocksAutomaticUpload)
            try gate.cleanup()
        }
    }
}
#endif
