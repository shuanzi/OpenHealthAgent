import CryptoKit
import Foundation
import RelaySecurity
import XCTest
@testable import RelayPhone

private final class DailyKeys: PhoneKeyAccess, @unchecked Sendable {
    var data = [String: Data]()
    func saveNew(_ value: Data, warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws {
        guard data[keyID] == nil else { throw PhoneOutboxError.credentialUnavailable }
        data[keyID] = value
    }
    func load(warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws -> Data {
        guard let result = data[keyID] else { throw PhoneOutboxError.credentialUnavailable }
        return result
    }
    func delete(warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws { data[keyID] = nil }
}

final class DailyPhoneTests: XCTestCase {
    func testOfferConfirmationBoundToOriginalDeviceAndDisconnect() async throws {
        let fixture = try DailyFixture()
        defer { fixture.clear() }
        let box = fixture.outbox()
        try await box.activateFamily(fixture.pairing)
        var wrong = fixture.offer
        wrong["member_id"] = UUID().uuidString.lowercased()
        do {
            _ = try await box.dailyOffer(fixture.text(wrong))
            XCTFail("accepted different member")
        } catch PhoneOutboxError.invalidPairing {}
        let text = try fixture.text(fixture.offer)
        let scope = try await box.dailyOffer(text)
        let confirmed = try await box.acceptDailyOffer(text, scope: scope)
        XCTAssertEqual(confirmed.code.count, 6)
        var obj = try CanonicalJSON.object(Data(confirmed.json.utf8))
        let proof = try RelayEnvelope.unbase64(obj.removeValue(forKey: "proof"))
        XCTAssertTrue(try fixture.device.publicKey.isValidSignature(proof,
            for: Data("OHA-DAILY-DEVICE-v1\n".utf8) + CanonicalJSON.encode(obj)))
        let resumed = try await fixture.outbox().dailyEnrollment()
        XCTAssertEqual(resumed, .pending(confirmed))
        XCTAssertEqual(fixture.keys.data.count, 3)
        try await box.disconnect()
        XCTAssertEqual(fixture.keys.data.count, 1)
        let cached = try await box.dailyCached(date: "2026-12-15", groups: ["sleep"], hideScores: false)
        XCTAssertNil(cached.projection)
    }
}

private struct DailyFixture {
    let device = Curve25519.Signing.PrivateKey()
    let signer = Curve25519.Signing.PrivateKey()
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let keys = DailyKeys()
    let pairing: PhonePairing
    let offer: [String: Any]

    init() throws {
        func id() -> String { UUID().uuidString.lowercased() }
        let member = id()
        let family = PhoneFamilyBinding(inviteID: id(), memberID: member, inviteSHA256: String(repeating:"a", count:64),
                                        expiresAt: Date().addingTimeInterval(600), mailbox: nil)
        pairing = try PhonePairing(origin: URL(string:"https://relay.example")!, warehouseID:id(), deviceID:id(),
            epoch:id(), recipientKeyID:id(), deviceSigningKeyID:id(), receiptKeyID:id(), uploadPrincipalID:id(),
            uploadKeyID:id(), recipientPublic: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
            devicePublic: device.publicKey.rawRepresentation, receiptPublic: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
            family:family)
        keys.data[pairing.deviceSigningKeyID] = device.rawRepresentation
        keys.data[pairing.uploadKeyID] = Data(repeating: 3, count:32)
        offer = ["protocol":"oha-daily-offer-v1", "grant_id":id(), "expires_at":Int(Date().timeIntervalSince1970)+590,
                 "relay_origin":pairing.origin.absoluteString,"warehouse_id":pairing.warehouseID,
                 "member_id":member,"device_id":pairing.deviceID,"pairing_epoch":pairing.epoch,
                 "daily_signing_key_id":id(),"daily_signing_public":RelayEnvelope.base64(signer.publicKey.rawRepresentation),
                 "scope":["groups":["activity","body","heart","sleep"],"days":60,"briefs":false,"hide_scores":false] as [String:Any]]
    }
    func outbox() -> PhoneOutbox {
        PhoneOutbox(root:root.appendingPathComponent("box"), keys:keys) { _ in
            throw PhoneOutboxError.transportUnavailable
        }
    }
    func text(_ value: [String:Any]) throws -> String { String(decoding:try CanonicalJSON.encode(value),as:UTF8.self) }
    func clear() { try? FileManager.default.removeItem(at:root) }
}

private actor DailyNetwork {
    private var current, history: Data?
    private var requests: [String] = []
    var paths: [String] { requests }
    private var status = 200
    func set(_ current: Data?, _ history: Data?, status: Int = 200) {
        self.current = current
        self.history = history
        self.status = status
    }
    func fetch(_ request: URLRequest) throws -> PhoneHTTPResult {
        let url = try XCTUnwrap(request.url)
        XCTAssertNil(url.query)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNotNil(request.value(forHTTPHeaderField:"X-Relay-Signature"))
        XCTAssertNil(request.httpBody)
        requests.append(url.lastPathComponent)
        let value = url.lastPathComponent == "current" ? current : history
        if status == -1 { throw PhoneOutboxError.transportUnavailable }
        return PhoneHTTPResult(status:status,body:value ?? Data())
    }
}

extension DailyPhoneTests {
    func testEncryptedCacheIsScopedLazyAndCannotBeRewound() async throws {
        let f = try DailyFixture()
        defer { f.clear() }
        let network = DailyNetwork()
        let box = PhoneOutbox(root:f.root.appendingPathComponent("box"),keys:f.keys) { request in
            try await network.fetch(request)
        }
        try await box.activateFamily(f.pairing)
        let text = try f.text(f.offer)
        let scope = try await box.dailyOffer(text)
        let reply = try await box.acceptDailyOffer(text,scope:scope)
        let response = try CanonicalJSON.object(Data(reply.json.utf8))
        let recipient = try Curve25519.KeyAgreement.PublicKey(rawRepresentation:
            RelayEnvelope.unbase64(response["daily_recipient_public"]))
        let today = "2026-12-15", yesterday = "2026-12-14"
        let now = Int(Date().timeIntervalSince1970)
        let groups = Set(scope.groups)
        func seal(_ slot:String, _ rev:Int, history:Data? = nil, policy:Int = 1,
                  member:String? = nil, age:Int = 0) throws -> Data {
            var header: [String:Any] = ["protocol":"oha-daily-v1","slot":slot,"issued_at":now-age,
                "expires_at":now-age+(slot == "current" ? 172800 : 259200),"revision":rev,
                "policy_version":policy, "daily_recipient_key_id":response["daily_recipient_key_id"]!,
                "suite":"x25519-hkdf-sha256-chacha20poly1305", "history_ref":NSNull()]
            for key in ["warehouse_id","device_id","pairing_epoch","grant_id","daily_signing_key_id"] {
                header[key] = f.offer[key]
            }
            if let history { header["history_ref"] = ["revision":1,"sha256":PhoneRelayHTTP.digest(history)] as [String:Any] }
            let aad = try CanonicalJSON.encode(header)
            let day: [String:Any] = ["local_date":slot == "current" ? today : yesterday,
                "readiness":["score":8,"series":[],"factors":[],"action_label":"SYNTHETIC_SENSITIVE"] as [String:Any],
                "week":["current":["step_days":4,"zone_minutes":20,"sleep_nights":3]],
                "workouts":[["load":90]],"briefs":[],"trends":[],"sleep":["efficiency":80,"debt_hours":2.5]]
            let body: [String:Any] = ["schema":"daily_projection_v1","scope":scope.wire,
                "member_id":member ?? f.pairing.family!.memberID,"as_of_date":today,"timezone":"Asia/Shanghai",
                "algorithm_version":"v1","hide_scores_mode":false,"days":[day],
                "week_rows":slot == "current"
                    ? [["local_date":yesterday,"step_days":1],["local_date":today,"step_days":0]]
                    : [["local_date":"2026-12-06","step_days":1]],
                "history_status":slot == "history" || history != nil ? "available" : "empty"]
            var sender = try HPKE.Sender(recipientKey:recipient,ciphersuite:.Curve25519_SHA256_ChachaPoly,
                                         info:Data("OHA-DAILY-HPKE-v1\n".utf8)+aad)
            let ciphertext = try sender.seal(CanonicalJSON.encode(body),authenticating:aad)
            var obj: [String:Any] = ["header":header,"enc":RelayEnvelope.base64(sender.encapsulatedKey),
                                      "ciphertext":RelayEnvelope.base64(ciphertext)]
            obj["signature"] = try RelayEnvelope.base64(f.signer.signature(for:
                Data("OHA-DAILY-ENVELOPE-v1\n".utf8)+CanonicalJSON.encode(obj)))
            return try CanonicalJSON.encode(obj)
        }
        let history = try seal("history",1,age:100000)
        let current = try seal("current",2,history:history)
        await network.set(current,history)
        let todayView = try await box.refreshDaily(date:today,groups:groups,hideScores:false)
        XCTAssertEqual(todayView.state,"ready")
        let enrollment = try await f.outbox().dailyEnrollment()
        XCTAssertEqual(enrollment, .received(scope))
        let first = await network.paths
        XCTAssertEqual(first,["current"])
        let old = try await box.refreshDaily(date:yesterday,groups:groups,hideScores:false)
        XCTAssertEqual(old.expiresAt,Date(timeIntervalSince1970:Double(now+159200)))
        let oldAgain = try await box.refreshDaily(date:yesterday,groups:groups,hideScores:true)
        let calls = await network.paths
        XCTAssertEqual(calls,["current","current","history","current"])
        func row(_ snapshot: DailySnapshot) throws -> [String:Any] {
            let root = try JSONSerialization.jsonObject(with:XCTUnwrap(snapshot.projection)) as! [String:Any]
            return try XCTUnwrap((root["days"] as? [[String:Any]])?.first)
        }
        let oldRoot = try JSONSerialization.jsonObject(with: XCTUnwrap(oldAgain.projection)) as! [String: Any]
        let oldWeek = try XCTUnwrap(oldRoot["week_rows"] as? [[String: Any]])
        XCTAssertEqual(oldWeek.compactMap { $0["local_date"] as? String }, [yesterday])
        let tomorrow = try await box.dailyCached(date:"2026-12-16",groups:groups,hideScores:false)
        XCTAssertEqual(tomorrow.state, "waiting")
        XCTAssertNil(tomorrow.projection)
        XCTAssertEqual(try row(oldAgain)["local_date"] as? String,yesterday)
        XCTAssertTrue(try (row(oldAgain)["readiness"] as? [String:Any])?["score"] is NSNull)
        let hiddenSleep = try XCTUnwrap(row(oldAgain)["sleep"] as? [String:Any])
        XCTAssertTrue(hiddenSleep["efficiency"] is NSNull)
        XCTAssertTrue(hiddenSleep["debt_hours"] is NSNull)
        let reduced = try await f.outbox().dailyCached(date:today,groups:["sleep"],hideScores:false)
        XCTAssertTrue(try row(reduced)["readiness"] is NSNull)
        let totals = try XCTUnwrap((row(reduced)["week"] as? [String:Any])?["current"] as? [String:Any])
        XCTAssertTrue(totals["step_days"] is NSNull)
        XCTAssertEqual(totals["sleep_nights"] as? Int,3)
        let file = f.root.appendingPathComponent("box.daily/daily.plist")
        XCTAssertNil(try Data(contentsOf:file).range(of:Data("SYNTHETIC_SENSITIVE".utf8)))
        for invalid in [try seal("current",1),try seal("current",2),
                        try seal("current",3,member:UUID().uuidString.lowercased()),
                        try seal("current",3,age:172800)] {
            await network.set(invalid,nil)
            do {
                _ = try await box.refreshDaily(date:today,groups:groups,hideScores:false)
                XCTFail("accepted stale or cross-member payload")
            } catch RelayError.invalidProtocol {}
        }
        await network.set(nil,nil,status:-1)
        let offline = try await box.refreshDaily(date:today,groups:groups,hideScores:false)
        XCTAssertEqual(offline.state,"offline")
        XCTAssertNotNil(offline.projection)
        await network.set(try seal("current",3,policy:2),nil)
        let newer = try await box.refreshDaily(date:today,groups:groups,hideScores:false)
        XCTAssertEqual(newer.state,"ready")
        let removed = try await box.dailyCached(date:yesterday,groups:groups,hideScores:false)
        XCTAssertNil(removed.projection)
        await network.set(nil,nil,status:403)
        let denied = try await box.refreshDaily(date:today,groups:groups,hideScores:false)
        XCTAssertNil(denied.projection)
        let afterDenial = try await f.outbox().dailyEnrollment()
        XCTAssertEqual(afterDenial, .denied)
        let restart = try await f.outbox().dailyCached(date:today,groups:groups,hideScores:false)
        XCTAssertNil(restart.projection)
        let pairing = try await box.activePairing()
        XCTAssertEqual(pairing,f.pairing)
    }
}
