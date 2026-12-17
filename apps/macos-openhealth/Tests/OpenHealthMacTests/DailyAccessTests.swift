import Foundation
import XCTest
@testable import OpenHealthMacCore

final class DailyAccessTests: XCTestCase {
    func testIndependentNestedScopeConfirmationAndBinding() throws {
        let offer = try JSONDecoder().decode([String: JSONValue].self, from: Data(#"{"device_id":"00000000-0000-4000-8000-000000000001","grant_id":"00000000-0000-4000-8000-000000000001","pairing_epoch":"00000000-0000-4000-8000-000000000001","protocol":"oha-daily-offer-v1","scope":{"briefs":false,"days":60,"groups":["activity","body","heart","sleep"],"hide_scores":false}}"#.utf8))
        let invitation = DailyOfferResponse(offer: offer)
        XCTAssertEqual(Data(try invitation.json.utf8), try invitation.canonical())
        let response = #"{"device_id":"00000000-0000-4000-8000-000000000001","grant_id":"00000000-0000-4000-8000-000000000001","offer_sha256":"5d0929054082a5a48ccae0a6e95013228c7dc86dfb93005038fe13a70d70ca3f","pairing_epoch":"00000000-0000-4000-8000-000000000001","proof":"synthetic","protocol":"oha-daily-response-v1","scope":{"briefs":false,"days":60,"groups":["activity","body","heart","sleep"],"hide_scores":false}}"#
        XCTAssertEqual(try invitation.confirmation(from: response).code, "843647")
        XCTAssertThrowsError(try invitation.confirmation(from: response.replacingOccurrences(of: "oha-daily-response-v1", with: "oha-family-pair-v1")))
        XCTAssertThrowsError(try invitation.confirmation(from: String(repeating: "x", count: 8193)))
    }

    func testScopeNarrowingAndAdminEndpointDoNotResetPairing() throws {
        let scope = DailyAccessScope()
        XCTAssertFalse(scope.briefs)
        XCTAssertTrue(DailyAccessScope(groups: ["sleep"], days: 1, hideScores: true).isSubset(of: scope))
        XCTAssertFalse(DailyAccessScope(briefs: true).isSubset(of: scope))
        XCTAssertFalse(DailyAccessScope(days: 61).isSubset(of: scope))
        XCTAssertFalse(scope.isSubset(of: DailyAccessScope(hideScores: true)))
        let config = try DesktopAdminConfig(protocolName: "oha-desktop-admin-v1", origin: "http://127.0.0.1:18787",
                                             token: String(repeating: "A", count: 43))
        let request = try DesktopAdminClient(config: config).request(for: .daily(operation: .offers,
            body: ["scope": scope.value, "device_id": .string("device"), "pairing_epoch": .string("epoch")]))
        XCTAssertEqual(request.url?.path, "/local/v2/daily/offers")
        XCTAssertEqual(request.httpMethod, "POST")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertNil(body["member_id"])
        let wire = try XCTUnwrap(body["scope"] as? [String: Any])
        XCTAssertEqual(wire["hide_scores"] as? Bool, false)
        XCTAssertEqual(wire["briefs"] as? Bool, false)
    }

    func testNewOfferAfterRevocationCanRestoreHistoryWithoutEnablingBriefs() throws {
        func status(_ state: String) throws -> DailyAccessStatus {
            let json = #"{"status":"\#(state)","scope":{"groups":["sleep"],"days":1,"briefs":true,"hide_scores":false}}"#
            return try WireJSON.decode(DailyAccessStatus.self, from: Data(json.utf8))
        }
        XCTAssertEqual(try status("active").dayLimit, 1)
        let revoked = try status("revoked")
        XCTAssertEqual(revoked.dayLimit, 60)
        XCTAssertEqual(revoked.editableScope.days, 60)
        XCTAssertFalse(revoked.editableScope.briefs)
    }

    func testStatusDecodesForcedHidingAndPendingStates() throws {
        let json = #"{"status":"pending","grant_id":"grant","policy_version":2,"scope":{"groups":["sleep"],"days":1,"briefs":false,"hide_scores":true},"offer":null}"#
        let status = try WireJSON.decode(DailyAccessStatus.self, from: Data(json.utf8))
        XCTAssertEqual(status.scope?.hideScores, true)
        XCTAssertEqual(status.scope?.days, 1)
        XCTAssertEqual(status.grantId, "grant")
        XCTAssertEqual(status.label, "远端开通或调整待确认")
    }
}
