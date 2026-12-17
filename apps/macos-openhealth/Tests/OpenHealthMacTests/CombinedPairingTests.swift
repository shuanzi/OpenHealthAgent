import CryptoKit
import Foundation
import XCTest
import Vision
@testable import OpenHealthMacCore

final class CombinedPairingTests: XCTestCase {
    func testDefaultScopeBriefsAndSummary() {
        let scope = DailyAccessScope()
        XCTAssertEqual(scope.groups, ["activity", "body", "heart", "sleep"])
        XCTAssertEqual(scope.days, 60)
        XCTAssertFalse(scope.briefs)
        XCTAssertFalse(scope.permitsBriefs)
        XCTAssertTrue(DailyAccessScope(groups: DailyAccessScope.allGroups).permitsBriefs)
        XCTAssertFalse(DailyAccessScope(groups: DailyAccessScope.allGroups, hideScores: true).permitsBriefs)
        XCTAssertTrue(scope.summary.contains("60 天"))
        XCTAssertTrue(scope.summary.contains("简报关闭"))
    }

    func testInvitationRequestPreservesExplicitSyncOnlyAndSameDevice() throws {
        let client = try client()
        let combined = try client.request(for: .invite(memberId: CombinedPairingFixtures.owner, deviceDisplayName: "iPhone",
            deviceId: CombinedPairingFixtures.device, dailyScope: DailyAccessScope()))
        let fields = try JSONDecoder().decode([String: JSONValue].self, from: XCTUnwrap(combined.httpBody))
        XCTAssertEqual(combined.url?.path, "/local/v2/pairings/invitations")
        XCTAssertEqual(fields["daily_scope"], DailyAccessScope().value)
        XCTAssertEqual(fields["device_id"], .string(CombinedPairingFixtures.device))
        let sync = try client.request(for: .invite(memberId: CombinedPairingFixtures.owner, deviceDisplayName: "iPhone"))
        XCTAssertNil(try JSONDecoder().decode([String: JSONValue].self, from: XCTUnwrap(sync.httpBody))["daily_scope"])
        XCTAssertThrowsError(try client.request(for: .invite(memberId: CombinedPairingFixtures.owner, deviceDisplayName: "iPhone",
            dailyScope: DailyAccessScope(briefs: true))))
    }

    func testCombinedInviteNeverFallsBackOrAcceptsOldServiceResponse() async throws {
        let path = "/local/v2/pairings/invitations", old = "/local/v2/pairings/enroll"
        for status in [201, 400, 404, 405] {
            let transport = FixtureTransport(responses: [path: "{\"invite\":\(CombinedPairingFixtures.invite)}",
                old: "{\"invite\":\(CombinedPairingFixtures.invite)}"], statusCodesByPath: [path: status])
            do {
                _ = try await client(transport: transport).createPairingInvitation(memberId: CombinedPairingFixtures.owner,
                    deviceDisplayName: "iPhone", dailyScope: DailyAccessScope())
                XCTFail("A combined invitation must not silently become sync only")
            } catch let error as DesktopAdminError {
                XCTAssertEqual(error, .combinedPairingUnavailable)
            }
            let requests = await transport.requests
            XCTAssertEqual(requests.count, 1)
        }
    }

    func testUnavailableMailboxRetainsV2ScopeForExplicitOfflineImport() async throws {
        let vector = try CombinedPairingVector()
        let body = String(decoding: try CombinedPairingVector.canonical(["invite": .object(vector.inviteFields)]), as: UTF8.self)
        let path = "/local/v2/pairings/invitations"
        let transport = FixtureTransport(responses: [path: body], statusCode: 201)
        let invitation = try await client(transport: transport).createPairingInvitation(memberId: CombinedPairingFixtures.owner,
            deviceDisplayName: "iPhone", deviceId: CombinedPairingFixtures.device, dailyScope: DailyAccessScope())
        XCTAssertNil(invitation.mailboxId)
        XCTAssertEqual(invitation.invite.dailyOffer?.scope, DailyAccessScope())
        XCTAssertEqual(Data(invitation.qrPayload.utf8), try vector.invite.qrData())
        XCTAssertEqual(try invitation.invite.deviceResponse(from: vector.responseJSON).dailyScope, DailyAccessScope())
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
    }

    func testSignedCombinedResponseShowsActualNarrowedConsentAndOneShortCode() throws {
        let vector = try CombinedPairingVector(scope: DailyAccessScope(groups: ["sleep"], days: 7, hideScores: true))
        let response = try vector.invite.deviceResponse(from: vector.responseJSON)
        XCTAssertEqual(response.dailyScope, DailyAccessScope(groups: ["sleep"], days: 7, hideScores: true))
        XCTAssertEqual(response.confirmationCode, try vector.code)
        XCTAssertEqual(try vector.invite.qrData(), try CombinedPairingVector.canonical(vector.inviteFields))
        XCTAssertFalse(String(reflecting: vector.invite).contains("upload_secret"))
        XCTAssertFalse(String(reflecting: response).contains("daily_response"))
        let action = try client().request(for: .enroll(memberId: CombinedPairingFixtures.owner, deviceResponse: response,
            confirmationCode: vector.code))
        let body = try JSONDecoder().decode([String: JSONValue].self, from: XCTUnwrap(action.httpBody))
        XCTAssertEqual(body["device_response"], .object(vector.responseFields.mapValues(JSONValue.string)))
    }

    func testV2ExplicitSyncOnlyStillRequiresCompleteSignedResponse() throws {
        let vector = try CombinedPairingVector(scope: nil)
        let response = try vector.invite.deviceResponse(from: vector.responseJSON)
        XCTAssertNil(response.dailyScope)
        XCTAssertTrue(response.consentSummary.contains("仅同步"))
        var tampered = vector.responseFields
        tampered["daily_response"] = "not-base64"
        XCTAssertThrowsError(try vector.invite.deviceResponse(from: CombinedPairingVector.json(tampered)))
        tampered.removeValue(forKey: "daily_response")
        XCTAssertThrowsError(try vector.invite.deviceResponse(from: CombinedPairingVector.json(tampered)))
    }

    func testV2RejectsForgedOuterProofNestedProofEscalationAndBinding() throws {
        let vector = try CombinedPairingVector()
        var outer = vector.responseFields
        outer["proof"] = CombinedPairingVector.base64(Data(repeating: 0, count: 64))
        XCTAssertThrowsError(try vector.invite.deviceResponse(from: CombinedPairingVector.json(outer)))
        for field in ["device_id", "pairing_epoch", "grant_id", "offer_sha256", "device_signing_key_id", "proof"] {
            var daily = try XCTUnwrap(vector.dailyFields)
            daily[field] = .string(field == "proof" ? CombinedPairingVector.base64(Data(repeating: 0, count: 64)) : CombinedPairingFixtures.other)
            outer = vector.responseFields
            outer["daily_response"] = CombinedPairingVector.base64(try CombinedPairingVector.canonical(daily))
            outer = try vector.signOuter(outer)
            XCTAssertThrowsError(try vector.invite.deviceResponse(from: CombinedPairingVector.json(outer)), field)
        }
        let elevated = try CombinedPairingVector(scope: DailyAccessScope(groups: DailyAccessScope.allGroups, briefs: true))
        XCTAssertThrowsError(try elevated.invite.deviceResponse(from: elevated.responseJSON))
        var noncanonical = vector.responseFields
        let daily = try XCTUnwrap(vector.dailyFields)
        noncanonical["daily_response"] = CombinedPairingVector.base64(Data((" " + String(decoding: try CombinedPairingVector.canonical(daily), as: UTF8.self)).utf8))
        XCTAssertThrowsError(try vector.invite.deviceResponse(from: CombinedPairingVector.json(vector.signOuter(noncanonical))))
    }

    func testBriefsRequireBothScopesToPermitAllVisibleGroups() throws {
        let all = DailyAccessScope(groups: DailyAccessScope.allGroups, briefs: true)
        let accepted = try CombinedPairingVector(scope: all, offeredScope: all)
        XCTAssertEqual(try accepted.invite.deviceResponse(from: accepted.responseJSON).dailyScope, all)
        let phoneDeclines = try CombinedPairingVector(scope: DailyAccessScope(), offeredScope: all)
        XCTAssertFalse(try XCTUnwrap(phoneDeclines.invite.deviceResponse(from: phoneDeclines.responseJSON).dailyScope).briefs)
        let hidden = try CombinedPairingVector(scope: DailyAccessScope(groups: DailyAccessScope.allGroups, briefs: true, hideScores: true), offeredScope: all)
        XCTAssertThrowsError(try hidden.invite.deviceResponse(from: hidden.responseJSON))
    }

    func testCombinedMailboxUsesFullResponseCodeAndSingleEnrollment() throws {
        let vector = try CombinedPairingVector()
        let mailbox = "00000000-0000-0000-0000-000000000043"
        let payload = "{\"protocol\":\"oha-family-pair-mailbox-v1\",\"invite\":\(String(decoding: try vector.invite.qrData(), as: UTF8.self))}"
        let invitationJSON: [String: JSONValue] = ["invite": .object(vector.inviteFields), "mailbox_id": .string(mailbox), "qr_payload": .string(payload)]
        let invitation = try WireJSON.decode(FamilyPairingInvitationResponse.self, from: CombinedPairingVector.canonical(invitationJSON))
        var session = FamilyPairingSession(invitation: invitation)
        let now = Date(timeIntervalSince1970: 1_799_999_000)
        let mailboxJSON: [String: JSONValue] = ["status": .string("responded"), "mailbox_id": .string(mailbox),
            "expires_at": .integer(1_800_000_000), "device_response": .object(vector.responseFields.mapValues(JSONValue.string)),
            "confirmation_code": .string(try vector.code)]
        try session.receive(WireJSON.decode(FamilyPairingMailboxResponse.self, from: CombinedPairingVector.canonical(mailboxJSON)), now: now)
        XCTAssertEqual(session.onlineResponse?.dailyScope, DailyAccessScope())
        _ = try session.enrollmentAction(now: now)
        let result = try WireJSON.decode(FamilyPairingResult.self, from: Data("{\"device_id\":\"\(CombinedPairingFixtures.device)\",\"pairing_epoch\":\"\(CombinedPairingFixtures.epoch)\",\"status\":\"active\"}".utf8))
        try session.recordEnrollment(result)
        XCTAssertEqual(session.consentSummary, "同步并查看本人分析：\(DailyAccessScope().summary)")
        XCTAssertThrowsError(try session.enrollmentAction(now: now))
    }

    func testPythonCombinedVectorsAndOnlineQRCode() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "combined-pair-v2", withExtension: "json"))
        let vectors = try JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: url))
        guard case .object(let online)? = vectors["online"] else { return XCTFail("Missing online vector") }
        let invitation = try WireJSON.decode(FamilyPairingInvitationResponse.self, from: CombinedPairingVector.canonical(online))
        let detection = VNDetectBarcodesRequest()
        detection.symbologies = [.qr]
        try VNImageRequestHandler(cgImage: invitation.qrImage(), options: [:]).perform([detection])
        XCTAssertEqual(detection.results?.first?.payloadStringValue, invitation.qrPayload)
        for name in ["accept", "limited", "decline"] {
            guard case .object(let request)? = vectors[name], case .object(let fields)? = request["device_response"],
                  case .string(let code)? = request["confirmation_code"] else { return XCTFail("Missing \(name) vector") }
            let response = try invitation.invite.deviceResponse(from: String(decoding: CombinedPairingVector.canonical(fields), as: UTF8.self))
            XCTAssertEqual(response.confirmationCode, code, name)
            if name == "decline" { XCTAssertNil(response.dailyScope) }
            else { XCTAssertNotNil(response.dailyScope) }
            var session = FamilyPairingSession(invitation: invitation)
            let mailbox: [String: JSONValue] = ["status": .string("responded"), "mailbox_id": online["mailbox_id"]!,
                "expires_at": .integer(Int64(invitation.invite.expiresAt.timeIntervalSince1970)),
                "device_response": .object(fields), "confirmation_code": .string(code)]
            try session.receive(WireJSON.decode(FamilyPairingMailboxResponse.self, from: CombinedPairingVector.canonical(mailbox)),
                now: invitation.invite.expiresAt.addingTimeInterval(-300))
            XCTAssertEqual(session.onlineResponse?.dailyScope, response.dailyScope)
        }
    }

    private func client(transport: any DesktopTransport = URLSessionDesktopTransport()) throws -> DesktopAdminClient {
        DesktopAdminClient(config: try DesktopAdminConfig(protocolName: "oha-desktop-admin-v1", origin: "http://127.0.0.1:18787",
            token: String(repeating: "A", count: 43)), transport: transport)
    }
}

private struct CombinedPairingVector {
    let key: Curve25519.Signing.PrivateKey
    let inviteFields: [String: JSONValue]
    let invite: FamilyPairingInvitation
    let responseFields: [String: String]
    let dailyFields: [String: JSONValue]?
    var responseJSON: String { get throws { try Self.json(responseFields) } }
    var code: String {
        get throws {
            let hash = SHA256.hash(data: try Self.canonical(responseFields.mapValues(JSONValue.string)))
            return String(format: "%06llu", hash.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } % 1_000_000)
        }
    }

    init(scope: DailyAccessScope? = DailyAccessScope(), offeredScope: DailyAccessScope = DailyAccessScope()) throws {
        key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 7, count: 32))
        var fields = try JSONDecoder().decode([String: JSONValue].self, from: Data(CombinedPairingFixtures.invite.utf8))
        let grant = "00000000-0000-0000-0000-000000000021", signing = "00000000-0000-0000-0000-000000000022"
        fields["protocol"] = .string("oha-family-pair-v2")
        fields["daily_offer"] = .object(["grant_id": .string(grant), "daily_signing_key_id": .string(signing),
            "daily_signing_public": .string(Self.base64(Data(repeating: 8, count: 32))), "scope": offeredScope.value])
        inviteFields = fields
        invite = try WireJSON.decode(FamilyPairingInvitation.self, from: Self.canonical(fields))
        var offer = fields.filter { ["expires_at", "relay_origin", "warehouse_id", "member_id", "device_id", "pairing_epoch"].contains($0.key) }
        offer.merge(["protocol": .string("oha-daily-offer-v1"), "grant_id": .string(grant), "daily_signing_key_id": .string(signing),
                     "daily_signing_public": .string(Self.base64(Data(repeating: 8, count: 32))), "scope": offeredScope.value]) { _, new in new }
        var daily: [String: JSONValue]?
        if let scope {
            var body: [String: JSONValue] = ["protocol": .string("oha-daily-response-v1"), "grant_id": .string(grant),
                "device_id": .string(CombinedPairingFixtures.device), "pairing_epoch": .string(CombinedPairingFixtures.epoch),
                "device_signing_key_id": .string("00000000-0000-0000-0000-00000000000b"),
                "daily_recipient_key_id": .string("00000000-0000-0000-0000-000000000023"),
                "daily_recipient_public": .string(Self.base64(Data(repeating: 9, count: 32))),
                "offer_sha256": .string(Self.digest(try Self.canonical(offer))), "scope": scope.value]
            body["proof"] = .string(Self.base64(try key.signature(for: Data("OHA-DAILY-DEVICE-v1\n".utf8) + Self.canonical(body))))
            daily = body
        }
        dailyFields = daily
        var response: [String: String] = ["protocol": "oha-family-pair-v2", "kind": "device_response",
            "device_id": CombinedPairingFixtures.device, "pairing_epoch": CombinedPairingFixtures.epoch,
            "invite_id": "00000000-0000-0000-0000-000000000003", "invite_sha256": Self.digest(try Self.canonical(fields)),
            "device_signing_key_id": "00000000-0000-0000-0000-00000000000b", "device_signing_public": Self.base64(key.publicKey.rawRepresentation),
            "daily_response": try daily.map { Self.base64(try Self.canonical($0)) } ?? ""]
        response["proof"] = Self.base64(try key.signature(for: Data("OHA-FAMILY-DEVICE-v2\n".utf8) + Self.canonical(response.mapValues(JSONValue.string))))
        responseFields = response
    }

    func signOuter(_ fields: [String: String]) throws -> [String: String] {
        var result = fields
        result.removeValue(forKey: "proof")
        result["proof"] = Self.base64(try key.signature(for: Data("OHA-FAMILY-DEVICE-v2\n".utf8) + Self.canonical(result.mapValues(JSONValue.string))))
        return result
    }
    static func base64(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func canonical(_ value: [String: JSONValue]) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
    static func json(_ value: [String: String]) throws -> String { String(decoding: try canonical(value.mapValues(JSONValue.string)), as: UTF8.self) }
}

private enum CombinedPairingFixtures {
    static let owner = "00000000-0000-0000-0000-000000000001"
    static let other = "00000000-0000-0000-0000-000000000002"
    static let epoch = "00000000-0000-0000-0000-000000000005"
    static let device = "00000000-0000-0000-0000-000000000006"
    static let invite = #"{"device_id":"00000000-0000-0000-0000-000000000006","expires_at":1800000000,"invite_id":"00000000-0000-0000-0000-000000000003","kind":"invite","member_id":"00000000-0000-0000-0000-000000000001","pairing_epoch":"00000000-0000-0000-0000-000000000005","protocol":"oha-family-pair-v1","receipt_key_id":"00000000-0000-0000-0000-00000000000a","receipt_public":"AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI","recipient_key_id":"00000000-0000-0000-0000-000000000009","recipient_public":"AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE","relay_origin":"https://relay.example:9443","upload_key_id":"00000000-0000-0000-0000-000000000008","upload_principal_id":"00000000-0000-0000-0000-000000000007","upload_secret":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","warehouse_id":"00000000-0000-0000-0000-000000000004"}"#
}
