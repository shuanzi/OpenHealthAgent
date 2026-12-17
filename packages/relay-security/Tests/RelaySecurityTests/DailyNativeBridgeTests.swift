import CryptoKit
import Foundation
import XCTest
@testable import RelaySecurity

final class DailyNativeBridgeTests: XCTestCase {
    private let warehouse = "10000000-0000-4000-8000-000000000001"
    private let key = "10000000-0000-4000-8000-000000000002"
    private let id = "10000000-0000-4000-8000-000000000003"

    private func request(_ purpose: String, action: String = "sign", payload: Data? = nil) throws -> NativeBridgeRequest {
        var object: [String: Any] = ["personal": true, "warehouse_id": warehouse,
                                   "key_id": key, "purpose": purpose, "action": action]
        if let payload { object["payload"] = RelayEnvelope.base64(payload) }
        return try NativeBridgeRequest(arguments: ["helper", "--personal-keychain-bridge"],
                                       data: JSONSerialization.data(withJSONObject: object))
    }

    func testDailySigningKeyCannotBeExportedOrUsedForOtherDomains() throws {
        XCTAssertEqual(try request("daily_signing", action: "create").purpose, .dailySigning)
        XCTAssertEqual(try request("daily_signing", action: "public").purpose, .dailySigning)
        XCTAssertThrowsError(try request("daily_signing", action: "load"))
        XCTAssertThrowsError(try request("daily_recipient", action: "load"))
        XCTAssertThrowsError(try request("daily_signing", payload: Data("OHA-RELAY-ENVELOPE-v1\n{}".utf8)))
        let envelope: [String: Any] = ["header": ["warehouse_id": warehouse, "daily_signing_key_id": key,
                                                "protocol": "oha-daily-v1"],
                                       "enc": "synthetic", "ciphertext": String(repeating: "A", count: 100_000)]
        let payload = Data("OHA-DAILY-ENVELOPE-v1\n".utf8) + (try CanonicalJSON.encode(envelope))
        XCTAssertEqual(try request("daily_signing", payload: payload).payload, payload)
        XCTAssertThrowsError(try request("result_signing", payload: payload))
        var wrong = envelope
        wrong["header"] = ["warehouse_id": id, "daily_signing_key_id": key, "protocol": "oha-daily-v1"]
        XCTAssertThrowsError(try request("daily_signing", payload: Data("OHA-DAILY-ENVELOPE-v1\n".utf8)
                                         + CanonicalJSON.encode(wrong)))
        XCTAssertThrowsError(try request("daily_signing", payload: Data(repeating: 65, count: 704 * 1024 + 1)))
    }

    func testDailyAdminCommandsAreBoundToWarehouseAndSeparateDomain() throws {
        var body: [String: Any] = ["protocol": "oha-daily-admin-v1", "action": "enable", "warehouse_id": warehouse,
            "request_id": id, "nonce": id, "device_id": id, "pairing_epoch": id, "grant_id": id,
            "policy_version": 1, "issued_at": 1_800_000_000, "daily_signing_key_id": id,
            "daily_recipient_key_id": id,
            "daily_signing_public": RelayEnvelope.base64(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)]
        let prefix = Data("OHA-DAILY-ADMIN-v1\n".utf8)
        XCTAssertNoThrow(try request("admin", payload: prefix + CanonicalJSON.encode(body)))
        XCTAssertThrowsError(try request("result_signing", payload: prefix + CanonicalJSON.encode(body)))
        body["warehouse_id"] = id
        XCTAssertThrowsError(try request("admin", payload: prefix + CanonicalJSON.encode(body)))
        body["warehouse_id"] = warehouse
        body["policy_version"] = true
        XCTAssertThrowsError(try request("admin", payload: prefix + CanonicalJSON.encode(body)))
        body["policy_version"] = 0
        XCTAssertThrowsError(try request("admin", payload: prefix + CanonicalJSON.encode(body)))
        body["policy_version"] = 1
        body["member_id"] = id
        XCTAssertThrowsError(try request("admin", payload: prefix + CanonicalJSON.encode(body)))
    }
}
