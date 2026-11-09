import CryptoKit
import Foundation
import LocalAuthentication
import Security
import UIKit
import XCTest
import RelaySecurity
@testable import RelayPhone

/// Opt-in physical-device evidence. Never runs in the normal app container.
@MainActor
final class RelayDeviceAcceptanceTests: XCTestCase {
    private var fixtures: [DeviceFixture] = []

    override func setUpWithError() throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Physical iPhone required; simulator is not Data Protection evidence")
        #else
        guard Bundle.main.bundleIdentifier == "local.openhealthagent.rm4synthetic.HealthBridge" else {
            throw XCTSkip("Requires the isolated RM4 synthetic signing configuration")
        }
        XCTAssertTrue(UIApplication.shared.isProtectedDataAvailable)
        try DeviceFixture.recoverCleanup()
        #endif
    }

    override func tearDownWithError() throws {
        for fixture in fixtures { try fixture.cleanup() }
        fixtures = []
    }

    private func fixture() throws -> DeviceFixture {
        let value = try DeviceFixture()
        fixtures.append(value)
        return value
    }

    func testInterruptedJournalPreparationCanRecoverBeforeKeyCreation() throws {
        let fm = FileManager.default
        for partialJournal in [false, true] {
            let warehouse = deviceUUID()
            let stage = DeviceFixture.registry.appendingPathComponent(".preparing-" + warehouse)
            try fm.createDirectory(at: stage, withIntermediateDirectories: true,
                                   attributes: [.protectionKey: FileProtectionType.complete])
            if partialJournal {
                try Data("incomplete-public-journal".utf8).write(to: stage.appendingPathComponent("cleanup.json"),
                                                               options: .completeFileProtection)
            }
            try DeviceFixture.recoverCleanup()
            XCTAssertFalse(fm.fileExists(atPath: stage.path))
        }
        // A published journal is never discarded merely because it is unreadable.
        let published = DeviceFixture.registry.appendingPathComponent(deviceUUID())
        try fm.createDirectory(at: published, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: published) }
        XCTAssertThrowsError(try DeviceFixture.recoverCleanup())
        XCTAssertTrue(fm.fileExists(atPath: published.path))
    }

    func testNativeKeychainProtectionIsolationAndDeletion() throws {
        let f = try fixture()
        let keys = try RelayKeychain(warehouseID: f.pairing.warehouseID)
        XCTAssertEqual(try keys.load(purpose: .deviceSignature, keyID: f.pairing.deviceSigningKeyID),
                       f.device.rawRepresentation)
        var query = f.keyQuery
        query[kSecReturnAttributes] = true
        var result: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &result), errSecSuccess)
        let attributes = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        XCTAssertEqual(attributes[kSecAttrSynchronizable as String] as? Bool, false)
        XCTAssertThrowsError(try keys.saveNew(f.upload, purpose: .deviceSignature,
                                             keyID: f.pairing.deviceSigningKeyID))
        XCTAssertThrowsError(try keys.load(purpose: .upload, keyID: f.pairing.deviceSigningKeyID))
        XCTAssertThrowsError(try keys.load(purpose: .deviceSignature, keyID: deviceUUID()))
        let other = try RelayKeychain(warehouseID: deviceUUID())
        XCTAssertThrowsError(try other.load(purpose: .deviceSignature, keyID: f.pairing.deviceSigningKeyID))
        try keys.delete(purpose: .deviceSignature, keyID: f.pairing.deviceSigningKeyID)
        XCTAssertThrowsError(try keys.load(purpose: .deviceSignature, keyID: f.pairing.deviceSigningKeyID))
    }

    func testProtectedStagingAndFailedWritePreserveOriginalBytes() throws {
        let f = try fixture()
        let root = f.root.appendingPathComponent("files")
        let data = Data("RM4_DEVICE_SYNTHETIC_ONLY".utf8)
        var files = PhoneFiles(root: root, hooks: .init(beforeWriting: { stage in
            try assertProtected(stage)
            XCTAssertEqual(try Data(contentsOf: stage).count, 0)
        }, beforePublishing: { stage, _ in try assertProtected(stage) }))
        try files.write(data, to: "sample")
        try assertProtected(root)
        try assertProtected(root.appendingPathComponent("sample"))
        files.hooks.beforePublishing = { _, _ in throw PhoneOutboxError.storageUnavailable }
        XCTAssertThrowsError(try files.write(Data("replacement".utf8), to: "sample"))
        XCTAssertEqual(try files.read("sample", limit: 1024), data)
        XCTAssertEqual(try files.names(), ["sample"])
    }

    func testRealKeysAndFilesKeepA1RejectForgedA2ReconnectAndCleanOnValidA2() async throws {
        let f = try fixture()
        let now = Date()
        var box = f.outbox()
        try await box.activate(f.pairing, uploadKey: f.upload)
        let batchID = deviceUUID()
        _ = try await box.enqueue(batch: f.batch(batchID), checkpoint: Data("checkpoint".utf8), now: now)
        let unsent = try await box.synchronize(now: now)
        XCTAssertEqual(unsent.pendingUpload, 1)
        let noEnvelope = await f.relay.envelope
        XCTAssertNil(noEnvelope)
        try await box.markCheckpointCommitted(batchID)
        let a1 = try await box.synchronize(now: now)
        XCTAssertEqual(a1.awaitingMac, 1)
        let entry = f.root.appendingPathComponent("outbox/\(batchID).plist")
        try assertProtected(entry)
        let before = try Data(contentsOf: entry)
        let savedEnvelope = await f.relay.envelope
        let envelope = try XCTUnwrap(savedEnvelope)
        let receipt = try RelayEnvelope.signReceipt(envelope, pairing: f.pairing.cryptoPairing(),
                                                     key: f.receipt, commitID: deviceUUID())
        var forged = try CanonicalJSON.object(receipt)
        forged["signature"] = RelayEnvelope.base64(Data(repeating: 0, count: 64))
        await f.relay.setReceipt(try CanonicalJSON.encode(forged))
        do { _ = try await box.synchronize(now: now + 61); XCTFail("Forged A2 must fail") }
        catch { XCTAssertEqual(error as? PhoneOutboxError, .invalidRelayResponse) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: entry.path))
        try await box.disconnect()
        box = f.outbox()
        let owner = try await box.owner()
        let active = try await box.activePairing()
        XCTAssertEqual(owner, f.pairing)
        XCTAssertNil(active)
        XCTAssertThrowsError(try f.keys.load(warehouseID: f.pairing.warehouseID, purpose: .upload,
                                            keyID: f.pairing.uploadKeyID))
        XCTAssertEqual(try f.keys.load(warehouseID: f.pairing.warehouseID, purpose: .deviceSignature,
                                      keyID: f.pairing.deviceSigningKeyID), f.device.rawRepresentation)
        try await box.activate(f.pairing, uploadKey: f.upload)
        try await box.retryAttention()
        let restored = try await box.snapshot()
        XCTAssertEqual(restored.unconfirmedCount, 1)
        XCTAssertFalse(before.isEmpty)
        await f.relay.setReceipt(receipt)
        let a2 = try await box.synchronize(now: now + 62)
        XCTAssertEqual(a2.unconfirmedCount, 0)
        XCTAssertNotNil(a2.lastCommittedAt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: entry.path))
        try await box.deleteLocalData(clearCheckpoint: {})
        let deletedOwner = try await box.owner()
        XCTAssertNil(deletedOwner)
        XCTAssertThrowsError(try f.keys.load(warehouseID: f.pairing.warehouseID, purpose: .deviceSignature,
                                            keyID: f.pairing.deviceSigningKeyID))
    }

    /// Explicitly selected only after the operator is ready; no simulated lock or automatic unlock.
    func testManualProtectedDataUnavailableAndRecovery() async throws {
        guard ProcessInfo.processInfo.environment["RM4_DEVICE_LOCK_PROBE"] == "1" else {
            throw XCTSkip("Manual iPhone lock check is opt-in")
        }
        let f = try fixture()
        let file = f.root.appendingPathComponent("protected/sample")
        let files = PhoneFiles(root: file.deletingLastPathComponent())
        let value = Data("RM4_LOCK_SYNTHETIC_ONLY".utf8)
        try files.write(value, to: "sample")
        let task = UIApplication.shared.beginBackgroundTask(withName: "RM4SyntheticProtection")
        defer { if task != .invalid { UIApplication.shared.endBackgroundTask(task) } }
        print("RM4_DEVICE_LOCK_READY")
        let deadline = Date() + 180
        while UIApplication.shared.isProtectedDataAvailable && Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        let unavailable = !UIApplication.shared.isProtectedDataAvailable
        XCTAssertTrue(unavailable, "No real protected-data-unavailable state observed")
        if unavailable {
            XCTAssertThrowsError(try Data(contentsOf: file))
            do {
                _ = try f.keys.load(warehouseID: f.pairing.warehouseID, purpose: .deviceSignature,
                                    keyID: f.pairing.deviceSigningKeyID)
                XCTFail("Native key remained readable while protected data unavailable")
            } catch RelayError.unavailableKeychain(let status) {
                XCTAssertEqual(status, errSecInteractionNotAllowed)
            }
            print("RM4_DEVICE_LOCK_DENIAL_OBSERVED")
        }
        let recoveryDeadline = Date() + 180
        while !UIApplication.shared.isProtectedDataAvailable && Date() < recoveryDeadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(UIApplication.shared.isProtectedDataAvailable)
        XCTAssertEqual(try Data(contentsOf: file), value)
        XCTAssertEqual(try f.keys.load(warehouseID: f.pairing.warehouseID, purpose: .deviceSignature,
                                      keyID: f.pairing.deviceSigningKeyID), f.device.rawRepresentation)
        print("RM4_DEVICE_UNLOCK_RECOVERY_OBSERVED")
    }
}

private func deviceUUID() -> String { UUID().uuidString.lowercased() }

/// Creates a real pending queue for the production App's lifecycle check, in the isolated bundle only.
/// Native setup/verification hosts use the existing UI fixture argument so they cannot race the App scheduler.
@MainActor
final class RelayDeviceLifecycleTests: XCTestCase {
    private struct Journal: Codable {
        let pairing: PhonePairing
        let batchID: String
        var batchHash: String?
        var envelopeHash: String?
    }
    private var support: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }
    private var appRoot: URL { support.appendingPathComponent("HealthBridge") }
    private var journalFiles: PhoneFiles { PhoneFiles(root: support.appendingPathComponent("RM4DeviceLifecycle")) }

    func testProductionQueueLifecycle() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Requires a physical iPhone")
        #endif
        let phase = ProcessInfo.processInfo.environment["RM4_DEVICE_LIFECYCLE_PHASE"]
        guard let phase, ["prepare", "verify", "cleanup"].contains(phase),
              Bundle.main.bundleIdentifier == "local.openhealthagent.rm4synthetic.HealthBridge",
              ProcessInfo.processInfo.arguments.contains("--ui-test-state") else {
            throw XCTSkip("Requires isolated synthetic bundle and an explicit lifecycle phase")
        }
        XCTAssertTrue(UIApplication.shared.isProtectedDataAvailable)
        if phase == "prepare" { try await prepare() }
        else { try await verifyOrClean(clean: phase == "cleanup") }
    }

    private func prepare() async throws {
        let root = appRoot.appendingPathComponent("relay-outbox")
        guard try journalFiles.read("journal.json", limit: 16_384) == nil,
              try PhoneFiles(root: root).names().isEmpty else {
            throw PhoneOutboxError.removalPending
        }
        let device = Curve25519.Signing.PrivateKey()
        let recipient = Curve25519.KeyAgreement.PrivateKey()
        let receipt = Curve25519.Signing.PrivateKey()
        let upload = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let pairing = try PhonePairing(origin: URL(string: "https://synthetic.invalid")!, warehouseID: deviceUUID(),
            deviceID: deviceUUID(), epoch: deviceUUID(), recipientKeyID: deviceUUID(), deviceSigningKeyID: deviceUUID(),
            receiptKeyID: deviceUUID(), uploadPrincipalID: deviceUUID(), uploadKeyID: deviceUUID(),
            recipientPublic: recipient.publicKey.rawRepresentation, devicePublic: device.publicKey.rawRepresentation,
            receiptPublic: receipt.publicKey.rawRepresentation)
        var journal = Journal(pairing: pairing, batchID: deviceUUID())
        // All public cleanup identifiers are durable before any key is created.
        try journalFiles.write(JSONEncoder().encode(journal), to: "journal.json")
        let keys = PhoneKeychain()
        try keys.saveNew(device.rawRepresentation, warehouseID: pairing.warehouseID, purpose: .deviceSignature,
                         keyID: pairing.deviceSigningKeyID)
        let peer = DeviceRelay()
        let box = PhoneOutbox(root: root, keys: keys, send: { try await peer.send($0) })
        try await box.activate(pairing, uploadKey: upload)
        let batch = try CanonicalJSON.encode(["batch_id": journal.batchID, "device_id": pairing.deviceID,
                                              "synthetic": "RM4_DEVICE_LIFECYCLE_ONLY"])
        _ = try await box.enqueue(batch: batch, checkpoint: nil)
        let a1 = try await box.synchronize()
        XCTAssertEqual(a1.awaitingMac, 1)
        let saved = await peer.envelope
        journal.batchHash = PhoneRelayHTTP.digest(batch)
        journal.envelopeHash = PhoneRelayHTTP.digest(try XCTUnwrap(saved))
        try journalFiles.write(JSONEncoder().encode(journal), to: "journal.json")
        print("RM4_DEVICE_LIFECYCLE_PREPARED")
    }

    private func verifyOrClean(clean: Bool) async throws {
        let raw = try XCTUnwrap(journalFiles.read("journal.json", limit: 16_384))
        let journal = try JSONDecoder().decode(Journal.self, from: raw)
        let pairing = journal.pairing
        let root = appRoot.appendingPathComponent("relay-outbox")
        let box = PhoneOutbox(root: root)
        let owner = try await box.owner()
        if let owner { XCTAssertEqual(owner, pairing); guard owner == pairing else { throw PhoneOutboxError.ownerMismatch } }
        if !clean {
            XCTAssertEqual(owner, pairing)
            let state = try await box.snapshot()
            XCTAssertGreaterThanOrEqual(state.unconfirmedCount, 1)
            let record = try XCTUnwrap(PhoneFiles(root: root).read(journal.batchID + ".plist", limit: 3 * 1024 * 1024))
            let entry = try XCTUnwrap(PropertyListSerialization.propertyList(from: record, format: nil) as? [String: Any])
            XCTAssertEqual(PhoneRelayHTTP.digest(try XCTUnwrap(entry["batch"] as? Data)), journal.batchHash)
            XCTAssertEqual(PhoneRelayHTTP.digest(try XCTUnwrap(entry["envelope"] as? Data)), journal.envelopeHash)
            XCTAssertNil(entry["verifiedReceipt"])
            let key = try PhoneKeychain().load(warehouseID: pairing.warehouseID, purpose: .deviceSignature,
                                               keyID: pairing.deviceSigningKeyID)
            XCTAssertEqual(try Curve25519.Signing.PrivateKey(rawRepresentation: key).publicKey.rawRepresentation,
                           pairing.devicePublic)
            print("RM4_DEVICE_LIFECYCLE_QUEUE_AND_IDENTITY_RETAINED")
            return
        }
        let checkpointRoot = appRoot.appendingPathComponent("relay-checkpoints")
        try await box.deleteLocalData(clearCheckpoint: {
            if FileManager.default.fileExists(atPath: checkpointRoot.path) {
                try FileManager.default.removeItem(at: checkpointRoot)
            }
        })
        let keys = PhoneKeychain()
        for (purpose, id) in [(RelayKeyPurpose.deviceSignature, pairing.deviceSigningKeyID), (.upload, pairing.uploadKeyID)] {
            try keys.delete(warehouseID: pairing.warehouseID, purpose: purpose, keyID: id)
            do {
                _ = try keys.load(warehouseID: pairing.warehouseID, purpose: purpose, keyID: id)
                XCTFail("Synthetic lifecycle key was not deleted")
            } catch RelayError.unavailableKeychain(errSecItemNotFound) {}
        }
        let remaining = try await box.snapshot()
        XCTAssertEqual(remaining.unconfirmedCount, 0)
        try journalFiles.remove("journal.json")
        print("RM4_DEVICE_LIFECYCLE_CLEANED")
    }
}

private func assertProtected(_ url: URL) throws {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    XCTAssertEqual(attributes[.protectionKey] as? FileProtectionType, .complete)
    XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
}

private struct DeviceFixture {
    static var registry: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RM4DeviceAcceptance", isDirectory: true)
    }
    let root: URL
    let device = Curve25519.Signing.PrivateKey()
    let recipient = Curve25519.KeyAgreement.PrivateKey()
    let receipt = Curve25519.Signing.PrivateKey()
    let upload = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    let keys = PhoneKeychain()
    let pairing: PhonePairing
    let relay = DeviceRelay()

    init() throws {
        pairing = try PhonePairing(origin: URL(string: "https://synthetic.invalid")!, warehouseID: deviceUUID(),
            deviceID: deviceUUID(), epoch: deviceUUID(), recipientKeyID: deviceUUID(), deviceSigningKeyID: deviceUUID(),
            receiptKeyID: deviceUUID(), uploadPrincipalID: deviceUUID(), uploadKeyID: deviceUUID(),
            recipientPublic: recipient.publicKey.rawRepresentation, devicePublic: device.publicKey.rawRepresentation,
            receiptPublic: receipt.publicKey.rawRepresentation)
        root = Self.registry.appendingPathComponent(pairing.warehouseID)
        // Publish only a complete public journal, before any native key can exist.
        // A .preparing directory is never used for key creation or queue writes.
        let stage = Self.registry.appendingPathComponent(".preparing-" + pairing.warehouseID)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.complete])
        try JSONEncoder().encode(pairing).write(to: stage.appendingPathComponent("cleanup.json"),
                                                options: [.atomic, .completeFileProtection])
        try FileManager.default.moveItem(at: stage, to: root)
        try keys.saveNew(device.rawRepresentation, warehouseID: pairing.warehouseID, purpose: .deviceSignature,
                         keyID: pairing.deviceSigningKeyID)
    }

    var keyQuery: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword,
         kSecAttrService: "local.openhealthagent.relay.v1." + pairing.warehouseID,
         kSecAttrAccount: "deviceSignature:" + pairing.deviceSigningKeyID,
         kSecAttrSynchronizable: false, kSecUseDataProtectionKeychain: true]
    }

    func outbox() -> PhoneOutbox {
        PhoneOutbox(root: root.appendingPathComponent("outbox"), keys: keys,
                    send: { try await relay.send($0) })
    }
    func batch(_ id: String) -> Data {
        Data("{\"batch_id\":\"\(id)\",\"device_id\":\"\(pairing.deviceID)\",\"synthetic\":true}".utf8)
    }
    func cleanup() throws { try Self.clean(root) }
    static func recoverCleanup() throws {
        guard FileManager.default.fileExists(atPath: registry.path) else { return }
        for directory in try FileManager.default.contentsOfDirectory(at: registry, includingPropertiesForKeys: nil) {
            if directory.lastPathComponent.hasPrefix(".preparing-"),
               RelayEnvelope.validUUID(String(directory.lastPathComponent.dropFirst(".preparing-".count))),
               try FileManager.default.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType == .typeDirectory {
                try FileManager.default.removeItem(at: directory)
                continue
            }
            try clean(directory)
        }
    }
    private static func clean(_ directory: URL) throws {
        let p = try JSONDecoder().decode(PhonePairing.self, from: Data(contentsOf: directory.appendingPathComponent("cleanup.json")))
        let keys = PhoneKeychain()
        for (purpose, id) in [(RelayKeyPurpose.deviceSignature, p.deviceSigningKeyID), (.upload, p.uploadKeyID)] {
            try keys.delete(warehouseID: p.warehouseID, purpose: purpose, keyID: id)
            do {
                _ = try keys.load(warehouseID: p.warehouseID, purpose: purpose, keyID: id)
                throw PhoneOutboxError.credentialUnavailable
            } catch RelayError.unavailableKeychain(errSecItemNotFound) {}
        }
        try FileManager.default.removeItem(at: directory)
    }
}

/// In-process protocol peer, not remote or native-Mac evidence. It never opens a socket.
private actor DeviceRelay {
    private(set) var envelope: Data?
    private var receipt: Data?
    func setReceipt(_ data: Data) { receipt = data }
    func send(_ request: URLRequest) throws -> PhoneHTTPResult {
        if let body = request.httpBody { envelope = body }
        guard let envelope else {
            return PhoneHTTPResult(status: 404, body: Data(#"{"error":"relay_request_rejected"}"#.utf8))
        }
        let header = try XCTUnwrap(CanonicalJSON.object(envelope)["header"] as? [String: String])
        let id = try XCTUnwrap(header["envelope_id"])
        if request.httpBody == nil, request.url?.lastPathComponent != id {
            return PhoneHTTPResult(status: 404, body: Data(#"{"error":"relay_request_rejected"}"#.utf8))
        }
        var status: [String: Any] = ["protocol": "oha-relay-status-v1", "status": receipt == nil ? "queued" : "committed",
            "first_accepted_at": 1_900_000_000, "expires_at": 1_900_259_200,
            "envelope_id": id, "envelope_sha256": PhoneRelayHTTP.digest(envelope)]
        if let receipt { status["receipt"] = try CanonicalJSON.object(receipt) }
        return PhoneHTTPResult(status: request.httpBody == nil ? 200 : 202, body: try CanonicalJSON.encode(status))
    }
}
