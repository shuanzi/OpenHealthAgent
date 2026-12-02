import CryptoKit
import XCTest
import Vision
@testable import OpenHealthMacCore

private enum FamilyFixtures {
    static let origin = "http://127.0.0.1:18789"
    static let owner = "00000000-0000-0000-0000-000000000001"
    static let other = "00000000-0000-0000-0000-000000000002"
    static let epoch = "00000000-0000-0000-0000-000000000005"
    static let device = "00000000-0000-0000-0000-000000000006"
    static let token = Data(repeating: 7, count: 32).base64EncodedString().replacingOccurrences(of: "=", with: "")
    static let invite = #"{"device_id":"00000000-0000-0000-0000-000000000006","expires_at":1800000000,"invite_id":"00000000-0000-0000-0000-000000000003","kind":"invite","member_id":"00000000-0000-0000-0000-000000000001","pairing_epoch":"00000000-0000-0000-0000-000000000005","protocol":"oha-family-pair-v1","receipt_key_id":"00000000-0000-0000-0000-00000000000a","receipt_public":"AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI","recipient_key_id":"00000000-0000-0000-0000-000000000009","recipient_public":"AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE","relay_origin":"https://relay.example:9443","upload_key_id":"00000000-0000-0000-0000-000000000008","upload_principal_id":"00000000-0000-0000-0000-000000000007","upload_secret":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","warehouse_id":"00000000-0000-0000-0000-000000000004"}"#
    static let deviceResponse = #"{"device_id":"00000000-0000-0000-0000-000000000006","device_signing_key_id":"00000000-0000-0000-0000-00000000000b","device_signing_public":"AwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwM","invite_id":"00000000-0000-0000-0000-000000000003","invite_sha256":"dd2cc712b9b63cf519dd868d6bcb63d905f03fa239843b417088aa77a1398726","kind":"device_response","pairing_epoch":"00000000-0000-0000-0000-000000000005","proof":"BAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBA","protocol":"oha-family-pair-v1"}"#
    static let shortCode = "008593"
    static let ingestTime = "2026-12-01T01:02:03Z"

    static func members(otherHasData: Bool = true, otherDeleting: Bool? = nil) -> String {
        let stamp = otherHasData ? "\"\(ingestTime)\"" : "null"
        let deletion = otherDeleting.map { ", \"deleting\":\($0)" } ?? ""
        return """
        {"items":[
          {"member_id":"\(owner)","slug":"owner","display_name":"机主","role":"owner","is_primary":true,
           "device_count":1,"last_ingested_at":"\(ingestTime)","agent_token_count":0,"webhook_status":"disabled"},
          {"member_id":"\(other)","slug":"family","display_name":"家人","role":"member","is_primary":false,
           "device_count":0,"last_ingested_at":\(stamp),"agent_token_count":1,"webhook_status":"delivery_failed"\(deletion)}
        ]}
        """
    }

    static let details = """
    {"member_id":"\(owner)",
     "devices":[{"device_id":"\(device)","display_name":"iPhone","pairing_epoch":"\(epoch)","status":"active",
                 "created_at":"\(ingestTime)","revoked_at":null}],
     "agent_tokens":[{"token_id":"\(device)","label":"测试凭证","scopes":["read:l3"],"allow_l3_samples":true,
                      "allowed_metrics":["steps"],"can_write_records":false,"created_at":"\(ingestTime)","last_used_at":null}],
     "webhooks":[{"webhook_id":"\(device)","label":"测试","target_url":"https://hooks.example/h",
                  "event_types":["sleep_ingested"],"debounce_sec":60,"enabled":true,"signed":true,
                  "last_triggered_at":"\(ingestTime)","last_status_code":204,"created_at":"\(ingestTime)"}]}
    """

    static func records(type: String, next: String?) -> String {
        let cursor = next.map { "\"\($0)\"" } ?? "null"
        return """
        {"items":[{"record_id":"\(device)","record_type":"\(type)","local_date":"2026-12-01",
          "record_key":"morning","title":"测试归档","summary_markdown":"![远程图片](https://example.test/image)",
          "payload_json":{"snake_key":{"arr":[null,0,true,"https://example.test"]}},
          "model_label":"外部声明","created_at":"\(ingestTime)","updated_at":"\(ingestTime)"}],
          "next_cursor":\(cursor),"prev_cursor":null,"limit":30,"has_more":\(next != nil)}
        """
    }

    static func query(_ request: URLRequest, _ name: String) -> String? {
        let items = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems }
        return items?.first { $0.name == name }?.value
    }

    static func readConfig() throws -> DesktopConfig {
        try DesktopConfig(protocolName: "oha-desktop-read-v2", origin: origin, token: Fixtures.token)
    }

    static func adminConfig() throws -> DesktopAdminConfig {
        try DesktopAdminConfig(protocolName: "oha-desktop-admin-v1", origin: origin, token: token)
    }
}

private actor DelayedFamilyTransport: DesktopTransport {
    private(set) var requests: [URLRequest] = []
    private var delayOwnerOverview = false
    private var pendingOverview: CheckedContinuation<Void, Never>?
    private var overviewStarted: CheckedContinuation<Void, Never>?
    private let scopedStatusCode: Int
    private var otherDeleting = false

    init(scopedStatusCode: Int = 200) { self.scopedStatusCode = scopedStatusCode }

    func delayOwner() { delayOwnerOverview = true }
    func markOtherDeleting() { otherDeleting = true }
    func waitForOwnerOverview() async {
        if pendingOverview == nil { await withCheckedContinuation { overviewStarted = $0 } }
    }
    func releaseOwnerOverview() {
        pendingOverview?.resume()
        pendingOverview = nil
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let url = request.url!
        let member = FamilyFixtures.query(request, "member_id")
        let body: String
        let status: Int
        switch url.path {
        case "/local/v2/status":
            status = member == FamilyFixtures.other ? (otherDeleting ? 404 : scopedStatusCode) : 200
            body = member == FamilyFixtures.other && status == 200
                ? Fixtures.status.replacingOccurrences(of: #""has_ingested_data":true"#, with: #""has_ingested_data":false"#)
                : Fixtures.status
        case "/local/v2/members": body = FamilyFixtures.members(otherDeleting: otherDeleting); status = 200
        case "/local/v2/overview":
            if member == FamilyFixtures.owner, delayOwnerOverview {
                await withCheckedContinuation {
                    pendingOverview = $0
                    overviewStarted?.resume()
                    overviewStarted = nil
                }
            }
            body = Fixtures.overview.replacingOccurrences(of: "2026-11-29", with: member == FamilyFixtures.other ? "2026-11-28" : "2026-11-29")
            status = 200
        case "/local/v2/days": body = Fixtures.days; status = 200
        case "/local/v2/records":
            let type = FamilyFixtures.query(request, "record_type") ?? "daily_brief"
            let next = FamilyFixtures.query(request, "cursor") == nil ? "opaque+next" : nil
            body = FamilyFixtures.records(type: type, next: next); status = 200
        default: body = "{}"; status = 404
        }
        return (Fixtures.data(body), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

@MainActor final class FamilyAndAgentTests: XCTestCase {
    private func model(_ transport: any DesktopTransport) throws -> WorkspaceModel {
        let config = try FamilyFixtures.readConfig()
        return WorkspaceModel(clientProvider: { DesktopClient(config: config, transport: transport) },
                              adminClientProvider: { throw DesktopAdminError.configurationMissing })
    }

    func testMemberAndResourceWireDecoding() throws {
        let directory = try WireJSON.decode(FamilyMembersResponse.self, from: Fixtures.data(FamilyFixtures.members()))
        XCTAssertEqual(directory.items.map(\.id), [FamilyFixtures.owner, FamilyFixtures.other])
        XCTAssertTrue(directory.items[0].isPrimary)
        XCTAssertFalse(directory.items[0].deleting)
        XCTAssertEqual(directory.items[1].webhookStatus, "delivery_failed")
        let details = try WireJSON.decode(FamilyMemberDetails.self, from: Fixtures.data(FamilyFixtures.details))
        XCTAssertEqual(details.devices[0].pairingEpoch, FamilyFixtures.epoch)
        XCTAssertNil(details.devices[0].revokedAt)
        XCTAssertTrue(details.agentTokens[0].allowL3Samples)
        XCTAssertEqual(details.agentTokens[0].allowedMetrics, ["steps"])
        XCTAssertFalse(details.agentTokens[0].canWriteRecords)
        XCTAssertEqual(details.webhooks[0].lastStatusCode, 204)
        XCTAssertTrue(details.webhooks[0].signed)
        for slug in ["a", "a-1", String(repeating: "a", count: 32)] { XCTAssertTrue(FamilyMember.isValidSlug(slug)) }
        for slug in ["", "A", "-a", "a-", "a_a", "a\n", String(repeating: "a", count: 33)] {
            XCTAssertFalse(FamilyMember.isValidSlug(slug))
        }
    }

    func testSwitchClearsSnapshotsAndCursorsBeforeLateResultFinishes() async throws {
        let transport = DelayedFamilyTransport()
        let model = try model(transport)
        await model.refresh()
        XCTAssertEqual(model.selectedMemberId, FamilyFixtures.owner)
        XCTAssertEqual(model.overview?.localDate, "2026-11-29")
        model.section = .daily
        await model.refresh()
        XCTAssertTrue(model.page(.days).canGoNext)
        model.movePage(.days, forward: true)
        XCTAssertNotNil(model.page(.days).cursor)

        model.section = .overview
        await transport.delayOwner()
        let late = Task { await model.refresh() }
        await transport.waitForOwnerOverview()
        model.selectMember(FamilyFixtures.other)
        XCTAssertEqual(model.phase, .connecting)
        XCTAssertEqual(model.selectedMemberId, FamilyFixtures.other)
        XCTAssertNil(model.overview)
        XCTAssertTrue(model.days.isEmpty)
        XCTAssertNil(model.selectedDay)
        XCTAssertNil(model.page(.days).cursor)
        XCTAssertFalse(model.page(.days).canGoBack)
        await model.refresh()
        await transport.releaseOwnerOverview()
        await late.value

        XCTAssertEqual(model.overview?.localDate, "2026-11-28")
        XCTAssertEqual(model.selectedMemberId, FamilyFixtures.other)
        let requests = await transport.requests.filter { $0.url?.path == "/local/v2/overview" }
        XCTAssertEqual(requests.map { FamilyFixtures.query($0, "member_id") },
                       [FamilyFixtures.owner, FamilyFixtures.owner, FamilyFixtures.other])
    }

    func testNoIngestForSelectedMemberDoesNotUseOwnerSnapshots() async throws {
        let transport = FixtureTransport(responses: [
            "/local/v2/status": Fixtures.status, "/local/v2/members": FamilyFixtures.members(otherHasData: false),
            "/local/v2/overview": Fixtures.overview
        ])
        let model = try model(transport)
        await model.refresh()
        XCTAssertNotNil(model.overview)
        model.selectMember(FamilyFixtures.other)
        await model.refresh()
        XCTAssertTrue(model.isEmptyWarehouse)
        XCTAssertNil(model.lastIngestedAt)
        XCTAssertNil(model.overview)
        let dataRequests = await transport.requests.filter { $0.url?.path == "/local/v2/overview" }
        XCTAssertEqual(dataRequests.count, 1)
    }

    func testPendingDeletionStaysInManagementDirectoryAcrossWorkspaceRestart() async throws {
        let transport = DelayedFamilyTransport()
        let first = try model(transport)
        await first.refresh()
        first.selectMember(FamilyFixtures.other)
        await first.refresh()
        XCTAssertEqual(first.selectedMemberId, FamilyFixtures.other)

        await transport.markOtherDeleting()
        await first.refresh()
        XCTAssertEqual(first.selectedMemberId, FamilyFixtures.owner)
        XCTAssertEqual(first.members.map(\.id), [FamilyFixtures.owner])

        let reopened = try model(transport)
        await reopened.refresh()
        XCTAssertEqual(reopened.familyDirectory.filter(\.deleting).map(\.id), [FamilyFixtures.other])
        XCTAssertEqual(reopened.members.map(\.id), [FamilyFixtures.owner])
        reopened.selectMember(FamilyFixtures.other)
        XCTAssertEqual(reopened.selectedMemberId, FamilyFixtures.owner)
    }

    func testLegacy404KeepsReadsAndNewPagesUsable() async throws {
        let transport = FixtureTransport(responses: [
            "/local/v2/status": Fixtures.status, "/local/v2/overview": Fixtures.overview
        ])
        let model = try model(transport)
        await model.refresh()
        XCTAssertEqual(model.phase, .ready(hasIngestedData: true))
        XCTAssertNotNil(model.overview)
        XCTAssertFalse(model.supportsFamily)
        XCTAssertNil(model.selectedMemberId)
        XCTAssertFalse(model.canManageFamily)

        for section in [DesktopSection.agentRecords, .familyControl] {
            model.section = section
            await model.refresh()
            XCTAssertEqual(model.phase, .ready(hasIngestedData: true))
            XCTAssertNil(model.error)
        }
        let requests = await transport.requests
        XCTAssertTrue(requests.allSatisfy { FamilyFixtures.query($0, "member_id") == nil })
        XCTAssertTrue(requests.contains { $0.url?.path == "/local/v2/members" })
        XCTAssertFalse(requests.contains { $0.url?.path == "/local/v2/records" })
    }

    func testMissingMemberDetailDoesNotBlockFamilyDirectory() async throws {
        let detailPath = "/local/v2/members/\(FamilyFixtures.owner)"
        let transport = FixtureTransport(responses: [
            "/local/v2/status": Fixtures.status, "/local/v2/members": FamilyFixtures.members()
        ], statusCodesByPath: [detailPath: 404])
        let model = try model(transport)
        model.section = .familyControl
        await model.refresh()
        XCTAssertEqual(model.phase, .ready(hasIngestedData: true))
        XCTAssertEqual(model.memberDetails, .empty)
        XCTAssertTrue(model.memberDetailsUnavailable)
        XCTAssertEqual(model.adminConfigurationError, .configurationMissing)
    }

    func testOnlyMemberDataEndpointsCarryMemberQuery() throws {
        let client = DesktopClient(config: try FamilyFixtures.readConfig(), transport: FixtureTransport())
        let query = DesktopQuery(memberId: FamilyFixtures.other)
        let data: [DesktopEndpoint] = [.status, .overview, .days, .catalog, .trend(.steps), .samples(.steps),
                                      .sleep, .workouts, .pipeline, .audit, .records]
        for endpoint in data {
            XCTAssertEqual(FamilyFixtures.query(try client.request(for: endpoint, query: query), "member_id"), FamilyFixtures.other)
        }
        for endpoint in [DesktopEndpoint.members, .member(FamilyFixtures.other)] {
            XCTAssertNil(FamilyFixtures.query(try client.request(for: endpoint, query: query), "member_id"))
        }
        XCTAssertNil(try client.request(for: .status, query: DesktopQuery(memberId: "")).url?.query)
        XCTAssertThrowsError(try client.request(for: .member("../audit/events")))
    }

    func testWorkspaceUsesSelectedMemberStatusAndRetriesOnlyLegacy400() async throws {
        for code in [200, 400, 503] {
            let transport = DelayedFamilyTransport(scopedStatusCode: code)
            let model = try model(transport)
            await model.refresh()
            model.selectMember(FamilyFixtures.other)
            await model.refresh()
            let requests = await transport.requests.filter { $0.url?.path == "/local/v2/status" }
            let members = requests.map { FamilyFixtures.query($0, "member_id") }
            XCTAssertEqual(members, code == 400 ? [nil, FamilyFixtures.other, nil] : [nil, FamilyFixtures.other])
            if code == 503 {
                XCTAssertEqual(model.error, .serviceUnavailable)
            } else {
                XCTAssertEqual(model.status?.hasIngestedData, code == 400)
                XCTAssertEqual(model.selectedMemberId, FamilyFixtures.other)
            }
        }
    }

    func testRecordDecodingFilteringPagingAndSelectionReset() async throws {
        let transport = DelayedFamilyTransport()
        let model = try model(transport)
        model.section = .agentRecords
        await model.refresh()
        let initial = try XCTUnwrap(model.selectedRecord)
        XCTAssertEqual(initial.recordType, .dailyBrief)
        XCTAssertEqual(initial.recordKey, "morning")
        XCTAssertEqual(initial.modelLabel, "外部声明")
        XCTAssertEqual(initial.summaryMarkdown, "![远程图片](https://example.test/image)")
        XCTAssertEqual(initial.payloadJson, ["snake_key": .object(["arr": .array([.null, .integer(0), .bool(true), .string("https://example.test")])])])

        model.movePage(.records, forward: true)
        XCTAssertNil(model.selectedRecord)
        await model.refresh()
        XCTAssertEqual(model.page(.records).pageNumber, 2)
        XCTAssertFalse(model.page(.records).canGoNext)
        model.movePage(.records, forward: false)
        await model.refresh()
        XCTAssertEqual(model.page(.records).pageNumber, 1)

        model.setRecordType(.monitoringRecord)
        XCTAssertNil(model.records)
        await model.refresh()
        XCTAssertEqual(model.selectedRecord?.recordType, .monitoringRecord)
        model.movePage(.records, forward: true)
        model.selectMember(FamilyFixtures.other)
        XCTAssertNil(model.records)
        XCTAssertNil(model.page(.records).cursor)
        await model.refresh()
        let requests = await transport.requests.filter { $0.url?.path == "/local/v2/records" }
        XCTAssertEqual(requests.map { FamilyFixtures.query($0, "cursor") }, [nil, "opaque+next", nil, nil, nil])
        XCTAssertEqual(requests.map { FamilyFixtures.query($0, "record_type") },
                       [nil, nil, nil, "monitoring_record", "monitoring_record"])
        XCTAssertEqual(requests.map { FamilyFixtures.query($0, "member_id") },
                       [FamilyFixtures.owner, FamilyFixtures.owner, FamilyFixtures.owner, FamilyFixtures.owner, FamilyFixtures.other])
        let filtered = try DesktopClient(config: FamilyFixtures.readConfig()).request(
            for: .records, query: DesktopQuery(from: "2026-11-30", to: "2026-12-01", limit: 200))
        XCTAssertEqual(FamilyFixtures.query(filtered, "from"), "2026-11-30")
        XCTAssertEqual(FamilyFixtures.query(filtered, "to"), "2026-12-01")
        XCTAssertEqual(FamilyFixtures.query(filtered, "limit"), "100")
    }

    func testAdminConfigurationIsOptInLoopbackAndSeparateFromRead() async throws {
        let json = #"{"protocol":"oha-desktop-admin-v1","origin":"\#(FamilyFixtures.origin)","token":"\#(FamilyFixtures.token)","token_id":"id","issued_at":"time"}"#
        let config = try DesktopAdminConfig.decode(Fixtures.data(json))
        XCTAssertEqual(config.origin.absoluteString, FamilyFixtures.origin)
        XCTAssertFalse(String(reflecting: config).contains(FamilyFixtures.token))
        XCTAssertTrue(Mirror(reflecting: config).children.allSatisfy { String(describing: $0.value) != FamilyFixtures.token })
        XCTAssertThrowsError(try DesktopConfig.decode(Fixtures.data(json)))
        for candidate in [
            json.replacingOccurrences(of: "oha-desktop-admin-v1", with: "oha-desktop-read-v2"),
            json.replacingOccurrences(of: FamilyFixtures.origin, with: "http://192.0.2.1:18789"),
            json.replacingOccurrences(of: FamilyFixtures.origin, with: "http://user@127.0.0.1:18789"),
            json.replacingOccurrences(of: FamilyFixtures.token, with: "invalid")
        ] {
            XCTAssertThrowsError(try DesktopAdminConfig.decode(Fixtures.data(candidate))) {
                XCTAssertEqual($0 as? DesktopAdminError, .configurationInvalid)
            }
        }

        let fakeHome = URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)", isDirectory: true)
        XCTAssertEqual(DesktopAdminConfig.configurationURL(environment: [:], home: fakeHome).path,
                       fakeHome.appendingPathComponent("OpenHealthAgentPersonal/setup/desktop-admin.json").path)
        XCTAssertEqual(DesktopAdminConfig.configurationURL(environment: ["OHA_DESKTOP_ADMIN_CONFIG": "/tmp/fake-admin.json"]).path,
                       "/tmp/fake-admin.json")
        XCTAssertThrowsError(try DesktopAdminConfig.load(environment: [:], home: fakeHome)) {
            XCTAssertEqual($0 as? DesktopAdminError, .configurationMissing)
        }

        let transport = FixtureTransport(responses: ["/local/v2/status": Fixtures.status, "/local/v2/members": FamilyFixtures.members(),
                                                     "/local/v2/overview": Fixtures.overview])
        let read = try FamilyFixtures.readConfig()
        let mismatch = try DesktopAdminConfig(protocolName: "oha-desktop-admin-v1", origin: "http://127.0.0.1:2", token: FamilyFixtures.token)
        let model = WorkspaceModel(clientProvider: { DesktopClient(config: read, transport: transport) },
                                   adminClientProvider: { DesktopAdminClient(config: mismatch, transport: transport) })
        await model.refresh()
        XCTAssertEqual(model.adminConfigurationError, .originMismatch)
        XCTAssertFalse(model.canManageFamily)
        XCTAssertNotNil(model.overview)
    }

    func testAdminRoutesEncodeAllTenOperationsWithoutReadBearerOrQuery() throws {
        let client = DesktopAdminClient(config: try FamilyFixtures.adminConfig())
        let invite = try invitation()
        let deviceResponse = try invite.deviceResponse(from: FamilyFixtures.deviceResponse)
        let owner = FamilyFixtures.owner, device = FamilyFixtures.device, epoch = FamilyFixtures.epoch
        let cases: [(DesktopAdminAction, String, String)] = [
            (.createMember(slug: "new", displayName: "新成员"), "members", #"{"slug":"new","display_name":"新成员"}"#),
            (.renameMember(memberId: owner, displayName: "机主"), "members", #"{"member_id":"\#(owner)","display_name":"机主"}"#),
            (.deleteMember(memberId: owner, confirmSlug: "some"), "members/\(owner)/delete", #"{"confirm_slug":"some"}"#),
            (.invite(memberId: owner, deviceDisplayName: "iPhone"), "pairings/invitations", #"{"member_id":"\#(owner)","device_display_name":"iPhone"}"#),
            (.enroll(memberId: owner, deviceResponse: deviceResponse, confirmationCode: FamilyFixtures.shortCode), "pairings/enroll",
             #"{"member_id":"\#(owner)","device_response":\#(FamilyFixtures.deviceResponse),"confirmation_code":"\#(FamilyFixtures.shortCode)"}"#),
            (.revokeDevice(deviceId: device, pairingEpoch: epoch), "pairings/\(device)/revoke", #"{"pairing_epoch":"\#(epoch)"}"#),
            (.issueAgentToken(memberId: owner, label: "agent", allowL3Samples: true, canWriteRecords: false), "agent-tokens",
             #"{"member_id":"\#(owner)","label":"agent","allow_l3_samples":true,"can_write_records":false}"#),
            (.revokeAgentToken(tokenId: device), "agent-tokens/\(device)/revoke", "{}"),
            (.saveWebhook(memberId: owner, label: "hook", targetURL: "https://hooks.example/h",
                          events: [.dailySyncUpdated, .sleepIngested], debounceSeconds: 120, enabled: false, sign: true), "webhooks",
             #"{"member_id":"\#(owner)","label":"hook","target_url":"https://hooks.example/h","event_types":["daily_sync_updated","sleep_ingested"],"debounce_sec":120,"enabled":false,"sign":true}"#),
            (.deleteWebhook(webhookId: device), "webhooks/\(device)/delete", "{}")
        ]
        XCTAssertEqual(Set(cases.map(\.1)).count, 9)
        for (action, path, expected) in cases {
            let request = try client.request(for: action)
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.absoluteString, FamilyFixtures.origin + "/local/v2/" + path)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(FamilyFixtures.token)")
            XCTAssertNotEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(Fixtures.token)")
            let body = try XCTUnwrap(request.httpBody)
            XCTAssertEqual(try JSONDecoder().decode(JSONValue.self, from: body),
                           try JSONDecoder().decode(JSONValue.self, from: Fixtures.data(expected)))
        }
        XCTAssertThrowsError(try client.request(for: .enroll(memberId: owner, deviceResponse: deviceResponse, confirmationCode: "123456")))
        XCTAssertThrowsError(try client.request(for: .revokeAgentToken(tokenId: "../pairings/enroll")))
        let update = try client.request(for: .saveWebhook(memberId: owner, webhookId: device, label: "hook",
                                                          targetURL: "https://hooks.example/h", events: [.workoutIngested],
                                                          debounceSeconds: 30, enabled: true, sign: false))
        let payload = try JSONDecoder().decode([String: JSONValue].self, from: XCTUnwrap(update.httpBody))
        XCTAssertEqual(payload["webhook_id"], .string(device))
    }

    func testAdminErrorStatusesAndPendingOrNoContentSuccess() async throws {
        let config = try FamilyFixtures.adminConfig()
        let path = "/local/v2/members/\(FamilyFixtures.other)/delete"
        let action = DesktopAdminAction.deleteMember(memberId: FamilyFixtures.other, confirmSlug: "family")
        for (code, expected) in [(401, DesktopAdminError.unauthorized), (403, .forbidden), (409, .conflict)] {
            let transport = FixtureTransport(responses: [path: FamilyFixtures.token], statusCodesByPath: [path: code])
            let client = DesktopAdminClient(config: config, transport: transport)
            do {
                try await client.submit(action)
                XCTFail("HTTP \(code) unexpectedly succeeded")
            } catch {
                XCTAssertEqual(error as? DesktopAdminError, expected)
                XCTAssertFalse(error.localizedDescription.contains(FamilyFixtures.token))
            }
        }
        for code in [202, 204] {
            let client = DesktopAdminClient(config: config, transport: FixtureTransport(statusCodesByPath: [path: code]))
            let status = try await client.submit(action)
            XCTAssertEqual(status, code)
        }
    }

    func testFiveDurableDeviceStatesExposeOnlyApplicableRecoveryActions() async throws {
        let cases: [(String, String?, String, String?, Bool, Int?, String?)] = [
            ("active", nil, "已激活", nil, true, nil, nil),
            ("pending_enroll", "enroll", "待远端确认激活", "重试同步", true, 202, "pending"),
            ("pending_revoke", "revoke", "待远端确认撤销", "重试撤销", false, 200, "revoked"),
            ("sync_failed", "enroll", "远端同步失败", "重试同步", true, 200, "active"),
            ("sync_failed", nil, "远端同步失败", "重试同步", true, 200, "active"),
            ("sync_failed", "revoke", "远端同步失败", "重试撤销", false, 202, "sync_failed"),
            ("revoked", nil, "已撤销", nil, false, nil, nil)
        ]
        let path = "/local/v2/pairings/\(FamilyFixtures.device)/retry"
        let detailPath = "/local/v2/members/\(FamilyFixtures.owner)"
        for (status, pendingAction, label, retryLabel, canRevoke, code, result) in cases {
            let actionJSON = pendingAction.map { "\"\($0)\"" } ?? "null"
            let details = FamilyFixtures.details.replacingOccurrences(of: #""status":"active""#,
                with: #""status":"\#(status)","pending_action":\#(actionJSON)"#)
            let reply = #"{"device_id":"\#(FamilyFixtures.device)","pairing_epoch":"\#(FamilyFixtures.epoch)","status":"\#(result ?? status)"}"#
            let transport = FixtureTransport(responses: [
                "/local/v2/status": Fixtures.status, "/local/v2/members": FamilyFixtures.members(), detailPath: details, path: reply
            ], statusCodesByPath: [path: code ?? 409])
            let model = try model(transport)
            model.section = .familyControl
            await model.refresh()
            let device = try XCTUnwrap(model.memberDetails?.devices.first)
            XCTAssertEqual(device.status, status)
            XCTAssertEqual(device.pendingAction, pendingAction)
            XCTAssertEqual(device.syncStatus?.label, label)
            XCTAssertEqual(device.retryLabel, retryLabel)
            XCTAssertEqual(device.canRevoke, canRevoke)
            XCTAssertEqual(device.canRePair(with: nil), status == "revoked")
            if let result {
                let admin = DesktopAdminClient(config: try FamilyFixtures.adminConfig(), transport: transport)
                let retry = try await admin.retryPairing(deviceId: device.deviceId, pairingEpoch: device.pairingEpoch)
                XCTAssertEqual(retry.status.rawValue, result)
                let requests = await transport.requests
                let request = try XCTUnwrap(requests.last)
                XCTAssertEqual(request.url?.path, path)
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody)),
                               ["pairing_epoch": device.pairingEpoch])
            }
        }
    }

    func testOwnerCanRevokeEnrollmentConflictAndRepairWithSameDevice() async throws {
        let enroll = "/local/v2/pairings/enroll"
        let owner = FamilyFixtures.owner, device = FamilyFixtures.device, epoch = FamilyFixtures.epoch
        let revoke = "/local/v2/pairings/\(device)/revoke"
        let config = try FamilyFixtures.adminConfig()
        let oldInvite = try WireJSON.decode(FamilyPairingInvitation.self, from: Fixtures.data(FamilyFixtures.invite))
        let response = try oldInvite.deviceResponse(from: FamilyFixtures.deviceResponse)
        let conflict = DesktopAdminClient(config: config, transport: FixtureTransport(statusCodesByPath: [enroll: 409]))
        do {
            _ = try await conflict.send(FamilyPairingResult.self,
                                        .enroll(memberId: owner, deviceResponse: response, confirmationCode: response.confirmationCode))
            XCTFail("Expected enrollment conflict")
        } catch DesktopAdminError.conflict {}
        let failedJSON = FamilyFixtures.details.replacingOccurrences(of: #""status":"active""#,
                                                                     with: #""status":"sync_failed","pending_action":"enroll""#)
        let failed = try XCTUnwrap(WireJSON.decode(FamilyMemberDetails.self, from: Fixtures.data(failedJSON)).devices.first)
        XCTAssertTrue(failed.canRevoke)
        XCTAssertEqual(failed.retryLabel, "重试同步")

        let nextEpoch = "00000000-0000-0000-0000-000000000019"
        let nextInviteID = "00000000-0000-0000-0000-000000000013"
        let nextJSON = FamilyFixtures.invite.replacingOccurrences(of: epoch, with: nextEpoch)
            .replacingOccurrences(of: "00000000-0000-0000-0000-000000000003", with: nextInviteID)
        let revokedJSON = #"{"device_id":"\#(device)","pairing_epoch":"\#(epoch)","status":"revoked"}"#
        let invitations = "/local/v2/pairings/invitations"
        let transport = FixtureTransport(responses: [invitations: "{\"invite\":\(nextJSON)}", revoke: revokedJSON],
                                         statusCodesByPath: [invitations: 201, revoke: 200])
        let admin = DesktopAdminClient(config: config, transport: transport)
        let result = try await admin.send(FamilyPairingResult.self, .revokeDevice(deviceId: failed.id, pairingEpoch: failed.pairingEpoch))
        XCTAssertEqual(result.status, .revoked)
        let details = FamilyFixtures.details.replacingOccurrences(of: #""status":"active""#, with: #""status":"revoked""#)
        let revoked = try XCTUnwrap(WireJSON.decode(FamilyMemberDetails.self, from: Fixtures.data(details)).devices.first)
        XCTAssertTrue(revoked.canRePair(with: oldInvite))
        let next = try await admin.createPairingInvitation(memberId: owner, deviceDisplayName: revoked.displayName, deviceId: revoked.id).invite
        XCTAssertEqual(next.pairingEpoch, nextEpoch)
        XCTAssertFalse(revoked.canRePair(with: next))
        let requests = await transport.requests
        XCTAssertEqual(requests.compactMap { $0.url?.path }, [revoke, invitations])
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: XCTUnwrap(requests[0].httpBody)), ["pairing_epoch": epoch])
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: XCTUnwrap(requests[1].httpBody)),
                       ["member_id": owner, "device_id": device, "device_display_name": revoked.displayName])

        var fields = try JSONDecoder().decode([String: String].self, from: Fixtures.data(FamilyFixtures.deviceResponse))
        fields["pairing_epoch"] = nextEpoch
        fields["invite_id"] = nextInviteID
        fields["invite_sha256"] = SHA256.hash(data: try next.qrData()).map { String(format: "%02x", $0) }.joined()
        let newResponse = try next.deviceResponse(from: String(decoding: JSONEncoder().encode(fields), as: UTF8.self))
        let activeJSON = #"{"device_id":"\#(device)","pairing_epoch":"\#(nextEpoch)","status":"active"}"#
        let confirmed = DesktopAdminClient(config: config, transport: FixtureTransport(responses: [enroll: activeJSON]))
        let active = try await confirmed.send(FamilyPairingResult.self,
                                             .enroll(memberId: owner, deviceResponse: newResponse, confirmationCode: newResponse.confirmationCode))
        XCTAssertEqual(active.status, .active)
        XCTAssertEqual(active.pairingEpoch, nextEpoch)
    }

    func testRePairInvitationPreservesDeviceAndDisplayName() async throws {
        let path = "/local/v2/pairings/invitations"
        let transport = FixtureTransport(responses: [path: "{\"invite\":\(FamilyFixtures.invite)}"],
                                         statusCodesByPath: [path: 201])
        let admin = DesktopAdminClient(config: try FamilyFixtures.adminConfig(), transport: transport)
        let deviceId = FamilyFixtures.device
        let name = "原来的 iPhone"
        let invitation = try await admin.createPairingInvitation(memberId: FamilyFixtures.owner, deviceDisplayName: name, deviceId: deviceId)
        XCTAssertEqual(invitation.invite.deviceId, deviceId)
        let requests = await transport.requests
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.url?.path, path)
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody)),
                       ["device_id": deviceId, "device_display_name": name, "member_id": FamilyFixtures.owner])
        do {
            _ = try await admin.createPairingInvitation(memberId: FamilyFixtures.owner, deviceDisplayName: name, deviceId: FamilyFixtures.other)
            XCTFail("Expected to reject an invitation for another device")
        } catch DesktopAdminError.invalidResponse {}
    }

    func testAgentSecretResponseIsRedactedAndCLIUsesSecureInput() throws {
        let json = #"{"token_id":"\#(FamilyFixtures.device)","token":"\#(FamilyFixtures.token)","mcp_config":{"http":{"url":"\#(FamilyFixtures.origin)/agent/v1/mcp"}},"cli_config":{"origin":"\#(FamilyFixtures.origin)","token_env":"OPENHEALTH_AGENT_TOKEN"}}"#
        let issued = try WireJSON.decode(FamilyAgentTokenIssue.self, from: Fixtures.data(json))
        XCTAssertEqual(issued.token, FamilyFixtures.token)
        XCTAssertNotNil(issued.mcpConfig["http"])
        let cli = try XCTUnwrap(issued.cliEnvironment)
        XCTAssertTrue(cli.contains("export OPENHEALTH_ORIGIN="))
        XCTAssertTrue(cli.contains("read -rs OPENHEALTH_AGENT_TOKEN"))
        XCTAssertFalse(cli.contains(issued.token))
        XCTAssertFalse(String(reflecting: issued).contains(issued.token))
    }

    func testInvitationQRContainsCanonicalWireAndComputesSixDigitCode() throws {
        let invite = try invitation()
        XCTAssertEqual(invite.memberId, FamilyFixtures.owner)
        XCTAssertEqual(invite.expiresAt.timeIntervalSince1970, 1_800_000_000)
        XCTAssertEqual(try invite.qrData(), Fixtures.data(FamilyFixtures.invite))
        XCTAssertFalse(String(reflecting: invite).contains("upload_secret"))

        let qr = try invite.qrImage(scale: 7)
        let detection = VNDetectBarcodesRequest()
        detection.symbologies = [.qr]
        try VNImageRequestHandler(cgImage: qr).perform([detection])
        XCTAssertEqual(detection.results?.first?.payloadStringValue, FamilyFixtures.invite)

        let response = try invite.deviceResponse(from: " \n\(FamilyFixtures.deviceResponse)\n")
        XCTAssertEqual(response.confirmationCode, FamilyFixtures.shortCode)
        XCTAssertTrue(FamilyDeviceResponse.isValidCode(response.confirmationCode))
        XCTAssertFalse(FamilyDeviceResponse.isValidCode("１２３４５６"))
        XCTAssertThrowsError(try invite.deviceResponse(from: FamilyFixtures.deviceResponse
            .replacingOccurrences(of: FamilyFixtures.device, with: FamilyFixtures.other)))
    }

    func testFamilyAndAgentAuditLabels() throws {
        let rows = [
            ("mac-owner", "family.members.delete", "家庭管理", "受理家庭成员删除"),
            ("mac-owner", "family.pairings.enroll.active", "家庭管理", "激活设备配对"),
            ("agent-token", "agent.get_metric_samples.403", "Personal Agent", "查询点级样本失败"),
            ("agent-token", "agent.records.201", "Personal Agent", "创建 Agent 记录"),
            ("mac-owner", "agent.webhook.retry", "Agent 通知", "Webhook 等待重试")
        ]
        for (actor, action, resource, expected) in rows {
            let json = #"{"event_ref":"ref","created_at":"time","actor":"\#(actor)","action":"\#(action)","resource_type":"\#(resource)","summary":"脱敏"}"#
            let row = try WireJSON.decode(AuditEventRow.self, from: Fixtures.data(json))
            XCTAssertEqual(row.actionLabel, expected)
            XCTAssertEqual(row.resourceLabel, resource)
            XCTAssertEqual(row.actorLabel, actor == "agent-token" ? "Personal Agent" : "本机服务")
        }
    }

    private func invitation() throws -> FamilyPairingInvitation {
        let result = try WireJSON.decode(FamilyPairingInvitationResponse.self,
                                         from: Fixtures.data(#"{"invite":\#(FamilyFixtures.invite)}"#))
        return result.invite
    }
}

private actor OnlinePairingFixtureTransport: DesktopTransport {
    let payload: String
    let mailboxId: String
    let confirmedStatus: Int
    private(set) var requests: [URLRequest] = []
    private var pollCount = 0

    init(payload: String, mailboxId: String, confirmedStatus: Int) {
        self.payload = payload
        self.mailboxId = mailboxId
        self.confirmedStatus = confirmedStatus
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let url = request.url!
        let status: Int, body: Data
        let base = "\"mailbox_id\":\"\(mailboxId)\",\"expires_at\":1800000000"
        switch url.path {
        case "/local/v2/pairings/invitations":
            let nested = try JSONSerialization.jsonObject(with: Fixtures.data(FamilyFixtures.invite))
            body = try JSONSerialization.data(withJSONObject: ["invite": nested, "mailbox_id": mailboxId, "qr_payload": payload])
            status = 201
        case "/local/v2/pairings/mailboxes/\(mailboxId)":
            pollCount += 1
            status = 200
            switch pollCount {
            case 1: body = Fixtures.data("{\"status\":\"waiting_device\",\(base)}")
            case 2:
                body = Fixtures.data("{\"status\":\"responded\",\(base),\"device_response\":\(FamilyFixtures.deviceResponse),\"confirmation_code\":\"\(FamilyFixtures.shortCode)\"}")
            default:
                body = Fixtures.data("{\"status\":\"completed\",\(base)}")
            }
        case "/local/v2/pairings/enroll":
            status = confirmedStatus
            body = Fixtures.data(#"{"device_id":"\#(FamilyFixtures.device)","pairing_epoch":"\#(FamilyFixtures.epoch)","status":"\#(status == 202 ? "pending" : "active")"}"#)
        default:
            status = 404
            body = Fixtures.data("{}")
        }
        return (body, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

private actor FirstDataFixtureTransport: DesktopTransport {
    let dataArrives: Bool
    private(set) var directoryReads = 0

    init(dataArrives: Bool) { self.dataArrives = dataArrives }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        var status = 200
        let body: String
        switch url.path {
        case "/local/v2/status": body = Fixtures.status
        case "/local/v2/members":
            directoryReads += 1
            let members = FamilyFixtures.members(otherHasData: false)
            body = dataArrives && directoryReads > 1 ? members
                : members.replacingOccurrences(of: "\"last_ingested_at\":\"\(FamilyFixtures.ingestTime)\"",
                                               with: "\"last_ingested_at\":null")
        case "/local/v2/overview": body = Fixtures.overview
        default: body = "{}"; status = 404
        }
        return (Fixtures.data(body), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

extension FamilyAndAgentTests {
    func testOnlinePairingDisplaysExactPayloadThenRequiresExplicitConfirmation() async throws {
        let mailboxId = "00000000-0000-0000-0000-000000000042"
        let payload = #"{"protocol":"oha-family-pair-mailbox-v1","invite":\#(FamilyFixtures.invite),"mailbox":{"mailbox_id":"\#(mailboxId)","mailbox_secret":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","admin_key_id":"00000000-0000-0000-0000-000000000043","admin_public_key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}}"#
        let transport = OnlinePairingFixtureTransport(payload: payload, mailboxId: mailboxId, confirmedStatus: 202)
        let client = DesktopAdminClient(config: try FamilyFixtures.adminConfig(), transport: transport)
        let invitation = try await client.createPairingInvitation(memberId: FamilyFixtures.owner, deviceDisplayName: "机主的 iPhone")
        XCTAssertEqual(invitation.mailboxId, mailboxId)
        XCTAssertEqual(invitation.qrPayload, payload)
        let barcode = VNDetectBarcodesRequest()
        barcode.symbologies = [.qr]
        try VNImageRequestHandler(cgImage: invitation.qrImage()).perform([barcode])
        XCTAssertEqual(barcode.results?.first?.payloadStringValue, payload)
        XCTAssertFalse(String(reflecting: invitation).contains("mailbox_secret"))

        let now = Date(timeIntervalSince1970: 1_799_999_401)
        var session = FamilyPairingSession(invitation: invitation)
        XCTAssertThrowsError(try session.enrollmentAction(now: now))
        let waiting = try await client.pollPairingMailbox(mailboxId: mailboxId)
        try session.receive(waiting, now: now)
        XCTAssertNil(session.onlineResponse)
        let responded = try await client.pollPairingMailbox(mailboxId: mailboxId)
        try session.receive(responded, now: now)
        XCTAssertEqual(session.onlineResponse?.confirmationCode, FamilyFixtures.shortCode)
        XCTAssertThrowsError(try session.enrollmentAction(now: invitation.invite.expiresAt))
        let beforeConfirmation = await transport.requests
        XCTAssertEqual(beforeConfirmation.compactMap(\.httpMethod), ["POST", "GET", "GET"])
        XCTAssertNil(beforeConfirmation[1].httpBody)
        XCTAssertEqual(beforeConfirmation[1].value(forHTTPHeaderField: "Authorization"), "Bearer " + FamilyFixtures.token)

        let result = try await client.send(FamilyPairingResult.self, session.enrollmentAction(now: now))
        try session.recordEnrollment(result)
        XCTAssertEqual(result.status, .pending)
        XCTAssertThrowsError(try session.enrollmentAction(now: now))
        let requests = await transport.requests
        let body = try JSONDecoder().decode([String: JSONValue].self, from: XCTUnwrap(requests.last?.httpBody))
        XCTAssertEqual(body["mailbox_id"], .string(mailboxId))
        XCTAssertEqual(body["confirmation_code"], .string(FamilyFixtures.shortCode))
        XCTAssertNotNil(body["device_response"])

        let completed = try await client.pollPairingMailbox(mailboxId: mailboxId)
        try session.receive(completed, now: now)
        XCTAssertTrue(session.isMailboxCompleted)
    }

    func testLegacyInvitationRouteFallsBackToCanonicalOfflineQR() async throws {
        let invitations = "/local/v2/pairings/invitations", enroll = "/local/v2/pairings/enroll"
        let transport = FixtureTransport(responses: [enroll: "{\"invite\":\(FamilyFixtures.invite)}"],
                                         statusCodesByPath: [invitations: 404, enroll: 201])
        let client = DesktopAdminClient(config: try FamilyFixtures.adminConfig(), transport: transport)
        let result = try await client.createPairingInvitation(memberId: FamilyFixtures.owner, deviceDisplayName: "iPhone")
        XCTAssertNil(result.mailboxId)
        XCTAssertEqual(result.qrPayload, FamilyFixtures.invite)
        let paths = await transport.requests.compactMap { $0.url?.path }
        XCTAssertEqual(paths, [invitations, enroll])
    }

    func testLegacyInvitationMethodNotAllowedFallsBackForNewAndRevokedDevices() async throws {
        let invitations = "/local/v2/pairings/invitations", enroll = "/local/v2/pairings/enroll"
        for deviceId in [nil, FamilyFixtures.device] {
            let transport = FixtureTransport(
                responses: [invitations: #"{"error":"method_not_allowed"}"#,
                            enroll: "{\"invite\":\(FamilyFixtures.invite)}"],
                statusCodesByPath: [invitations: 405, enroll: 201]
            )
            let client = DesktopAdminClient(config: try FamilyFixtures.adminConfig(), transport: transport)
            let result = try await client.createPairingInvitation(memberId: FamilyFixtures.owner, deviceDisplayName: "iPhone",
                                                                  deviceId: deviceId)
            XCTAssertNil(result.mailboxId)
            XCTAssertEqual(result.qrPayload, FamilyFixtures.invite)

            let requests = await transport.requests
            XCTAssertEqual(requests.compactMap { $0.url?.path }, [invitations, enroll])
            XCTAssertEqual(requests.compactMap(\.httpMethod), ["POST", "POST"])
            let body = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(requests.last?.httpBody))
            var expected = ["member_id": FamilyFixtures.owner, "device_display_name": "iPhone"]
            expected["device_id"] = deviceId
            XCTAssertEqual(body, expected)
        }
    }

    func testVerifyRelayAuthenticatesWithEmptyJSONAndDecodesThreeSignals() async throws {
        let path = "/local/v2/relay/verify"
        let success = #"{"reachable":true,"authenticated":true,"mailbox_supported":true,"warehouse_id":"\#(FamilyFixtures.owner)","detail":"已验证"}"#
        let transport = FixtureTransport(responses: [path: success])
        let client = DesktopAdminClient(config: try FamilyFixtures.adminConfig(), transport: transport)
        let result = try await client.verifyRelayConnection()
        XCTAssertTrue(result.isReady)
        XCTAssertEqual(result.warehouseId, FamilyFixtures.owner)
        XCTAssertEqual(result.detail, "已验证")
        let requests = await transport.requests
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, path)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + FamilyFixtures.token)
        XCTAssertEqual(String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self), "{}")
        let failure = #"{"reachable":true,"authenticated":false,"mailbox_supported":false,"warehouse_id":null,"detail":"签名探测未通过"}"#
        let failed = try WireJSON.decode(RelayConnectionVerification.self, from: Fixtures.data(failure))
        XCTAssertTrue(failed.reachable)
        XCTAssertFalse(failed.isReady)
    }

    func testVerifyRelayMethodNotAllowedPromptsRuntimeUpgrade() async throws {
        let path = "/local/v2/relay/verify"
        let transport = FixtureTransport(responses: [path: #"{"error":"method_not_allowed"}"#],
                                         statusCodesByPath: [path: 405])
        let client = DesktopAdminClient(config: try FamilyFixtures.adminConfig(), transport: transport)
        do {
            _ = try await client.verifyRelayConnection()
            XCTFail("Expected an unsupported endpoint error")
        } catch let error as DesktopAdminError {
            XCTAssertEqual(error, .unsupportedEndpoint)
            XCTAssertEqual(error.localizedDescription, "当前本机后台服务版本较旧，尚未支持此操作。请升级并重启本机服务。")
        }
    }

    func testChecklistUsesActiveResourcesAndSelectedMembersData() throws {
        let members = try WireJSON.decode(FamilyMembersResponse.self,
                                          from: Fixtures.data(FamilyFixtures.members(otherHasData: false))).items
        let complete = SetupChecklistState(runtimeAndAdminReady: true, relayVerified: true,
                                           members: members, selectedMemberId: FamilyFixtures.owner)
        XCTAssertTrue(complete.isComplete)
        let awaitingData = SetupChecklistState(runtimeAndAdminReady: true, relayVerified: false,
                                               members: members, selectedMemberId: FamilyFixtures.other)
        XCTAssertFalse(awaitingData.runtimeAndRelayReady)
        XCTAssertTrue(awaitingData.hasAnyActiveDevice)
        XCTAssertFalse(awaitingData.hasIngestedData)
        XCTAssertTrue(awaitingData.hasAnyAgentToken)
        let deleting = try WireJSON.decode(FamilyMembersResponse.self,
                                           from: Fixtures.data(FamilyFixtures.members(otherDeleting: true))).items
        XCTAssertFalse(SetupChecklistState(runtimeAndAdminReady: true, relayVerified: true,
                                           members: deleting, selectedMemberId: FamilyFixtures.owner).hasAnyAgentToken)
        for preset in AgentSetupPreset.allCases {
            let client = DesktopAdminClient(config: try FamilyFixtures.adminConfig(), transport: FixtureTransport())
            let request = try client.request(for: preset.issueAction(memberId: FamilyFixtures.owner))
            let body = try JSONDecoder().decode([String: JSONValue].self, from: XCTUnwrap(request.httpBody))
            XCTAssertEqual(body["allow_l3_samples"], .bool(false))
            XCTAssertEqual(body["can_write_records"], .bool(preset == .dailyBrief))
        }
    }

    func testFirstDataPollLoadsOverviewOnceAndHonorsExpiredWindow() async throws {
        let available = FirstDataFixtureTransport(dataArrives: true)
        let model = try model(available)
        await model.refresh()
        XCTAssertEqual(model.firstDataPollMemberId, FamilyFixtures.owner)
        await model.pollForFirstData(memberId: FamilyFixtures.owner, interval: .milliseconds(2), window: .milliseconds(100))
        XCTAssertEqual(model.phase, .ready(hasIngestedData: true))
        XCTAssertNotNil(model.overview)
        XCTAssertNil(model.firstDataPollMemberId)
        let availableReads = await available.directoryReads
        XCTAssertEqual(availableReads, 2)

        let empty = FirstDataFixtureTransport(dataArrives: false)
        let awaiting = try self.model(empty)
        await awaiting.refresh()
        await awaiting.pollForFirstData(memberId: FamilyFixtures.owner, interval: .milliseconds(5), window: .milliseconds(30))
        let readCount = await empty.directoryReads
        XCTAssertGreaterThan(readCount, 1)
        XCTAssertTrue(awaiting.isEmptyWarehouse)
        await awaiting.pollForFirstData(memberId: FamilyFixtures.owner, interval: .milliseconds(5), window: .seconds(2))
        let readsAfterRetry = await empty.directoryReads
        XCTAssertEqual(readsAfterRetry, readCount)
    }
}
