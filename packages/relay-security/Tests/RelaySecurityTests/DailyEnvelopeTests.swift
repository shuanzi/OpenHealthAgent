import CryptoKit
import XCTest
@testable import RelaySecurity

final class DailyEnvelopeTests: XCTestCase {
    func testPythonEnvelopesAndDeadline() throws {
        var path = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { path.deleteLastPathComponent() }
        let data = try Data(contentsOf: path.appendingPathComponent("fixtures/daily_display_v1.json"))
        let vector = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        let current = try CanonicalJSON.encode(vector["current"]!)
        let history = try CanonicalJSON.encode(vector["history"]!)
        let keys = try RelayEnvelope.unbase64(vector["synthetic_recipient"])
        let signing = try RelayEnvelope.unbase64(vector["signing_public"])
        let now = vector["now"] as! Int
        let ids = (vector["binding"] as! [String:Any]).compactMapValues { $0 as? String }
        func read(_ raw: Data, _ slot: String, _ seconds: Int, _ binding: [String:String]) throws -> DailyEnvelope {
            try DailyEnvelope.open(raw, slot: slot, identifiers: binding, signing: signing,
                                   recipient: keys, now: Date(timeIntervalSince1970: Double(now + seconds)))
        }
        let invalidKey = try RelayEnvelope.unbase64(vector["invalid_signing_public"])
        let verifier = try Curve25519.Signing.PublicKey(rawRepresentation:invalidKey)
        let invalid = vector["invalid_envelopes"] as! [String:[[String:Any]]]
        let durations = vector["invalid_ttls"] as! [String:[Int]]
        for slot in ["current","history"] {
            let values = try XCTUnwrap(invalid[slot])
            let ttls = try XCTUnwrap(durations[slot])
            XCTAssertEqual(values.count,ttls.count)
            for (item,ttl) in zip(values,ttls) {
                var unsigned = item
                let signature = try RelayEnvelope.unbase64(unsigned.removeValue(forKey:"signature"))
                XCTAssertTrue(try verifier.isValidSignature(signature,
                    for:Data("OHA-DAILY-ENVELOPE-v1\n".utf8) + CanonicalJSON.encode(unsigned)))
                let header = item["header"] as! [String:Any]
                XCTAssertEqual(header["expires_at"] as? Int,now + ttl)
                // Two seconds before issuance, so zero and negative TTL cannot fail via expiry alone.
                XCTAssertThrowsError(try DailyEnvelope.open(CanonicalJSON.encode(item),slot:slot,
                    identifiers:ids,signing:invalidKey,recipient:keys,now:Date(timeIntervalSince1970:Double(now-2))))
            }
        }
        for seconds in vector["valid_offsets"] as! [Int] {
            let item = try read(current, "current", seconds, ids)
            XCTAssertEqual(item.projection, try CanonicalJSON.encode(vector["day"]!))
            XCTAssertEqual(item.history, try read(history, "history", seconds, ids).reference)
        }
        for seconds in vector["expired_offsets"] as! [Int] {
            XCTAssertThrowsError(try read(current, "current", seconds, ids))
        }
        for seconds in vector["history_expired_offsets"] as! [Int] {
            XCTAssertThrowsError(try read(history, "history", seconds, ids))
        }
        XCTAssertThrowsError(try read(current, "history", 0, ids))
        XCTAssertThrowsError(try read(current, "current", -301, ids))
        for key in ids.keys {
            var wrong = ids
            wrong[key] = UUID().uuidString.lowercased()
            XCTAssertThrowsError(try read(current, "current", 0, wrong))
        }
        var bad = vector["current"] as! [String:Any]
        bad["enc"] = vector["synthetic_recipient"]
        XCTAssertThrowsError(try read(CanonicalJSON.encode(bad), "current", 0, ids))
    }
}
