import XCTest
import CryptoKit
@testable import RelaySecurity
final class RelaySecurityTests: XCTestCase {
    func testCanonicalNumbersAndUnicode() throws {
        let raw=Data(#"{"b":1e20,"a":1e-7,"c":-0.0,"d":"é/\n","\ue000":2,"😀":1}"#.utf8)
        let expected=Data("{\"a\":1e-7,\"b\":100000000000000000000,\"c\":0,\"d\":\"é/\\n\",\"😀\":1,\"\u{e000}\":2}".utf8)
        XCTAssertEqual(try CanonicalJSON.normalize(raw),expected)
    }
    func testStrictWireRejectsDuplicatesAndBadUnicode() throws {
        for text in [#"{"a":1,"a":2}"#,#"{ "a":1}"#,#"{"a":NaN}"#,#"{"a":-0}"#,#"{"a":"\ud800"}"#,#"{"a":1e9999}"#,"[]"] {
            XCTAssertThrowsError(try CanonicalJSON.object(Data(text.utf8)),text)
        }
    }
    func testNativeLargeIntegersAreRejectedWithoutChangingFacts() throws {
        XCTAssertThrowsError(try CanonicalJSON.encode(["nested": ["n": Int64(9_007_199_254_740_993)]]))
        XCTAssertThrowsError(try CanonicalJSON.encode(["n": NSDecimalNumber(string: "9007199254740993")]))
        XCTAssertNoThrow(try CanonicalJSON.encode(["n": Double(9_007_199_254_740_992)]))
        for raw in ["{\"n\":9007199254740992}", "{\"n\":100000000000000000000}"] {
            XCTAssertNoThrow(try CanonicalJSON.object(Data(raw.utf8)))
        }
        XCTAssertThrowsError(try CanonicalJSON.object(Data("{\"n\":9007199254740993}".utf8)))
    }
    func testSigningKeyPolicy() throws {
        let yValues = [String(repeating: "00", count: 32), "01" + String(repeating: "00", count: 31),
            "26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc05",
            "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a"] +
            ["ec", "ed", "ee", "ef", "ff"].map { $0 + String(repeating: "ff", count: 30) + "7f" }
        for hex in yValues {
            for sign: UInt8 in [0, 128] {
                var key=Data(stride(from: 0, to: 64, by: 2).map { i in
                    UInt8(hex.dropFirst(i).prefix(2), radix: 16)!
                })
                key[31] |= sign
                XCTAssertThrowsError(try SigningPublicKeyPolicy.validate(key))
            }
        }
        let key=Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let ids=Dictionary(uniqueKeysWithValues:(RelayEnvelope.bindingFields+["receipt_key_id"]).map{($0,UUID().uuidString.lowercased())})
        XCTAssertThrowsError(try RelayPairing(identifiers: ids, recipientPublic: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
                                            devicePublic: key, receiptPublic: key))
    }
    func testRoundTripReceiptAndWrongIdentity() throws {
        let d=Curve25519.Signing.PrivateKey(),r=Curve25519.Signing.PrivateKey(),k=Curve25519.KeyAgreement.PrivateKey()
        let ids=Dictionary(uniqueKeysWithValues:(RelayEnvelope.bindingFields+["receipt_key_id"]).map{($0,UUID().uuidString.lowercased())})
        let p=try RelayPairing(identifiers:ids,recipientPublic:k.publicKey.rawRepresentation,
                              devicePublic:d.publicKey.rawRepresentation,receiptPublic:r.publicKey.rawRepresentation)
        let batch:[String:Any] = ["device_id":ids["device_id"]!,"batch_id":UUID().uuidString.lowercased(),"samples":[]]
        let env=try RelayEnvelope.seal(batch:batch,pairing:p,signingKey:d)
        let next=try RelayEnvelope.seal(batch:batch,pairing:p,signingKey:d)
        XCTAssertNotEqual(try CanonicalJSON.object(env)["enc"] as? String,
                          try CanonicalJSON.object(next)["enc"] as? String)
        let plain=try RelayEnvelope.open(env,pairing:p,key:k)
        XCTAssertEqual(try CanonicalJSON.encode(plain["batch"]!),try CanonicalJSON.encode(batch))
        let ack=try RelayEnvelope.signReceipt(env,pairing:p,key:r,commitID:UUID().uuidString.lowercased())
        XCTAssertNoThrow(try RelayEnvelope.verifyReceipt(ack,envelope:env,pairing:p))
        XCTAssertThrowsError(try RelayEnvelope.verifyReceipt(ack,envelope:next,pairing:p))
        XCTAssertThrowsError(try RelayEnvelope.open(env,pairing:p,key:Curve25519.KeyAgreement.PrivateKey()))
        var damaged=try CanonicalJSON.object(ack);damaged["commit_id"]=UUID().uuidString.lowercased()
        XCTAssertThrowsError(try RelayEnvelope.verifyReceipt(CanonicalJSON.encode(damaged),envelope:env,pairing:p))
    }
}
