import XCTest
@testable import OpenHealthMacCore

actor FixtureTransport: DesktopTransport {
    let responses: [String: String]
    let statusCode: Int
    let statusCodesByPath: [String: Int]
    let failure: Bool
    private(set) var requests: [URLRequest] = []
    init(responses: [String: String] = [:], statusCode: Int = 200, failure: Bool = false, statusCodesByPath: [String: Int] = [:]) {
        self.responses = responses; self.statusCode = statusCode; self.failure = failure
        self.statusCodesByPath = statusCodesByPath
    }
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        if failure { throw URLError(.timedOut, userInfo: [NSLocalizedDescriptionKey: Fixtures.token]) }
        let path = request.url!.path
        let data = Fixtures.data(responses[path] ?? "{}")
        let optionalPaths = ["/local/v2/members", "/local/v2/longevity", "/local/v2/memory", "/local/v2/experiments"]
        let defaultStatus = optionalPaths.contains(path) && responses[path] == nil ? 404 : statusCode
        return (data, HTTPURLResponse(url: request.url!, statusCode: statusCodesByPath[path] ?? defaultStatus, httpVersion: nil, headerFields: nil)!)
    }
}

private actor RestartedCursorTransport: DesktopTransport {
    private(set) var rejectedCursorCount = 0
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        let cursor = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "cursor" }?.value
        let text: String
        let code: Int
        if url.path == "/local/v2/status" { text = Fixtures.status; code = 200 }
        else if url.path == "/local/v2/members" { text = "{}"; code = 404 }
        else if cursor != nil {
            rejectedCursorCount += 1
            text = #"{"error":"invalid_request"}"#; code = 400
        } else { text = Fixtures.days; code = 200 }
        return (Fixtures.data(text), HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!)
    }
}

final class ConfigurationTests: XCTestCase {
    func testLoopbackOnlyAndExplicitPort() throws {
        for origin in ["http://127.0.0.1:1", "http://127.0.0.1:18789", "http://127.0.0.1:65535"] {
            XCTAssertNoThrow(try DesktopConfig(protocolName: "oha-desktop-read-v2", origin: origin, token: Fixtures.token))
        }
        for origin in ["https://127.0.0.1:18789", "http://127.0.0.1", "http://127.0.0.1:0", "http://127.0.0.1:65536", "http://localhost:18789", "http://127.0.0.1:18789/", "http://localhost.example.com:80", "http://192.168.1.2:80", "http://[::1]:80", "http://user@127.0.0.1:80", "http://127.0.0.1:80?token=secret", "http://127.0.0.1:80/path", "http://127.0.0.1:80#x", "http://127.1:80", "http://2130706433:80"] {
            XCTAssertThrowsError(try DesktopConfig(protocolName: "oha-desktop-read-v2", origin: origin, token: Fixtures.token), origin)
        }
        XCTAssertThrowsError(try DesktopConfig(protocolName: "v1", origin: "http://127.0.0.1:80", token: Fixtures.token))
    }
    func testTokenMustBeExactly32BytesOfUnpaddedBase64URL() throws {
        let origin = "http://127.0.0.1:18789"
        for token in ["", "secret", String(repeating: "A", count: 42), String(repeating: "A", count: 44),
                      Fixtures.token + "=", String(repeating: "+", count: 43), String(repeating: "/", count: 43),
                      String(repeating: "A", count: 42) + "B", "bad\r\nvalue", String(repeating: "A", count: 42) + "\n"] {
            XCTAssertThrowsError(try DesktopConfig(protocolName: "oha-desktop-read-v2", origin: origin, token: token))
        }
        let validToken = Data(repeating: 255, count: 32).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        XCTAssertEqual(validToken.count, 43)
        XCTAssertNoThrow(try DesktopConfig(protocolName: "oha-desktop-read-v2", origin: origin, token: validToken))
    }
    func testConfigPathPrecedenceWithoutReadingPersonalFiles() {
        let home = URL(fileURLWithPath: "/synthetic-home")
        XCTAssertEqual(DesktopConfig.configurationURL(environment: ["OHA_DESKTOP_CONFIG": "/fixture/config.json"], home: home).path, "/fixture/config.json")
        XCTAssertEqual(DesktopConfig.configurationURL(environment: [:], home: home).path, "/synthetic-home/OpenHealthAgentPersonal/setup/desktop-read.json")
    }
    func testConfigWireAndRedactedDescription() throws {
        let data = try JSONSerialization.data(withJSONObject: ["protocol": "oha-desktop-read-v2", "origin": "http://127.0.0.1:18789", "token": Fixtures.token, "token_id": "synthetic", "issued_at": "2026-11-29T00:00:00Z"])
        let config = try DesktopConfig.decode(data)
        XCTAssertFalse(String(describing: config).contains(Fixtures.token))
        XCTAssertFalse(String(reflecting: config).contains(Fixtures.token))
        XCTAssertFalse(String(describing: config.customMirror.children.map(\.value)).contains(Fixtures.token))
        XCTAssertThrowsError(try DesktopConfig.decode(Fixtures.data("invalid " + Fixtures.token))) { error in
            XCTAssertFalse(error.localizedDescription.contains(Fixtures.token))
        }
    }
}

final class ClientTests: XCTestCase, @unchecked Sendable {
    func client(_ transport: any DesktopTransport) throws -> DesktopClient {
        try DesktopClient(config: DesktopConfig(protocolName: "oha-desktop-read-v2", origin: "http://127.0.0.1:18789", token: Fixtures.token), transport: transport)
    }
    func testAllEndpointsAreGETAuthenticatedAndTokenNeverInURL() throws {
        let client = try client(FixtureTransport())
        let endpoints: [DesktopEndpoint] = [.status, .overview, .days, .catalog, .trend(.standHours), .samples(.standHours), .sleep, .workouts, .pipeline, .audit]
        for endpoint in endpoints {
            let request = try client.request(for: endpoint, query: DesktopQuery(from: "2026-11-01", to: "2026-11-29", date: "2026-11-29", cursor: "synthetic + & / cursor", includeDeleted: true))
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + Fixtures.token)
            XCTAssertFalse(request.url!.absoluteString.contains(Fixtures.token))
            XCTAssertEqual(request.url?.host, "127.0.0.1")
        }
    }
    func testCursorEncodingAndDeletedDefault() throws {
        let client = try client(FixtureTransport())
        let request = try client.request(for: .samples(.steps), query: DesktopQuery(cursor: "a&b+c/="))
        let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(items.first { $0.name == "cursor" }?.value, "a&b+c/=")
        XCTAssertEqual(items.first { $0.name == "include_deleted" }?.value, "false")
        XCTAssertTrue(request.url!.absoluteString.contains("%2B"))
    }
    func testRouteSpecificLimitsAndAllHistoryTrend365() throws {
        let client = try client(FixtureTransport())
        for (endpoint, expected) in [(DesktopEndpoint.days, 90), (.trend(.steps), 365), (.samples(.steps), 200), (.workouts, 200), (.pipeline, 100), (.audit, 100)] {
            let request = try client.request(for: endpoint, query: DesktopQuery(limit: 1000))
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertEqual(query.first { $0.name == "limit" }?.value, String(expected))
            XCTAssertFalse(query.contains { $0.name == "from" || $0.name == "to" })
        }
    }
    func test401And403AreAuthInvalid() async throws {
        for code in [401, 403] { try await assertError(.authInvalid, transport: FixtureTransport(statusCode: code)) }
    }
    func test503PausedKeyAndOther503() async throws {
        for body in [#"{"detail":"paused_key"}"#, #"{"detail":{"code":"paused_key"}}"#, #"{"error":{"code":"paused_key"}}"#] {
            try await assertError(.pausedKey, transport: FixtureTransport(responses: ["/local/v2/status": body], statusCode: 503))
        }
        try await assertError(.serviceUnavailable, transport: FixtureTransport(statusCode: 503))
    }
    func testOfflineTimeoutNeverLeaksUnderlyingError() async throws {
        try await assertError(.runtimeOffline, transport: FixtureTransport(failure: true))
    }
    func testInvalidJSONAndRedirectFailClosed() async throws {
        try await assertError(.invalidResponse, transport: FixtureTransport())
        try await assertError(.serviceUnavailable, transport: FixtureTransport(statusCode: 302))
    }
    private func assertError(_ expected: DesktopError, transport: any DesktopTransport) async throws {
        do {
            _ = try await client(transport).fetch(SystemStatusModel.self, .status)
            XCTFail("Expected safe error")
        } catch {
            XCTAssertEqual(error as? DesktopError, expected)
            XCTAssertFalse(error.localizedDescription.contains(Fixtures.token))
            XCTAssertFalse(String(reflecting: error).contains(Fixtures.token))
        }
    }
}

final class PaginationTests: XCTestCase {
    func testKeysetForwardBackLoadingAndReset() {
        var state = PaginationState()
        XCTAssertFalse(state.next())
        state.begin()
        XCTAssertTrue(state.isLoading)
        XCTAssertFalse(state.previous())
        state.finish(next: "page2", hasMore: true, itemCount: 50)
        XCTAssertTrue(state.next())
        XCTAssertEqual(state.cursor, "page2")
        XCTAssertEqual(state.pageNumber, 2)
        state.finish(next: "page3", hasMore: true, itemCount: 50)
        XCTAssertTrue(state.next())
        XCTAssertTrue(state.previous())
        XCTAssertEqual(state.cursor, "page2")
        XCTAssertTrue(state.previous())
        XCTAssertNil(state.cursor)
        state.reset()
        XCTAssertFalse(state.canGoNext)
        XCTAssertEqual(state.pageNumber, 1)
    }
    func testHasMoreWithoutCursorCannotAdvance() {
        var state = PaginationState()
        state.finish(next: nil, hasMore: true, itemCount: 50)
        XCTAssertFalse(state.canGoNext)
    }
}

@MainActor final class WorkspaceTests: XCTestCase {
    func makeModel(status: String = Fixtures.status, extra: [String: String] = [:]) throws -> (WorkspaceModel, FixtureTransport) {
        let transport = FixtureTransport(responses: ["/local/v2/status": status].merging(extra) { _, new in new })
        let config = try DesktopConfig(protocolName: "oha-desktop-read-v2", origin: "http://127.0.0.1:18789", token: Fixtures.token)
        return (WorkspaceModel(clientProvider: { DesktopClient(config: config, transport: transport) }), transport)
    }
    func testEmptyWarehouseDoesNotFetchOrFakeZeroOverview() async throws {
        let (model, transport) = try makeModel(status: Fixtures.status.replacingOccurrences(of: "\"has_ingested_data\":true", with: "\"has_ingested_data\":false"))
        await model.refresh()
        XCTAssertTrue(model.isEmptyWarehouse)
        XCTAssertNil(model.overview)
        let requests = await transport.requests
        XCTAssertEqual(requests.compactMap { $0.url?.path }, ["/local/v2/status", "/local/v2/members"])
    }
    func testUnreadablePausedStatusStopsBeforeReadingData() async throws {
        let status = Fixtures.status.replacingOccurrences(of: "\"idle\"", with: "\"paused_key\"")
            .replacingOccurrences(of: "\"database_ready\":true", with: "\"database_ready\":false")
        let (model, transport) = try makeModel(status: status)
        await model.refresh()
        XCTAssertEqual(model.phase, .pausedKey)
        XCTAssertNil(model.processorRestrictionNotice)
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
    }
    func testFiltersResetPageAndKeepNormalizedSamples() async throws {
        let (model, _) = try makeModel(extra: ["/local/v2/metrics/catalog": Fixtures.catalog, "/local/v2/metrics/stand_hours/trend": Fixtures.trend, "/local/v2/metrics/stand_hours/samples": Fixtures.samples])
        model.section = .metrics; model.selectMetric(.standHours)
        await model.refresh()
        XCTAssertEqual(model.visibleSamples.count, 1)
        XCTAssertEqual(model.visibleSamples[0].value, 2)
        model.movePage(.samples, forward: true)
        XCTAssertEqual(model.page(.samples).pageNumber, 2)
        model.showDeleted(true, for: .samples)
        XCTAssertEqual(model.page(.samples).pageNumber, 1)
        XCTAssertTrue(model.visibleSamples.isEmpty)
        await model.refresh()
        XCTAssertEqual(model.visibleSamples.count, 2)
        model.setRange(.all)
        XCTAssertNil(model.query().from); XCTAssertNil(model.query().to)
        XCTAssertEqual(model.trendQuery().limit, 365)
        model.setRange(.week); model.setRangeEndDate("2026-11-29")
        XCTAssertEqual(model.query().from, "2026-11-23")
        XCTAssertEqual(model.trendQuery().limit, 7)
    }
    func testWorkoutAndSleepDeletedDefaultsAndSelections() async throws {
        let (model, _) = try makeModel(extra: ["/local/v2/workouts": Fixtures.workouts, "/local/v2/sleep/segments": Fixtures.sleep])
        model.section = .workouts; await model.refresh()
        XCTAssertFalse(model.deletedWorkouts)
        XCTAssertEqual(model.visibleWorkouts.count, 1)
        model.setWorkoutType("cycling"); XCTAssertTrue(model.visibleWorkouts.isEmpty)
        model.section = .sleep; await model.refresh()
        XCTAssertFalse(model.deletedSleep); XCTAssertEqual(model.visibleSleep.count, 1)
    }
    func testSigningWarningThreshold() throws {
        let text = Fixtures.status.replacingOccurrences(of: "\"days_remaining\":null", with: "\"days_remaining\":3")
        let status = try WireJSON.decode(SystemStatusModel.self, from: Fixtures.data(text))
        XCTAssertTrue(status.signingProfiles[0].needsAttention)
    }
    func testExpiredCursorReloadsFirstPageAfterRuntimeRestart() async throws {
        let transport = RestartedCursorTransport()
        let config = try DesktopConfig(protocolName: "oha-desktop-read-v2", origin: "http://127.0.0.1:18789", token: Fixtures.token)
        let model = WorkspaceModel(clientProvider: { DesktopClient(config: config, transport: transport) })
        model.section = .daily
        await model.refresh()
        model.movePage(.days, forward: true)
        XCTAssertEqual(model.page(.days).pageNumber, 2)
        await model.refresh()
        XCTAssertEqual(model.page(.days).pageNumber, 1)
        XCTAssertEqual(model.phase, .ready(hasIngestedData: true))
        XCTAssertFalse(model.days.isEmpty)
        let count = await transport.rejectedCursorCount
        XCTAssertEqual(count, 1)
    }
    func testAllModulesLoadThroughTheTenFrozenEndpoints() async throws {
        let extra = ["/local/v2/overview": Fixtures.overview, "/local/v2/days": Fixtures.days,
                     "/local/v2/metrics/catalog": Fixtures.catalog, "/local/v2/metrics/steps/trend": Fixtures.trend,
                     "/local/v2/metrics/steps/samples": Fixtures.samples, "/local/v2/sleep/segments": Fixtures.sleep,
                     "/local/v2/workouts": Fixtures.workouts, "/local/v2/sync/pipeline": Fixtures.pipeline,
                     "/local/v2/audit/events": Fixtures.audit]
        let (model, transport) = try makeModel(extra: extra)
        for section in DesktopSection.allCases {
            model.section = section
            await model.refresh()
            XCTAssertNil(model.error)
            XCTAssertEqual(model.phase, .ready(hasIngestedData: true))
        }
        let paths = await transport.requests.compactMap { $0.url?.path }
        XCTAssertEqual(Set(paths.filter { $0 != "/local/v2/members" && $0 != "/local/v2/longevity" }).count, 10)
    }
    func testOfflineAuthAndConfigurationAreDistinctPhases() async throws {
        let config = try DesktopConfig(protocolName: "oha-desktop-read-v2", origin: "http://127.0.0.1:18789", token: Fixtures.token)
        for (transport, expected) in [(FixtureTransport(statusCode: 401), DesktopConnectionPhase.authInvalid),
                                      (FixtureTransport(failure: true), .runtimeOffline)] {
            let model = WorkspaceModel(clientProvider: { DesktopClient(config: config, transport: transport) })
            await model.refresh()
            XCTAssertEqual(model.phase, expected)
            XCTAssertNil(model.overview)
            XCTAssertFalse(model.isEmptyWarehouse)
        }
        let model = WorkspaceModel(clientProvider: { throw DesktopError.configurationMissing })
        await model.refresh()
        XCTAssertEqual(model.phase, .unconfiguredFirstRun)
        XCTAssertFalse(model.isEmptyWarehouse)
    }
}
