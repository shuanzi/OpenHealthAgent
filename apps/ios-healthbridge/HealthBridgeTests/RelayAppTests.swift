import XCTest
import CryptoKit
import HealthKit
import Security
import RelayPhone
import RelaySecurity
@testable import HealthBridge

@MainActor
final class RelayAppTests: XCTestCase {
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
        let data = try CanonicalJSON.encode([
            "protocol": "oha-relay-pairing-v1", "origin": origin,
            "warehouse_id": UUID().uuidString.lowercased(), "pairing_epoch": UUID().uuidString.lowercased(),
            "recipient_key_id": UUID().uuidString.lowercased(), "receipt_key_id": UUID().uuidString.lowercased(),
            "recipient_public": RelayEnvelope.base64(Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation),
            "receipt_public": RelayEnvelope.base64(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        ])
        return try RelayMacOffer(text: String(decoding: data, as: UTF8.self))
    }
    private func temporaryRoot() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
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
