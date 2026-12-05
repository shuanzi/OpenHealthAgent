import XCTest
@testable import OpenHealthMacCore

final class InsightsTests: XCTestCase {
    func testNavigationMatchesAllNineCommandShortcuts() {
        let sections = DesktopSection.allCases
        XCTAssertEqual(sections, [.overview, .longevity, .daily, .metrics, .sleep, .workouts, .agentRecords, .syncAudit, .familyControl])
        XCTAssertEqual(sections.map(\.shortcut), (1...9).map(String.init))
        XCTAssertEqual(sections.map(\.rawValue), ["概览", "长寿与实验", "每日趋势", "指标探索", "睡眠分期", "体能训练", "Agent 协作", "同步与审计", "家庭与管控"])
    }

    func testReadinessHonorsHideScoresAndPreservesMeasuredZero() throws {
        let readiness = try WireJSON.decode(DailyReadinessPayload.self, from: Data(#"""
            {"status":"ready","readiness_score":0,"overall_baseline_tier":"notably_off","hide_scores_mode":false}
            """#.utf8))
        XCTAssertEqual(readiness.visibleScore(hideScores: false), 0)
        XCTAssertNil(readiness.visibleScore(hideScores: true))
        XCTAssertEqual(readiness.headline, "显著偏离")
        let hidden = try WireJSON.decode(DailyReadinessPayload.self, from: Data(#"""
            {"status":"ready","readiness_score":0,"hide_scores_mode":true,"overall_baseline_tier":"typical"}
            """#.utf8))
        XCTAssertNil(hidden.visibleScore(hideScores: false))
        XCTAssertEqual(hidden.headline, "基线内")
    }

    func testCalibrationRequiresTwoObservedFactorsAndMissingStaysMissing() throws {
        let readiness = try WireJSON.decode(DailyReadinessPayload.self, from: Data(#"""
            {"status":"calibrating","readiness_score":null,"coverage":{"min_required_factors":2},
             "factors":[{"value":null,"baseline_observed_days":20},{"value":0,"baseline_observed_days":5},
                        {"value":33,"baseline_observed_days":4}]}
            """#.utf8))
        XCTAssertNil(readiness.visibleScore(hideScores: false))
        XCTAssertEqual(readiness.calibrationNightsRemaining, 3)
        XCTAssertEqual(readiness.headline, "基线校准中 · 还需 3 晚")
        let missing = try WireJSON.decode(DailyReadinessPayload.self, from: Data(#"{"status":"insufficient_data"}"#.utf8))
        XCTAssertNil(missing.calibrationNightsRemaining)
        XCTAssertNil(missing.visibleScore(hideScores: false))
        XCTAssertEqual(missing.headline, "昨夜数据不足")
    }

    func testLongevityTeaserShowsElderMobilityOnlyWhenServerIncludesIt() throws {
        let cases: [(String, Bool?, String?)] = [
            (#"{"elder_mobility_included":true}"#, true, "含长辈步行稳定性与步速"),
            (#"{"elder_mobility_included":false}"#, false, nil),
            (#"{"elder_mobility_included":null}"#, nil, nil),
            (#"{"status":"ready"}"#, nil, nil),
        ]
        for (json, included, caption) in cases {
            let teaser = try WireJSON.decode(LongevityTeaser.self, from: Data(json.utf8))
            XCTAssertEqual(teaser.elderMobilityIncluded, included)
            XCTAssertEqual(teaser.elderMobilityCaption, caption)
        }
    }

    func testLegacyEndpointsOmitOptionalParametersAndNewRoutesAreMemberScoped() throws {
        let config = try DesktopConfig(protocolName: "oha-desktop-read-v2", origin: "http://127.0.0.1:18789", token: Fixtures.token)
        let client = DesktopClient(config: config, transport: FixtureTransport())
        let member = "00000000-0000-0000-0000-000000000001"
        func query(_ request: URLRequest, _ key: String) -> String? {
            let items = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems }
            return items?.first(where: { $0.name == key })?.value
        }
        XCTAssertNil(try client.request(for: .catalog).url?.query)
        let catalog = try client.request(for: .catalog, query: DesktopQuery(includeOptional: true))
        XCTAssertEqual(query(catalog, "include_optional"), "true")
        let trend = try client.request(for: .trend(.nightHrvMs), query: DesktopQuery(includeBaseline: true))
        XCTAssertEqual(query(trend, "include_baseline"), "true")
        let memory = try client.request(for: .memory, query: DesktopQuery(memberId: member, includeExpired: true))
        XCTAssertEqual(query(memory, "member_id"), member)
        XCTAssertEqual(query(memory, "include_expired"), "true")
    }
}

extension InsightsTests {
    @MainActor func testLiveOverviewUsesOnlyMorningAndEveningBriefsForItsDate() async throws {
        let backend = try InsightsBackendFixture()
        try await backend.connect()
        let reader = try XCTUnwrap(backend.reader)
        let latest = try await reader.fetch(OverviewResponse.self, .overview, query: DesktopQuery(memberId: backend.owner))
        XCTAssertEqual(latest.localDate, "2026-12-04")
        XCTAssertEqual(latest.latestAgentBrief?.localDate, latest.localDate)
        XCTAssertEqual(latest.latestAgentBrief?.latest?.recordKey, "evening_review")
        XCTAssertEqual(latest.latestAgentBrief?.morningOutlook?.recordKey, "morning_outlook")
        XCTAssertEqual(latest.latestAgentBrief?.eveningReview?.recordKey, "evening_review")

        let earlier = try await reader.fetch(OverviewResponse.self, .overview,
            query: DesktopQuery(date: "2026-12-02", memberId: backend.owner))
        XCTAssertEqual(earlier.latestAgentBrief?.localDate, earlier.localDate)
        XCTAssertEqual(earlier.latestAgentBrief?.latest?.summaryMarkdown, "旧日晨间正文")
        XCTAssertNil(earlier.latestAgentBrief?.eveningReview)

        for date in ["2026-12-03", "2026-12-05"] {
            let overview = try await reader.fetch(OverviewResponse.self, .overview,
                query: DesktopQuery(date: date, memberId: backend.owner))
            XCTAssertEqual(overview.localDate, date)
            XCTAssertNil(overview.latestAgentBrief)
        }
    }

    @MainActor func testNightHRVWorkspaceFetchesDerivedTrendWithoutRawSampleRoute() async throws {
        var catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: Fixtures.data(Fixtures.catalog)) as? [String: Any])
        var items = try XCTUnwrap(catalog["items"] as? [[String: Any]])
        var nightHRV = try XCTUnwrap(items.first { $0["metric_type"] as? String == "hrv_ms" })
        nightHRV["metric_type"] = "night_hrv_ms"
        nightHRV["display_name"] = "夜间心率变异性"
        items.append(nightHRV)
        catalog["items"] = items
        let expanded = try JSONSerialization.data(withJSONObject: catalog)
        let transport = FixtureTransport(responses: [
            "/local/v2/status": Fixtures.status,
            "/local/v2/metrics/catalog": String(decoding: expanded, as: UTF8.self),
            "/local/v2/metrics/night_hrv_ms/trend": Fixtures.trend.replacingOccurrences(of: #""metric_type":"stand_hours""#,
                                                                                       with: #""metric_type":"night_hrv_ms""#)
        ])
        let config = try DesktopConfig(protocolName: "oha-desktop-read-v2", origin: "http://127.0.0.1:18789", token: Fixtures.token)
        let model = WorkspaceModel(clientProvider: { DesktopClient(config: config, transport: transport) })
        model.section = .metrics
        model.selectMetric(.nightHrvMs)
        await model.refresh()
        XCTAssertNil(model.error)
        XCTAssertEqual(model.trendForQuery?.metricType, .nightHrvMs)
        XCTAssertNil(model.samplesForQuery)
        let paths = await transport.requests.compactMap { $0.url?.path }
        XCTAssertTrue(paths.contains("/local/v2/metrics/night_hrv_ms/trend"))
        XCTAssertFalse(paths.contains { $0.hasSuffix("/samples") })
    }
}
