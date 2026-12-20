import XCTest
@testable import OpenHealthMacCore

private actor PerformanceRequestGate {
    private(set) var hasStarted = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    func suspend() async {
        hasStarted = true
        if !released { await withCheckedContinuation { continuation = $0 } }
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

private actor PerformanceTransport: DesktopTransport {
    static let owner = "00000000-0000-0000-0000-000000000001"
    static let other = "00000000-0000-0000-0000-000000000002"
    private(set) var requests: [URLRequest] = []
    let legacyRecords: Bool
    let ignoresRecordFilter: Bool
    private var pausedPath: String?
    private var pending: CheckedContinuation<Void, Never>?
    private var started: CheckedContinuation<Void, Never>?
    private var overrides: [String: (String, Int)] = [:]
    private var gates: [String: PerformanceRequestGate] = [:]
    init(legacyRecords: Bool = false, ignoresRecordFilter: Bool = false) {
        self.legacyRecords = legacyRecords
        self.ignoresRecordFilter = ignoresRecordFilter
    }
    func clear() { requests = [] }
    func paths() -> [String] { requests.compactMap { $0.url?.path } }
    func respond(_ path: String, json: String, status: Int = 200, port: Int? = nil) {
        overrides[port.map { "\($0):\(path)" } ?? path] = (json, status)
    }
    func pauseNext(_ path: String) { pausedPath = path }
    func holdNext(_ path: String, port: Int = 18789, gate: PerformanceRequestGate) {
        gates["\(port):\(path)"] = gate
    }
    func waitUntilPaused() async {
        if pending == nil { await withCheckedContinuation { started = $0 } }
    }
    func release() { pending?.resume(); pending = nil }
    static func query(_ request: URLRequest, _ key: String) -> String? {
        URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == key }?.value
    }
    static func object(_ json: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Fixtures.data(json)) as? [String: Any])
    }
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let path = request.url!.path
        if let gate = gates.removeValue(forKey: "\(request.url!.port ?? 0):\(path)") { await gate.suspend() }
        if path == pausedPath {
            pausedPath = nil
            await withCheckedContinuation {
                pending = $0
                started?.resume()
                started = nil
            }
        }
        if let (json, status) = overrides["\(request.url!.port ?? 0):\(path)"] ?? overrides[path] {
            return (Fixtures.data(json), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        let cursor = Self.query(request, "cursor")
        var code = 200
        var body: [String: Any]
        switch path {
        case "/local/v2/status": body = try Self.object(Fixtures.status)
        case "/local/v2/members":
            body = ["items": [Self.owner, Self.other].enumerated().map { index, id in
                ["member_id": id, "slug": index == 0 ? "owner" : "other", "display_name": "合成成员",
                 "role": index == 0 ? "owner" : "member", "is_primary": index == 0, "device_count": 1,
                 "last_ingested_at": "2026-11-29T00:00:00Z", "agent_token_count": 0, "webhook_status": "disabled"] as [String: Any]
            }]
        case "/local/v2/overview":
            body = try Self.object(Fixtures.overview)
            body["member_preferences"] = ["hide_scores_mode": Self.query(request, "member_id") == Self.other]
        case "/local/v2/members/" + Self.owner, "/local/v2/members/" + Self.other:
            body = ["member_id": Self.query(request, "member_id") ?? Self.owner, "devices": [], "agent_tokens": [], "webhooks": []]
        case "/local/v2/workouts":
            body = try Self.object(Fixtures.workouts)
            let first = try XCTUnwrap((body["items"] as? [[String: Any]])?.first)
            let start = Int(cursor ?? "0") ?? 0
            let size = Int(Self.query(request, "limit") ?? "50") ?? 50
            let end = min(43, start + size)
            body["items"] = (start..<end).map { index in var row = first; row["row_cursor_id"] = "workout-\(index)"; return row }
            body["limit"] = size
            body["has_more"] = end < 43
            body["next_cursor"] = end < 43 ? String(end) : NSNull()
        case "/local/v2/sleep/segments":
            body = try Self.object(Fixtures.sleep)
            let first = try XCTUnwrap((body["segments"] as? [[String: Any]])?.first)
            body["segments"] = (0..<503).map { index in var row = first; row["row_cursor_id"] = "sleep-\(index)"; return row }
            body["sleep_dimensions"] = ["sleep_debt_7d_h": 0, "efficiency_pct": 90]
        case "/local/v2/days": body = try Self.object(Fixtures.days)
        case "/local/v2/metrics/catalog":
            body = try Self.object(Fixtures.catalog)
            var items = try XCTUnwrap(body["items"] as? [[String: Any]])
            var night = try XCTUnwrap(items.first)
            night["metric_type"] = "night_hrv_ms"
            items.append(night); body["items"] = items
        case let value where value.hasSuffix("/trend"):
            body = try Self.object(Fixtures.trend)
        case let value where value.hasSuffix("/samples"):
            body = try Self.object(Fixtures.samples)
        case "/local/v2/sync/pipeline", "/local/v2/audit/events":
            body = try Self.object(path.hasSuffix("pipeline") ? Fixtures.pipeline : Fixtures.audit)
            body["next_cursor"] = "next"; body["has_more"] = true
        case "/local/v2/longevity": body = [:]
        case "/local/v2/experiments":
            body = ["items": (0..<23).map { index in
                ["experiment_id": "experiment-\(index)", "tag_key": "tag-\(index % 2)", "status": index < 13 ? "active" : "archived"]
            }, "recent_logs": (0..<91).map { index in
                ["log_id": "log-\(index)", "tag_key": index < 76 ? "tag-0" : "tag-1", "local_date": "2026-11-29"]
            }]
        case "/local/v2/memory":
            body = ["profile": ["sections": ["goals": (0..<43).map { index in
                ["entry_id": "profile-\(index)", "doc_type": "profile", "fact": "合成条目"]
            }]], "active_context": ["sections": ["proposed": (0..<22).map { index in
                ["entry_id": "context-\(index)", "doc_type": "active_context", "status": "proposed", "expires_at": "2026-12-07"]
            }]]]
        case "/local/v2/records":
            let key = Self.query(request, "record_key")
            let prefix = Self.query(request, "record_key_prefix")
            if legacyRecords && (key != nil || prefix != nil) { code = 400; body = [:]; break }
            let recordKey = ignoresRecordFilter && cursor == nil ? "default" : key ?? prefix.map { $0 + "2026_W49" } ?? (legacyRecords && cursor != nil ? "morning_outlook" : "default")
            body = ["items": [["record_id": "record-\(recordKey)", "record_type": Self.query(request, "record_type") ?? "daily_brief",
                "record_key": recordKey, "local_date": "2026-11-29", "title": "合成记录", "summary_markdown": "![untrusted](https://example.test)",
                "payload_json": ["b": 2, "a": ["value": 1]], "created_at": "2026-11-29T00:00:00Z", "updated_at": "2026-11-29T00:00:00Z"]],
                "limit": 30, "next_cursor": "next", "has_more": true]
        default: code = 404; body = [:]
        }
        return (try JSONSerialization.data(withJSONObject: body), HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!)
    }
}

private final class TransportLifetimes: @unchecked Sendable {
    private let lock = NSLock()
    private var created = 0
    private var invalidations: [Int] = []
    func make(_ backend: PerformanceTransport) -> any DesktopTransport {
        lock.lock(); let id = created; created += 1; lock.unlock()
        return LifetimeTransport(backend: backend, id: id, lifetimes: self)
    }
    func invalidate(_ id: Int) { lock.lock(); defer { lock.unlock() }; invalidations.append(id) }
    var invalidated: [Int] { lock.lock(); defer { lock.unlock() }; return invalidations }
}

private struct LifetimeTransport: DesktopTransport {
    let backend: PerformanceTransport
    let id: Int
    let lifetimes: TransportLifetimes
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) { try await backend.data(for: request) }
    func invalidate() { lifetimes.invalidate(id) }
}

private final class PerformanceClientFactory: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    let client: DesktopClient
    init(_ client: DesktopClient) { self.client = client }
    func make() -> DesktopClient { lock.lock(); defer { lock.unlock() }; calls += 1; return client }
    var count: Int { lock.lock(); defer { lock.unlock() }; return calls }
}

@MainActor private final class PendingUpgradeTestProbe {
    var calls = 0
    var pending = false
    func check() -> Bool { calls += 1; return pending }
}

@MainActor final class PaginationPerformanceTests: XCTestCase {
    private func model(_ transport: PerformanceTransport, pendingUpgradeProbe: (@MainActor () -> Bool)? = nil) throws -> WorkspaceModel {
        let config = try DesktopConfig(protocolName: "oha-desktop-read-v2", origin: "http://127.0.0.1:18789", token: Fixtures.token)
        return WorkspaceModel(now: { DesktopDisplay.instant("2026-12-06T12:00:00Z")! },
            clientProvider: { DesktopClient(config: config, transport: transport) }, pendingUpgradeProbe: pendingUpgradeProbe)
    }

    func testCursorLoadsOnlyItsResourceAndKeepsOtherSnapshots() async throws {
        let transport = PerformanceTransport()
        let model = try model(transport)
        model.section = .metrics; await model.refresh()
        let trend = model.trendForQuery
        await transport.clear()
        model.movePage(.samples, forward: true)
        XCTAssertNotNil(model.trendForQuery)
        XCTAssertNotNil(model.displayedSamples)
        await model.refresh()
        let paths = await transport.paths()
        XCTAssertEqual(paths, ["/local/v2/metrics/steps/samples"])
        XCTAssertEqual(model.trendForQuery, trend)

        model.section = .syncAudit; await model.refresh()
        for (kind, expected) in [(PageKind.pipeline, "/local/v2/sync/pipeline"), (.audit, "/local/v2/audit/events")] {
            await transport.clear()
            model.movePage(kind, forward: true); await model.refresh()
            let paths = await transport.paths()
            XCTAssertEqual(paths, [expected])
        }
        model.section = .daily; await model.refresh()
        await transport.clear(); model.movePage(.days, forward: true); await model.refresh()
        let days = await transport.paths()
        XCTAssertEqual(days, ["/local/v2/days"])
    }

    func testWarmSectionsReusePreferencesButMemberSwitchClearsAndReloads() async throws {
        let transport = PerformanceTransport()
        let model = try model(transport)
        await model.refresh()
        XCTAssertNotNil(model.memberPreferences)
        for section in [DesktopSection.sleep, .workouts, .longevity, .familyControl] {
            await transport.clear(); model.section = section; await model.refresh()
            let paths = await transport.paths()
            XCTAssertFalse(paths.contains("/local/v2/overview"))
            XCTAssertFalse(paths.contains("/local/v2/status"))
            XCTAssertFalse(paths.contains("/local/v2/members"))
        }
        model.selectMember(PerformanceTransport.other)
        XCTAssertNil(model.memberPreferences)
        XCTAssertNil(model.workouts)
        XCTAssertNil(model.sleep)
        XCTAssertTrue(model.sleepIntervals.isEmpty)
        XCTAssertTrue(model.memoryPresentation.profile.isEmpty)
        await transport.clear(); await model.refresh()
        XCTAssertTrue(model.hideScoresMode)
        let paths = await transport.paths()
        XCTAssertTrue(paths.contains("/local/v2/status"))
        XCTAssertTrue(paths.contains("/local/v2/members"))
        XCTAssertEqual(paths.filter { $0 == "/local/v2/overview" }.count, 1)
        await transport.clear(); await model.refreshFully()
        let full = await transport.paths()
        XCTAssertTrue(full.contains("/local/v2/status"))
        XCTAssertTrue(full.contains("/local/v2/members"))
        XCTAssertEqual(full.filter { $0 == "/local/v2/overview" }.count, 1)
    }

    func testMetricSelectionReusesCatalogAndNightHRVHasOnlyTrend() async throws {
        let transport = PerformanceTransport()
        let model = try model(transport)
        model.section = .metrics; await model.refresh()
        await transport.clear(); model.selectMetric(.standHours); await model.refresh()
        let paths = await transport.paths()
        XCTAssertEqual(paths, ["/local/v2/metrics/stand_hours/trend", "/local/v2/metrics/stand_hours/samples"])
        await transport.clear(); model.selectMetric(.nightHrvMs); await model.refresh()
        let night = await transport.paths()
        XCTAssertEqual(night, ["/local/v2/metrics/night_hrv_ms/trend"])
    }

    func test43WorkoutsReachEveryRowIn20_20_3PagesAndSelectionReconciles() async throws {
        let transport = PerformanceTransport()
        let model = try model(transport)
        model.section = .workouts; model.setRange(.all); await model.refresh()
        XCTAssertEqual(model.query(for: .workouts).limit, 20)
        var ids = model.visibleWorkouts.map(\.id)
        XCTAssertEqual(ids.count, 20)
        XCTAssertEqual(model.selectedWorkout, ids.first)
        for count in [20, 3] {
            await transport.clear(); model.movePage(.workouts, forward: true)
            XCTAssertEqual(model.displayedWorkouts.count, 20)
            await model.refresh()
            XCTAssertEqual(model.visibleWorkouts.count, count)
            XCTAssertEqual(model.selectedWorkout, model.visibleWorkouts.first?.id)
            ids += model.visibleWorkouts.map(\.id)
            let paths = await transport.paths()
            XCTAssertEqual(paths, ["/local/v2/workouts"])
        }
        XCTAssertEqual(Set(ids).count, 43)
        XCTAssertFalse(model.page(.workouts).canGoNext)
        model.movePage(.workouts, forward: false); await model.refresh()
        XCTAssertEqual(model.visibleWorkouts.count, 20)
        XCTAssertEqual(model.visibleWorkouts.first?.id, "workout-20")
    }

    func testExperimentsAndGroupedLogsAreFullyReachable() async throws {
        let transport = PerformanceTransport()
        let model = try model(transport)
        model.section = .longevity; model.showExperiments(true); await model.refresh()
        XCTAssertEqual(model.logsByTag["tag-0"]?.count, 76)
        XCTAssertEqual(model.logsByTag["tag-1"]?.count, 15)
        var ids: [String] = []
        for number in 1...3 { model.setExperimentPage(number); ids += model.experimentPage.items.map(\.id) }
        XCTAssertEqual(Set(ids).count, 23)
        let experiment = try XCTUnwrap(model.experiments?.items?.first)
        var logIDs: [String] = []
        for number in 1...6 { model.setLogPage(number, for: experiment); logIDs += model.logPage(for: experiment).items.map(\.id) }
        XCTAssertEqual(Set(logIDs).count, 76)
        model.setExperimentFilter(.active)
        XCTAssertEqual(model.experimentPage.total, 13)
        model.setExperimentFilter(.archived)
        XCTAssertEqual(model.experimentPage.total, 10)
        model.setExperimentFilter(.all)
        XCTAssertEqual(model.experimentPage.total, 23)
    }

    func testSleepPagesAndDenseWindowsPreserveFullNightSummary() async throws {
        let transport = PerformanceTransport()
        let model = try model(transport)
        model.section = .sleep; await model.refresh()
        let summary = model.sleep?.summary
        let dimensions = model.sleep?.sleepDimensions
        var ids: [String] = []
        for number in 1...11 { model.setSleepDetailPage(number); ids += model.sleepDetailPage.items.map(\.id) }
        XCTAssertEqual(Set(ids).count, 503)
        XCTAssertEqual(model.sleepDetailPage.items.count, 3)
        XCTAssertEqual(model.sleep?.summary, summary)
        XCTAssertEqual(model.sleep?.sleepDimensions, dimensions)
        var chartIDs: [String] = []
        for number in 1...3 {
            model.setSleepWindow(number)
            XCTAssertLessThanOrEqual(model.displayedSleepIntervals.count, 240)
            chartIDs += model.displayedSleepIntervals.map(\.id)
        }
        XCTAssertEqual(Set(chartIDs).count, 503)
        model.showAllSleepIntervals(true)
        XCTAssertEqual(model.displayedSleepIntervals.count, 503)
        XCTAssertEqual(model.sleep?.summary, summary)
    }

    func testMemoryPaginationAndExpirationProjection() async throws {
        let transport = PerformanceTransport()
        let model = try model(transport)
        model.section = .agentRecords; model.showPersonalMemory(true); await model.refresh()
        let rows = model.memoryPresentation.profile
        XCTAssertEqual(rows.count, 43)
        XCTAssertEqual([1, 2, 3].map { LocalPage(rows, page: $0, size: 20).items.count }, [20, 20, 3])
        let ids = (1...3).flatMap { LocalPage(rows, page: $0, size: 20).items.map(\.id) }
        XCTAssertEqual(Set(ids).count, 43)
        XCTAssertEqual(model.pendingMemoryProposalCount, 22)
        let expired = MemoryPresentation(model.personalMemory, day: "2026-12-08")
        XCTAssertEqual(expired.pendingCount, 0)
        XCTAssertTrue(expired.context.allSatisfy(\.expired))
    }

    func testRecordKeyFiltersUseOneListRequestAndOnlyWeeklyLoadsTrends() async throws {
        let transport = PerformanceTransport()
        let model = try model(transport)
        model.section = .agentRecords; await model.refresh()
        let trendsPath = "/local/v2/weekly-review-trends"
        let trends = PerformanceRequestGate()
        await transport.holdNext(trendsPath, gate: trends)
        for filter in [AgentRecordFilter.morning, .evening, .weekly] {
            await transport.clear(); model.setRecordFilter(filter); await model.refresh()
            // Weekly selection starts a separate task that may outlive refresh().
            if filter == .weekly {
                try await waitForGate(trends)
                await trends.release()
            }
            let requests = await transport.requests
            let expected = ["/local/v2/records"] + (filter == .weekly ? [trendsPath] : [])
            XCTAssertEqual(requests.compactMap { $0.url?.path }, expected)
            if filter == .weekly {
                let trend = try XCTUnwrap(requests.last)
                XCTAssertEqual(PerformanceTransport.query(trend, "week_id"), "2026-W49")
            }
            let request = try XCTUnwrap(requests.first)
            XCTAssertEqual(PerformanceTransport.query(request, "record_key"), filter.recordKey)
            XCTAssertEqual(PerformanceTransport.query(request, "record_key_prefix"), filter.recordKeyPrefix)
            XCTAssertTrue(model.records?.items.allSatisfy(filter.matches) == true)
            XCTAssertEqual(model.selectedRecordJSON.map(\.key), ["a", "b"])
        }
        await transport.clear(); model.setRecordFilter(nil); await model.refresh()
        let allRequests = await transport.requests
        XCTAssertEqual(allRequests.compactMap { $0.url?.path }, ["/local/v2/records"])
        let all = try XCTUnwrap(allRequests.first)
        XCTAssertNil(PerformanceTransport.query(all, "record_key"))
        XCTAssertNil(PerformanceTransport.query(all, "record_key_prefix"))
        XCTAssertEqual(model.records?.items.first?.recordKey, "default")
        await transport.clear(); model.movePage(.records, forward: true); await model.refresh()
        let paths = await transport.paths()
        XCTAssertEqual(paths, ["/local/v2/records"])
    }

    func testOldRecordRuntime400OrIgnoredFilterRemainsBrowsable() async throws {
        for transport in [PerformanceTransport(legacyRecords: true), PerformanceTransport(ignoresRecordFilter: true)] {
            let model = try model(transport)
            model.section = .agentRecords; model.setRecordFilter(.morning); await model.refresh()
            XCTAssertNil(model.error)
            XCTAssertEqual(model.records?.items.first?.recordKey, "morning_outlook")
        }
    }

    func testCanManageFamilyUsesCachedUpgradeProbe() async throws {
        let probe = PendingUpgradeTestProbe()
        let transport = PerformanceTransport()
        let config = try DesktopConfig(protocolName: "oha-desktop-read-v2", origin: "http://127.0.0.1:18789", token: Fixtures.token)
        let admin = try DesktopAdminConfig(protocolName: "oha-desktop-admin-v1", origin: "http://127.0.0.1:18789", token: Fixtures.token)
        let model = WorkspaceModel(clientProvider: { DesktopClient(config: config, transport: transport) },
            adminClientProvider: { DesktopAdminClient(config: admin, transport: transport) },
            pendingUpgradeProbe: { probe.check() })
        XCTAssertEqual(probe.calls, 1)
        await model.refresh()
        let afterRefresh = probe.calls
        XCTAssertTrue(model.canManageFamily)
        for _ in 0..<100 { _ = model.canManageFamily }
        XCTAssertEqual(probe.calls, afterRefresh)
        probe.pending = true
        XCTAssertThrowsError(try model.managementClient())
        XCTAssertFalse(model.canManageFamily)
        XCTAssertEqual(probe.calls, afterRefresh + 1)
        model.endFamilyChange()
        XCTAssertEqual(probe.calls, afterRefresh + 2)
    }

    func testRefreshOwnerCoalescesEntrypointsAndReusesClient() async throws {
        let transport = PerformanceTransport()
        let config = try DesktopConfig(protocolName: "oha-desktop-read-v2", origin: "http://127.0.0.1:18789", token: Fixtures.token)
        let factory = PerformanceClientFactory(DesktopClient(config: config, transport: transport))
        let model = WorkspaceModel(clientProvider: { factory.make() })
        model.section = .workouts
        await transport.pauseNext("/local/v2/workouts")
        let first = Task { await model.refresh() }
        await transport.waitUntilPaused()
        var joining = false
        let second = Task { joining = true; await model.refresh() }
        while !joining { await Task.yield() }
        await transport.release()
        await first.value; await second.value
        let paths = await transport.paths()
        XCTAssertEqual(paths.filter { $0 == "/local/v2/workouts" }.count, 1)
        await model.refreshFully()
        XCTAssertEqual(factory.count, 1)
    }

    func testCancelledMemberLoadCannotRestoreOldPresentation() async throws {
        let transport = PerformanceTransport()
        let model = try model(transport)
        model.section = .workouts; await model.refresh()
        await transport.pauseNext("/local/v2/workouts")
        let old = Task { await model.refreshFully() }
        await transport.waitUntilPaused()
        model.selectMember(PerformanceTransport.other)
        XCTAssertTrue(model.displayedWorkouts.isEmpty)
        XCTAssertNil(model.displayedWorkout)
        await model.refresh()
        XCTAssertTrue(model.hideScoresMode)
        await transport.release(); await old.value
        XCTAssertEqual(model.selectedMemberId, PerformanceTransport.other)
        XCTAssertTrue(model.hideScoresMode)
        XCTAssertEqual(model.displayedWorkouts.count, 20)
    }

    func testSampleFilterDuringTrendLoadStillFinishesTrend() async throws {
        let transport = PerformanceTransport()
        let model = try model(transport)
        model.section = .metrics
        await transport.pauseNext("/local/v2/metrics/steps/trend")
        let first = Task { await model.refresh() }
        await transport.waitUntilPaused()
        model.showDeleted(true, for: .samples)
        await model.refresh()
        await transport.release(); await first.value
        XCTAssertNotNil(model.trendForQuery)
        XCTAssertNotNil(model.samplesForQuery)
        XCTAssertNil(model.error)
    }

    func testDateCacheRetainsDSTAndGregorianBoundariesAcrossConcurrentReaders() async {
        let outputs = await withTaskGroup(of: [String].self, returning: [[String]].self) { group in
            for _ in 0..<40 {
                group.addTask {
                    let zone = TimeZone(identifier: "America/Los_Angeles")!
                    return [DesktopDisplay.localTime("2026-03-08T09:30:00Z", timeZone: zone),
                            DesktopDisplay.localTime("2026-03-08T10:30:00Z", timeZone: zone),
                            LocalDay.adding(1, to: "0001-01-01") ?? "",
                            LocalDay.adding(-1, to: "9999-12-31") ?? ""]
                }
            }
            var results: [[String]] = []
            for await value in group { results.append(value) }
            return results
        }
        for output in outputs {
            XCTAssertEqual(output, ["2026-03-08 01:30", "2026-03-08 03:30", "0001-01-02", "9999-12-30"])
        }
    }

    func testCancelledInitiatorDoesNotCancelSharedRefreshOrPageCommit() async throws {
        let transport = PerformanceTransport()
        let model = try model(transport)
        model.section = .workouts
        for page in 1...2 {
            if page == 2 { model.movePage(.workouts, forward: true) }
            await transport.pauseNext("/local/v2/workouts")
            let callerA = Task { await model.refresh() }
            await transport.waitUntilPaused()
            var joined = false
            let callerB = Task { joined = true; await model.refresh() }
            while !joined { await Task.yield() }
            callerA.cancel()
            await transport.release()
            await callerB.value; await callerA.value
            XCTAssertFalse(model.isLoading)
            XCTAssertEqual(model.page(.workouts).pageNumber, page)
            XCTAssertEqual(model.visibleWorkouts.first?.id, page == 1 ? "workout-0" : "workout-20")
            XCTAssertEqual(model.visibleWorkouts.count, 20)
        }
        let paths = await transport.paths()
        XCTAssertEqual(paths.filter { $0 == "/local/v2/workouts" }.count, 2)
    }

    private func json(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private func credential(_ file: URL, port: Int, admin: Bool = false, token: String = Fixtures.token) throws {
        let content = try json(["protocol": admin ? "oha-desktop-admin-v1" : "oha-desktop-read-v2",
            "origin": "http://127.0.0.1:\(port)", "token": token, "token_id": "synthetic", "issued_at": "2026-12-06T00:00:00Z"])
        try Data(content.utf8).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    private func runtimeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("oha-interleaving-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try runtimeCredentials(directory, port: 18789)
        return directory
    }

    private func runtimeCredentials(_ directory: URL, port: Int) throws {
        try credential(directory.appendingPathComponent("desktop-read.json"), port: port)
        try credential(directory.appendingPathComponent("desktop-admin.json"), port: port, admin: true)
    }

    private func runtimeModel(_ transport: PerformanceTransport, directory: URL) -> WorkspaceModel {
        let environment = ["OHA_DESKTOP_CONFIG": directory.appendingPathComponent("desktop-read.json").path,
                           "OHA_DESKTOP_ADMIN_CONFIG": directory.appendingPathComponent("desktop-admin.json").path]
        return WorkspaceModel(adminClientProvider: {
            DesktopAdminClient(config: try DesktopAdminConfig.load(environment: environment, home: directory), transport: transport)
        }, setupEnvironment: environment, setupHome: directory, pendingUpgradeProbe: { false }, transportProvider: { transport })
    }

    private func waitForGate(_ gate: PerformanceRequestGate, file: StaticString = #filePath, line: UInt = #line) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while !(await gate.hasStarted), clock.now < deadline { try await clock.sleep(for: .milliseconds(1)) }
        let started = await gate.hasStarted
        XCTAssertTrue(started, "Expected the interleaved request to start", file: file, line: line)
    }

    func testExplicitSetupSupersedesDefaultRefreshAndDefaultCallerJoinsSetup() async throws {
        let root = try runtimeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = DesktopLocalFile.defaultSetupDirectory(home: root)
        let target = root.appendingPathComponent("Runtime B")
        for (directory, port) in [(original, 18789), (target, 18790)] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try runtimeCredentials(directory, port: port)
        }
        let suite = "oha-interleaved-setup-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let transport = PerformanceTransport()
        var statusB = try PerformanceTransport.object(Fixtures.status)
        statusB["warehouse_id"] = PerformanceTransport.other
        await transport.respond("/local/v2/status", json: try json(statusB), port: 18790)
        let authorization = "/local/v2/pairings/mailboxes/00000000-0000-0000-0000-000000000000"
        await transport.respond(authorization, json: #"{"error":"not_found"}"#, status: 404, port: 18790)
        let model = WorkspaceModel(adminClientProvider: {
            DesktopAdminClient(config: try DesktopAdminConfig.load(environment: [:], home: root, setupDirectory: target), transport: transport)
        }, setupDefaults: defaults, setupEnvironment: [:], setupHome: root, pendingUpgradeProbe: { false }, transportProvider: { transport })
        let result = try WireJSON.decode(LocalBootstrapResult.self, from: Fixtures.data(try json([
            "config_path": target.appendingPathComponent("mac-owner.json").path,
            "desktop_read_path": target.appendingPathComponent("desktop-read.json").path,
            "desktop_admin_path": target.appendingPathComponent("desktop-admin.json").path,
            "warehouse_id": PerformanceTransport.other, "origin": "http://127.0.0.1:18790", "service_started": true
        ])))
        let gateA = PerformanceRequestGate(), gateB = PerformanceRequestGate()
        await transport.holdNext("/local/v2/status", gate: gateA)
        await transport.holdNext("/local/v2/status", port: 18790, gate: gateB)
        XCTAssertEqual(model.section, .overview)
        let old = Task { await model.refresh() }
        try await waitForGate(gateA)
        let setup = Task { await model.finishSetup(result, setupDirectory: target) }
        try await waitForGate(gateB)
        var joined = false
        let menu = Task { joined = true; await model.refresh() }
        while !joined { await Task.yield() }
        await gateA.release(); await old.value
        XCTAssertNil(model.status, "The cancelled A response must not publish while B is pending")
        let pending = await transport.requests
        XCTAssertEqual(pending.filter { $0.url?.port == 18790 && $0.url?.path == "/local/v2/status" }.count, 1)
        await gateB.release()
        let progress = await setup.value
        await menu.value
        guard case .complete = progress else { return XCTFail("B must complete setup: \(progress)") }
        XCTAssertEqual(model.status?.warehouseId, PerformanceTransport.other)
        XCTAssertEqual(try model.managementClient().origin.port, 18790)
        let requests = await transport.requests
        XCTAssertEqual(requests.filter { $0.url?.port == 18790 && $0.url?.path == "/local/v2/status" }.count, 1)
        XCTAssertTrue(requests.contains { $0.url?.port == 18790 && $0.url?.path == authorization
            && $0.value(forHTTPHeaderField: "Authorization") == "Bearer \(Fixtures.token)" })
    }

    func testRelayVerificationDiscardsLateSuccessAndFailureAcrossRuntimeChanges() async throws {
        let path = "/local/v2/relay/verify"
        let ready = #"{"reachable":true,"authenticated":true,"mailbox_supported":true,"warehouse_id":"\#(PerformanceTransport.owner)","detail":"已验证"}"#
        XCTAssertTrue(try WireJSON.decode(RelayConnectionVerification.self, from: Fixtures.data(ready)).isReady)
        for fails in [false, true] {
            let directory = try runtimeDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let transport = PerformanceTransport()
            await transport.respond(path, json: fails ? #"{"error":"unavailable"}"# : ready, status: fails ? 503 : 200, port: 18789)
            await transport.respond(path, json: ready, port: 18790)
            let model = runtimeModel(transport, directory: directory)
            await model.refresh()
            let gate = PerformanceRequestGate()
            await transport.holdNext(path, gate: gate)
            let old = Task { await model.verifyRelayConnection(expectedWarehouseId: PerformanceTransport.owner) }
            try await waitForGate(gate)
            try runtimeCredentials(directory, port: 18790)
            await model.refreshFully()
            XCTAssertEqual(try model.managementClient().origin.port, 18790)
            await gate.release(); await old.value
            XCTAssertNil(model.relayVerification)
            XCTAssertNil(model.relayVerificationError)
            XCTAssertFalse(model.setupChecklist.runtimeAndRelayReady)
            XCTAssertFalse(model.isVerifyingRelay)

            // A normal full refresh rebuilds adminClient without changing configuration identity.
            let sameRuntime = PerformanceRequestGate()
            await transport.holdNext(path, port: 18790, gate: sameRuntime)
            let current = Task { await model.verifyRelayConnection() }
            try await waitForGate(sameRuntime)
            await model.refreshFully()
            await sameRuntime.release(); await current.value
            XCTAssertTrue(model.relayVerification?.isReady == true)
            XCTAssertTrue(model.setupChecklist.runtimeAndRelayReady)
        }
    }

    func testLatePreferencesForSameMemberUUIDCannotOverwriteNewRuntimeOrQueueRefresh() async throws {
        let directory = try runtimeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = PerformanceTransport()
        let path = "/local/v2/members/\(PerformanceTransport.owner)/preferences"
        await transport.respond(path, json: #"{"hide_scores_mode":true,"step_target":100}"#, port: 18789)
        var overviewB = try PerformanceTransport.object(Fixtures.overview)
        overviewB["member_preferences"] = ["hide_scores_mode": false, "step_target": 200] as [String: Any]
        await transport.respond("/local/v2/overview", json: try json(overviewB), port: 18790)
        let model = runtimeModel(transport, directory: directory)
        await model.refresh()
        XCTAssertEqual(model.selectedMemberId, PerformanceTransport.owner)
        let gate = PerformanceRequestGate()
        await transport.holdNext(path, gate: gate)
        let old = Task { try await model.saveMemberPreferences(MemberPreferences(stepTarget: 100, hideScoresMode: true)) }
        try await waitForGate(gate)
        try runtimeCredentials(directory, port: 18790)
        await model.refreshFully()
        XCTAssertEqual(model.selectedMemberId, PerformanceTransport.owner)
        let preferencesB = try XCTUnwrap(model.memberPreferences)
        XCTAssertEqual(preferencesB, MemberPreferences(stepTarget: 200, hideScoresMode: false))
        let key = model.loadKey
        let requests = await transport.requests.count
        await gate.release(); try await old.value
        XCTAssertEqual(model.memberPreferences, preferencesB)
        XCTAssertEqual(model.loadKey, key, "A must not queue a refresh against B")
        let after = await transport.requests.count
        XCTAssertEqual(after, requests)
        XCTAssertFalse(model.isSubmittingFamilyChange)
        // Observe the two private temporary overrides without adding production testing API.
        let fields = Mirror(reflecting: model).children
        let preference = try XCTUnwrap(fields.first { $0.label == "_pendingScorePreference" })
        let resources = try XCTUnwrap(fields.first { $0.label == "_staleScoreResources" })
        XCTAssertTrue(Mirror(reflecting: preference.value).children.isEmpty)
        XCTAssertTrue(Mirror(reflecting: resources.value).children.isEmpty)
    }

    func testLateMemoryAndExperimentResponsesCannotPoisonOrRefreshNewRuntime() async throws {
        let experimentID = PerformanceTransport.other
        let experiment = #"{"experiment_id":"\#(experimentID)","tag_key":"walk","status":"active"}"#
        let memory = #"{"etag":"runtime-b","expired_pending_count":1,"profile":{"read_only":false},"active_context":{"read_only":false}}"#
        for isMemory in [true, false] {
            for fails in [true, false] {
                let directory = try runtimeDirectory()
                defer { try? FileManager.default.removeItem(at: directory) }
                let transport = PerformanceTransport()
                await transport.respond("/local/v2/memory", json: memory)
                await transport.respond("/local/v2/experiments", json: "{\"items\":[\(experiment)]}")
                let path = isMemory ? "/local/v2/memory/compact" : "/local/v2/experiments/\(experimentID)"
                let success = isMemory ? #"{"new_etag":"updated"}"# : experiment
                let failure = isMemory ? #"{"error":"memory_etag_conflict","current_etag":"newer"}"# : #"{"error":"forbidden"}"#
                await transport.respond(path, json: fails ? failure : success, status: fails ? (isMemory ? 409 : 403) : 200, port: 18789)
                await transport.respond(path, json: success, port: 18790)
                let model = runtimeModel(transport, directory: directory)
                model.section = isMemory ? .agentRecords : .longevity
                if isMemory { model.showPersonalMemory(true) } else { model.showExperiments(true) }
                await model.refresh()
                let selected = isMemory ? nil : try XCTUnwrap(model.experiments?.items?.first)
                if isMemory { XCTAssertTrue(model.personalMemory?.canModify == true) }
                let gate = PerformanceRequestGate()
                await transport.holdNext(path, gate: gate)
                let old = Task {
                    if let selected { await model.updateExperiment(selected, status: .paused) }
                    else { await model.compactMemory() }
                }
                try await waitForGate(gate)
                try runtimeCredentials(directory, port: 18790)
                await model.refreshFully()
                XCTAssertEqual(try model.managementClient().origin.port, 18790)
                let memoryB = model.personalMemory, experimentsB = model.experiments
                let key = model.loadKey
                await gate.release(); await old.value
                XCTAssertNil(model.memoryError)
                XCTAssertNil(model.experimentError)
                XCTAssertEqual(model.personalMemory, memoryB)
                XCTAssertEqual(model.experiments, experimentsB)
                XCTAssertEqual(model.loadKey, key)
                XCTAssertFalse(model.isSubmittingFamilyChange)
                if let selected { await model.updateExperiment(selected, status: .paused) }
                else { await model.compactMemory() }
                let writes = await transport.requests.filter { $0.url?.port == 18790 && $0.url?.path == path && $0.httpMethod == "POST" }
                XCTAssertEqual(writes.count, 1, "B operations must remain available after the stale A response")
                XCTAssertNil(model.memoryError)
                XCTAssertNil(model.experimentError)
            }
        }
    }

    func testMidnightSampleFilterAndQueuedPageReloadTrendBeforePublishingNewRange() async throws {
        for queuedPage in [false, true] {
            var now = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 12))!
            let transport = PerformanceTransport()
            let config = try DesktopConfig(protocolName: "oha-desktop-read-v2", origin: "http://127.0.0.1:18789", token: Fixtures.token)
            let model = WorkspaceModel(now: { now }, clientProvider: { DesktopClient(config: config, transport: transport) })
            var trend = try PerformanceTransport.object(Fixtures.trend)
            var point = try XCTUnwrap((trend["points"] as? [[String: Any]])?.first)
            point["local_date"] = "2026-12-05"; point["value"] = 100
            trend["points"] = [point]
            await transport.respond("/local/v2/metrics/steps/trend", json: try json(trend))
            model.section = .metrics
            await model.refresh()
            XCTAssertEqual(model.trendForQuery?.points.first?.localDate, "2026-12-05")
            if queuedPage {
                model.movePage(.samples, forward: true)
                XCTAssertEqual(model.page(.samples).pageNumber, 2)
            }
            now = now.addingTimeInterval(86_400)
            if !queuedPage { model.showDeleted(true, for: .samples) }
            await transport.clear()
            point["local_date"] = "2026-12-06"; point["value"] = 200
            trend["points"] = [point]
            await transport.respond("/local/v2/metrics/steps/trend", json: try json(trend))
            let gate = PerformanceRequestGate()
            await transport.holdNext("/local/v2/metrics/steps/samples", gate: gate)
            let refresh = Task { await model.refresh() }
            try await waitForGate(gate)
            XCTAssertEqual(model.rangeEndDate, "2026-12-06")
            XCTAssertNil(model.trendForQuery, "The D snapshot must stay hidden until the D+1 section commits")
            let requests = await transport.requests
            let trends = requests.filter { $0.url?.path == "/local/v2/metrics/steps/trend" }
            XCTAssertEqual(trends.count, 1)
            XCTAssertEqual(trends.first.flatMap { PerformanceTransport.query($0, "to") }, "2026-12-06")
            await gate.release(); await refresh.value
            XCTAssertEqual(model.trendForQuery?.points.first?.localDate, "2026-12-06")
            XCTAssertEqual(model.trendForQuery?.points.first?.value, 200)
            XCTAssertNotNil(model.samplesForQuery)
            XCTAssertEqual(model.page(.samples).pageNumber, 1)
            XCTAssertNil(model.error)
        }
    }

    func testRuntimeAndTokenChangesClearSnapshotsRebindAdminAndInvalidateTransport() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("oha-config-regression-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let read = directory.appendingPathComponent("desktop-read.json")
        let admin = directory.appendingPathComponent("desktop-admin.json")
        try credential(read, port: 18789); try credential(admin, port: 18789, admin: true)
        let environment = ["OHA_DESKTOP_CONFIG": read.path, "OHA_DESKTOP_ADMIN_CONFIG": admin.path]
        let transport = PerformanceTransport()
        let lifetimes = TransportLifetimes()
        let ownerB = "00000000-0000-0000-0000-000000000003"
        let membersB = try json(["items": [["member_id": ownerB, "slug": "runtime-b", "display_name": "合成 B",
            "role": "owner", "is_primary": true, "device_count": 1, "last_ingested_at": "2026-12-06T00:00:00Z",
            "agent_token_count": 0, "webhook_status": "disabled"]]])
        await transport.respond("/local/v2/members", json: membersB, port: 18790)
        await transport.respond("/local/v2/members/\(ownerB)", json: try json(["member_id": ownerB, "devices": [], "agent_tokens": [], "webhooks": []]), port: 18790)
        let model = WorkspaceModel(adminClientProvider: {
            DesktopAdminClient(config: try DesktopAdminConfig.load(environment: environment, home: directory), transport: transport)
        }, setupEnvironment: environment, setupHome: directory, pendingUpgradeProbe: { false },
            transportProvider: { lifetimes.make(transport) })
        await model.refresh()
        XCTAssertNotNil(model.overview)
        XCTAssertEqual(try model.managementClient().origin.port, 18789)

        // Only the read credential changes. The old admin binding must disappear before B replies.
        try credential(read, port: 18790)
        await transport.pauseNext("/local/v2/status")
        model.section = .familyControl
        let changing = Task { await model.refresh() }
        await transport.waitUntilPaused()
        XCTAssertNil(model.overview)
        XCTAssertNil(model.memberPreferences)
        XCTAssertNil(model.status)
        XCTAssertTrue(model.familyDirectory.isEmpty)
        XCTAssertNil(model.selectedMemberId)
        XCTAssertFalse(model.canManageFamily)
        XCTAssertThrowsError(try model.managementClient())
        XCTAssertEqual(lifetimes.invalidated, [0])
        await transport.release(); await changing.value
        XCTAssertEqual(model.selectedMemberId, ownerB)
        XCTAssertEqual(model.familyDirectory.map(\.slug), ["runtime-b"])
        XCTAssertEqual(model.adminConfigurationError, .originMismatch)
        XCTAssertFalse(model.canManageFamily)
        XCTAssertThrowsError(try model.managementClient())

        try credential(admin, port: 18790, admin: true)
        await model.refreshFully()
        XCTAssertTrue(model.canManageFamily)
        let rebound = try model.managementClient()
        XCTAssertEqual(rebound.origin.port, 18790)
        _ = try await rebound.submit(.renameMember(memberId: ownerB, displayName: "合成名称"))
        let writes = await transport.requests.filter { $0.httpMethod == "POST" }
        XCTAssertEqual(writes.count, 1)
        XCTAssertTrue(writes.allSatisfy { $0.url?.port == 18790 })

        let rotated = Data(repeating: 13, count: 32).base64EncodedString().replacingOccurrences(of: "=", with: "")
        try credential(read, port: 18790, token: rotated)
        await transport.clear()
        model.section = .daily; await model.refresh()
        XCTAssertEqual(lifetimes.invalidated, [0, 1])
        let requests = await transport.requests
        XCTAssertEqual(requests.prefix(2).compactMap { $0.url?.path }, ["/local/v2/status", "/local/v2/members"])
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer \(rotated)")
        XCTAssertEqual(model.selectedMemberId, ownerB)
        XCTAssertEqual(try model.managementClient().origin.port, 18790)
    }

    func testModelDestructionInvalidatesItsCachedTransport() async throws {
        let transport = PerformanceTransport()
        let lifetimes = TransportLifetimes()
        let config = try DesktopConfig(protocolName: "oha-desktop-read-v2", origin: "http://127.0.0.1:18789", token: Fixtures.token)
        weak var released: WorkspaceModel?
        do {
            let client = DesktopClient(config: config, transport: lifetimes.make(transport))
            let model = WorkspaceModel(clientProvider: { client })
            released = model
            await model.refresh()
        }
        XCTAssertNil(released)
        XCTAssertEqual(lifetimes.invalidated, [0])
    }

    func testFreshMetricDataOverridesWarmEmptyCatalog() async throws {
        let transport = PerformanceTransport()
        var catalog = try PerformanceTransport.object(Fixtures.catalog)
        catalog["items"] = try XCTUnwrap(catalog["items"] as? [[String: Any]]).map { item in
            var item = item; item["has_any_samples"] = false; return item
        }
        await transport.respond("/local/v2/metrics/catalog", json: try json(catalog))
        let model = try model(transport)
        model.section = .metrics; await model.refresh()
        XCTAssertEqual(model.catalog.first { $0.metricType == .standHours }?.hasAnySamples, false)
        await transport.clear()
        model.selectMetric(.standHours); await model.refresh()
        XCTAssertNotNil(model.trendForQuery?.points.first?.value)
        XCTAssertFalse(model.visibleSamples.isEmpty)
        XCTAssertEqual(model.currentCatalogItem?.hasAnySamples, true)
        XCTAssertFalse(model.showsMetricNoSamplesNotice) // The exact UI empty-state predicate.
        let paths = await transport.paths()
        XCTAssertEqual(paths, ["/local/v2/metrics/stand_hours/trend", "/local/v2/metrics/stand_hours/samples"])
    }

    func testResourceProjectionOverridesStaleHiddenPreferenceAndKeepsZero() async throws {
        let transport = PerformanceTransport()
        var overview = try PerformanceTransport.object(Fixtures.overview)
        overview["member_preferences"] = ["hide_scores_mode": true]
        await transport.respond("/local/v2/overview", json: try json(overview))
        let model = try model(transport)
        await model.refresh()
        XCTAssertTrue(model.hideScoresMode)

        var sleep = try PerformanceTransport.object(Fixtures.sleep)
        sleep["sleep_dimensions"] = ["efficiency_pct": 90, "sleep_debt_7d_h": 0, "consistency_14d_mad_min": 0]
        await transport.respond("/local/v2/sleep/segments", json: try json(sleep))
        model.section = .sleep; await model.refresh()
        XCTAssertTrue(model.hideScoresMode)
        XCTAssertFalse(model.sleepHidesScores)
        XCTAssertEqual(model.sleep?.sleepDimensions?.sleepDebt7DH, 0)

        var workouts = try PerformanceTransport.object(Fixtures.workouts)
        var row = try XCTUnwrap((workouts["items"] as? [[String: Any]])?.first)
        row["training_load"] = 0; row["workout_effort_score"] = 0; row["training_status"] = "ready"
        workouts["items"] = [row]
        workouts["acwr_7d_28d"] = ["status": "ready", "acwr": 0]
        await transport.respond("/local/v2/workouts", json: try json(workouts))
        model.section = .workouts; await model.refresh()
        XCTAssertFalse(model.workoutHidesScores(try XCTUnwrap(model.displayedWorkout)))
        XCTAssertFalse(model.acwrHidesScores(try XCTUnwrap(model.workouts?.acwr7D28D)))

        await transport.respond("/local/v2/longevity", json: #"{"dimensions":[{"relative_change":0}],"health_age":{"status":"ready","offset_years":0}}"#)
        model.section = .longevity; await model.refresh()
        XCTAssertTrue(model.hideScoresMode)
        XCTAssertFalse(model.longevityHidesScores)

        // Explicit server flags take priority; absent numeric fields stay absent.
        for hidden in [true, false] {
            let dimensions = try WireJSON.decode(SleepDimensions.self, from: Fixtures.data(try json(["hide_scores_mode": hidden, "efficiency_pct": 90])))
            let acwr = try WireJSON.decode(ACWRPayload.self, from: Fixtures.data(try json(["hide_scores_mode": hidden, "acwr": 0])))
            let longevity = try WireJSON.decode(LongevityResponse.self, from: Fixtures.data(try json(["hide_scores_mode": hidden, "dimensions": [["relative_change": 0]]])))
            XCTAssertEqual(dimensions.hidesScores, hidden)
            XCTAssertEqual(acwr.hidesScores, hidden)
            XCTAssertEqual(longevity.hidesScores, hidden)
        }
        sleep["sleep_dimensions"] = ["efficiency_pct": NSNull(), "efficiency_tier": "high"]
        await transport.respond("/local/v2/sleep/segments", json: try json(sleep))
        model.section = .sleep; await model.refresh()
        XCTAssertTrue(model.sleepHidesScores)
        XCTAssertNil(model.sleep?.sleepDimensions?.efficiencyPct)
        await transport.respond("/local/v2/longevity", json: #"{"dimensions":[{"relative_change":null}],"health_age":null}"#)
        model.section = .longevity; await model.refresh()
        XCTAssertTrue(model.longevityHidesScores)
    }

    func testLocallySavedPreferenceImmediatelyHidesOldSnapshotUntilNewProjection() async throws {
        let transport = PerformanceTransport()
        let config = try DesktopConfig(protocolName: "oha-desktop-read-v2", origin: "http://127.0.0.1:18789", token: Fixtures.token)
        let admin = try DesktopAdminConfig(protocolName: "oha-desktop-admin-v1", origin: "http://127.0.0.1:18789", token: Fixtures.token)
        let model = WorkspaceModel(clientProvider: { DesktopClient(config: config, transport: transport) },
            adminClientProvider: { DesktopAdminClient(config: admin, transport: transport) })
        model.section = .sleep; await model.refresh()
        XCTAssertFalse(model.sleepHidesScores)
        await transport.respond("/local/v2/members/\(PerformanceTransport.owner)/preferences", json: #"{"hide_scores_mode":true}"#)
        try await model.saveMemberPreferences(MemberPreferences(hideScoresMode: true))
        XCTAssertTrue(model.hideScoresMode)
        XCTAssertTrue(model.sleepHidesScores)
        var sleep = try PerformanceTransport.object(Fixtures.sleep)
        sleep["sleep_dimensions"] = ["efficiency_pct": NSNull(), "efficiency_tier": "high"]
        await transport.respond("/local/v2/sleep/segments", json: try json(sleep))
        await model.refresh()
        XCTAssertTrue(model.sleepHidesScores)
        XCTAssertNil(model.sleep?.sleepDimensions?.efficiencyPct)
    }

    func testUnmatchedBehaviorLogsRemainReachableWithEmptyAndMixedExperiments() async throws {
        for hasExperiment in [false, true] {
            let transport = PerformanceTransport()
            let logs = (0..<47).map { index in
                ["log_id": "log-\(index)", "tag_key": index < 15 ? "linked" : "other", "local_date": "2026-12-06"]
            }
            let items = hasExperiment ? [["experiment_id": "experiment", "tag_key": "linked", "status": "archived"]] : []
            await transport.respond("/local/v2/experiments", json: try json(["items": items, "recent_logs": logs]))
            let model = try model(transport)
            model.section = .longevity; model.showExperiments(true); await model.refresh()
            var ids: [String] = []
            if let experiment = model.experiments?.items?.first { ids += model.logPage(for: experiment).items.map(\.id) }
            let totalPages = model.otherLogPage.count
            for number in 1...totalPages {
                model.setOtherLogPage(number)
                XCTAssertLessThanOrEqual(model.otherLogPage.items.count, 15)
                ids += model.otherLogPage.items.map(\.id)
            }
            XCTAssertEqual(model.otherBehaviorLogs.count, hasExperiment ? 32 : 47)
            XCTAssertEqual(ids.count, 47)
            XCTAssertEqual(Set(ids).count, 47)
        }
    }

    func testEmptyLegacyRuntimeReprobesWhenSwitchingDataTab() async throws {
        for section in [DesktopSection.daily, .sleep] {
            let transport = PerformanceTransport()
            await transport.respond("/local/v2/members", json: "{}", status: 404)
            let empty = Fixtures.status.replacingOccurrences(of: #""has_ingested_data":true"#, with: #""has_ingested_data":false"#)
            await transport.respond("/local/v2/status", json: empty)
            let model = try model(transport)
            await model.refresh()
            XCTAssertTrue(model.isEmptyWarehouse)
            XCTAssertNil(model.firstDataPollMemberId)
            await transport.respond("/local/v2/status", json: Fixtures.status)
            await transport.clear()
            model.section = section; await model.refresh()
            XCTAssertEqual(model.phase, .ready(hasIngestedData: true))
            let paths = await transport.paths()
            XCTAssertEqual(paths.prefix(2), ["/local/v2/status", "/local/v2/members"])
            if section == .daily { XCTAssertFalse(model.days.isEmpty) }
            else { XCTAssertNotNil(model.sleepForSelection) }
        }
    }

    func testDeletedSleepFilterAppliesBeforePendingResponseAndClampsPage() async throws {
        let transport = PerformanceTransport()
        var sleep = try PerformanceTransport.object(Fixtures.sleep)
        let first = try XCTUnwrap((sleep["segments"] as? [[String: Any]])?.first)
        sleep["segments"] = (0..<61).map { index in
            var row = first; row["row_cursor_id"] = "sleep-\(index)"; row["is_deleted"] = index < 51; return row
        }
        await transport.respond("/local/v2/sleep/segments", json: try json(sleep))
        let model = try model(transport)
        model.section = .sleep; model.showDeletedSleep(true); await model.refresh()
        model.setSleepDetailPage(2)
        XCTAssertEqual(model.visibleSleep.count, 61)
        await transport.pauseNext("/local/v2/sleep/segments")
        model.showDeletedSleep(false)
        XCTAssertEqual(model.visibleSleep.count, 10)
        XCTAssertTrue(model.sleepDetailPage.items.allSatisfy { !$0.isDeleted })
        XCTAssertEqual(model.sleepDetailPage.number, 1)
        XCTAssertNotNil(model.sleepForSelection)
        let pending = Task { await model.refresh() }
        await transport.waitUntilPaused()
        XCTAssertEqual(model.visibleSleep.count, 10)
        XCTAssertNotNil(model.sleepForSelection)
        await transport.release(); await pending.value
    }

    func testRecordFilterDuringFirstLoadStillPrefetchesMemoryBadge() async throws {
        let transport = PerformanceTransport()
        let model = try model(transport)
        model.section = .agentRecords
        await transport.pauseNext("/local/v2/records")
        let first = Task { await model.refresh() }
        await transport.waitUntilPaused()
        model.setRecordFilter(.morning)
        await model.refresh()
        XCTAssertEqual(model.records?.items.first?.recordKey, "morning_outlook")
        XCTAssertEqual(model.pendingMemoryProposalCount, 22)
        await transport.release(); await first.value
        let paths = await transport.paths()
        XCTAssertEqual(paths.filter { $0 == "/local/v2/memory" }.count, 1)
    }
}
