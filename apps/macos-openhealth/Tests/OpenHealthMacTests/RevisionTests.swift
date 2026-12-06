import XCTest
@testable import OpenHealthMacCore

@MainActor final class RevisionStateTests: XCTestCase {
    private func makeModel(_ transport: any DesktopTransport) throws -> WorkspaceModel {
        let config = try DesktopConfig(protocolName: "oha-desktop-read-v2", origin: "http://127.0.0.1:18789", token: Fixtures.token)
        return WorkspaceModel(clientProvider: { DesktopClient(config: config, transport: transport) })
    }

    func testReadablePausedProcessorKeepsAllSixDataModulesAvailable() async throws {
        let status = Fixtures.status.replacingOccurrences(of: "\"idle\"", with: "\"paused_key\"")
        let transport = FixtureTransport(responses: [
            "/local/v2/status": status, "/local/v2/overview": Fixtures.overview, "/local/v2/days": Fixtures.days,
            "/local/v2/metrics/catalog": Fixtures.catalog, "/local/v2/metrics/steps/trend": Fixtures.trend,
            "/local/v2/metrics/steps/samples": Fixtures.samples, "/local/v2/sleep/segments": Fixtures.sleep,
            "/local/v2/workouts": Fixtures.workouts, "/local/v2/sync/pipeline": Fixtures.pipeline,
            "/local/v2/audit/events": Fixtures.audit
        ])
        let model = try makeModel(transport)
        for section in DesktopSection.allCases {
            model.section = section
            await model.refresh()
            XCTAssertEqual(model.phase, .ready(hasIngestedData: true))
            XCTAssertNil(model.error)
            XCTAssertEqual(model.processorRestrictionNotice, "后台处理暂受限（paused_key），当前仍可浏览已入库数据")
        }
        XCTAssertNotNil(model.overview)
        XCTAssertFalse(model.days.isEmpty)
        XCTAssertNotNil(model.samples)
        XCTAssertNotNil(model.sleep)
        XCTAssertNotNil(model.workouts)
        XCTAssertNotNil(model.pipeline)
        let paths = await transport.requests.compactMap { $0.url?.path }
        XCTAssertEqual(Set(paths.filter { $0 != "/local/v2/members" && $0 != "/local/v2/longevity" }).count, 10)
    }

    func testDataEndpoint503PausedKeyStillShowsGlobalRecoveryCard() async throws {
        for processor in ["idle", "paused_key"] {
            let status = Fixtures.status.replacingOccurrences(of: "\"idle\"", with: "\"\(processor)\"")
            let transport = FixtureTransport(responses: ["/local/v2/status": status, "/local/v2/overview": #"{"error":"paused_key"}"#],
                                             statusCodesByPath: ["/local/v2/overview": 503])
            let model = try makeModel(transport)
            await model.refresh()
            XCTAssertEqual(model.phase, .pausedKey)
            XCTAssertEqual(model.error, .pausedKey)
            XCTAssertNil(model.processorRestrictionNotice)
            XCTAssertNil(model.overview)
            let requests = await transport.requests
            XCTAssertEqual(requests.compactMap { $0.url?.path }, ["/local/v2/status", "/local/v2/members", "/local/v2/overview"])
        }
    }

    func testInitialOverviewAndSleepOmitDateAndDisplayLatestServerDays() async throws {
        let overview = Fixtures.overview.replacingOccurrences(of: "2026-11-29", with: "2019-05-04")
        let sleep = Fixtures.sleep.replacingOccurrences(of: "2026-11-29", with: "2018-02-10")
            .replacingOccurrences(of: "2026-11-28", with: "2018-02-09")
        let transport = FixtureTransport(responses: ["/local/v2/status": Fixtures.status, "/local/v2/overview": overview,
                                                     "/local/v2/sleep/segments": sleep])
        let model = try makeModel(transport)
        await model.refresh()
        XCTAssertNil(model.overviewSelectedDate)
        XCTAssertEqual(model.overview?.localDate, "2019-05-04")
        model.section = .sleep
        await model.refresh()
        XCTAssertNil(model.selectedSleepDate)
        XCTAssertEqual(model.displayedSleepDate, "2018-02-10")
        let requests = await transport.requests.filter {
            $0.url?.path == "/local/v2/overview" || $0.url?.path == "/local/v2/sleep/segments"
        }
        XCTAssertEqual(requests.count, 2)
        for request in requests {
            let names = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.map(\.name) ?? []
            XCTAssertFalse(names.contains("date"))
            XCTAssertFalse(names.contains("from"))
            XCTAssertFalse(names.contains("to"))
        }
    }

    func testExplicitSleepDateBeyond365DaysDoesNotChangeOverviewOrRange() async throws {
        let overview = Fixtures.overview.replacingOccurrences(of: "2026-11-29", with: "2024-06-01")
        let sleep = Fixtures.sleep.replacingOccurrences(of: "2026-11-29", with: "2010-02-03")
            .replacingOccurrences(of: "2026-11-28", with: "2010-02-02")
        let transport = FixtureTransport(responses: ["/local/v2/status": Fixtures.status, "/local/v2/overview": overview,
                                                     "/local/v2/sleep/segments": sleep])
        let model = try makeModel(transport)
        model.setRangeEndDate("2026-11-29")
        XCTAssertTrue(model.setOverviewDate("2024-06-01"))
        XCTAssertTrue(model.setSleepDate("2010-02-03"))
        model.section = .sleep
        await model.refresh()
        XCTAssertEqual(model.overviewSelectedDate, "2024-06-01")
        XCTAssertEqual(model.rangeEndDate, "2026-11-29")
        XCTAssertEqual(model.displayedSleepDate, "2010-02-03")
        model.section = .overview
        await model.refresh()
        var requests = await transport.requests
        let sleepRequest = try XCTUnwrap(requests.first { $0.url?.path == "/local/v2/sleep/segments" })
        let overviewRequest = try XCTUnwrap(requests.first { $0.url?.path == "/local/v2/overview" })
        XCTAssertEqual(queryDate(sleepRequest), "2010-02-03")
        XCTAssertEqual(queryDate(overviewRequest), "2024-06-01")
        XCTAssertTrue(model.setSleepDate(nil))
        model.section = .sleep
        await model.refresh()
        requests = await transport.requests
        XCTAssertNil(queryDate(try XCTUnwrap(requests.last)))
        XCTAssertEqual(model.overviewSelectedDate, "2024-06-01")
    }

    func testInvalidSleepDateDoesNotRefreshAndLeapDayIsValidated() async throws {
        let transport = FixtureTransport()
        let model = try makeModel(transport)
        let revision = model.revision
        for value in ["2026-02-30", "2023-02-29", "2026-2-03", "0000-01-01", "not-a-date", "2026-01-01&token=synthetic"] {
            XCTAssertFalse(model.setSleepDate(value), value)
            XCTAssertNil(model.selectedSleepDate)
            XCTAssertEqual(model.revision, revision)
        }
        XCTAssertTrue(model.setSleepDate("2024-02-29"))
        XCTAssertEqual(model.selectedSleepDate, "2024-02-29")
        let requests = await transport.requests
        XCTAssertTrue(requests.isEmpty)
    }

    private func queryDate(_ request: URLRequest) -> String? {
        URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "date" }?.value
    }
}

final class SleepAccessibilityTests: XCTestCase {
    private func segment(_ id: String, stage: SleepStage, start: String = "2026-11-28T23:00:00Z",
                         end: String = "2026-11-29T00:30:00Z", duration: Double = 90, deleted: Bool = false) -> SleepSegmentRow {
        SleepSegmentRow(rowCursorId: id, stage: stage, startTimeLocal: start, endTimeLocal: end, startTimeUtc: start,
                        endTimeUtc: end, durationMinutes: duration, attributedLocalDate: "2026-11-29",
                        sourceName: "Synthetic Watch", isDeleted: deleted)
    }
    private func response(state: MetricState = .positive, total: Double?, stages: StageMinutes, segments: [SleepSegmentRow]) -> SleepResponse {
        SleepResponse(attributedLocalDate: "2026-11-29", availableDates: ["2026-11-29"], attributionRuleNote: "合成测试",
                      summary: SleepSummary(state: state, asleepTotalMinutes: total, inBedMinutes: stages.inBed,
                                            awakeMinutes: stages.awake, stageMinutes: stages), segments: segments, sleepDimensions: nil,
                      hideScoresMode: nil)
    }

    func testAsleepOnlyDoesNotAnnounceUnrecordedDeepAndREMAsZero() {
        let sleep = response(total: 60, stages: StageMinutes(awake: nil, rem: nil, core: nil, deep: nil, asleep: 60, inBed: nil, unknown: nil),
                             segments: [segment("synthetic-1", stage: .asleep, duration: 60)])
        let summary = SleepAccessibilitySummary.text(for: sleep)
        XCTAssertTrue(summary.contains("睡眠中（未细分）：60 分钟"))
        XCTAssertTrue(summary.contains("快速眼动：未记录，暂无数据"))
        XCTAssertTrue(summary.contains("深睡：未记录，暂无数据"))
        XCTAssertFalse(summary.contains("深睡：0"))
        XCTAssertFalse(summary.contains("实测为 0"))
    }

    func testOverlappingSegmentsUseServerMergedStageMinutes() {
        let sleep = response(total: 120, stages: StageMinutes(awake: nil, rem: nil, core: nil, deep: 120, asleep: nil, inBed: nil, unknown: nil),
                             segments: [segment("synthetic-1", stage: .deep),
                                        segment("synthetic-2", stage: .deep, start: "2026-11-28T23:30:00Z", end: "2026-11-29T01:00:00Z")])
        let summary = SleepAccessibilitySummary.text(for: sleep)
        XCTAssertTrue(summary.contains("深睡：120 分钟"))
        XCTAssertFalse(summary.contains("180 分钟"))
        XCTAssertTrue(summary.contains("共 2 条有效分段记录"))
    }

    func testActualZeroAndUnrecordedStagesRemainDistinct() {
        let sleep = response(state: .naturalZero, total: 0,
                             stages: StageMinutes(awake: 30, rem: nil, core: 0, deep: nil, asleep: nil, inBed: nil, unknown: nil),
                             segments: [segment("synthetic-1", stage: .awake, duration: 30)])
        let summary = SleepAccessibilitySummary.text(for: sleep)
        XCTAssertTrue(summary.contains("实际睡眠：0 分钟，实测为 0"))
        XCTAssertTrue(summary.contains("清醒：30 分钟"))
        XCTAssertTrue(summary.contains("核心睡眠：0 分钟，实测为 0"))
        XCTAssertTrue(summary.contains("深睡：未记录，暂无数据"))
    }

    func testMissingSummaryOrDeletedOnlySegmentsDoNotAnnounceZero() {
        let stages = StageMinutes(awake: 0, rem: nil, core: nil, deep: 0, asleep: nil, inBed: nil, unknown: nil)
        let missing = response(state: .missing, total: nil, stages: stages, segments: [])
        let deletedOnly = response(total: 0, stages: stages, segments: [segment("synthetic-deleted", stage: .deep, deleted: true)])
        for sleep in [missing, deletedOnly] {
            let summary = SleepAccessibilitySummary.text(for: sleep)
            XCTAssertTrue(summary.contains("深睡：未记录，暂无数据"))
            XCTAssertFalse(summary.contains("实测为 0"))
        }
    }

    func testRecordedUnknownStageSurvivesMissingAsleepTotal() {
        let sleep = response(state: .missing, total: nil,
                             stages: StageMinutes(awake: nil, rem: nil, core: nil, deep: nil, asleep: nil, inBed: nil, unknown: 30),
                             segments: [segment("synthetic-unknown", stage: .unknown, duration: 30)])
        let summary = SleepAccessibilitySummary.text(for: sleep)
        XCTAssertTrue(summary.contains("实际睡眠：未记录，暂无数据"))
        XCTAssertTrue(summary.contains("未知：30 分钟"))
        XCTAssertFalse(summary.contains("实测为 0"))
    }
}
