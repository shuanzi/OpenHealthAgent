import XCTest
@testable import OpenHealthMacCore

final class WireTests: XCTestCase {
    func testTriStateNeverConflatesMissingWithZero() {
        XCTAssertEqual(TriStateMetricValue<Double>(nil), .missing)
        XCTAssertEqual(TriStateMetricValue(0.0), .naturalZero(0))
        XCTAssertEqual(TriStateMetricValue(42.0), .positive(42))
        XCTAssertEqual(MetricState.missing.classify(0), .missing)
    }
    func testStatusWireAndIdle() throws {
        let value = try WireJSON.decode(SystemStatusModel.self, from: Fixtures.data(Fixtures.status))
        XCTAssertEqual(value.processorStatus, .idle)
        XCTAssertTrue(value.hasIngestedData)
        XCTAssertNil(value.signingProfiles[0].expiresAt)
    }
    func testOverviewWireTriStateAndBrief() throws {
        let value = try WireJSON.decode(OverviewResponse.self, from: Fixtures.data(Fixtures.overview))
        XCTAssertEqual(value.kpis.steps.metric, .naturalZero(0))
        XCTAssertEqual(value.kpis.sleepHours.metric, .missing)
        XCTAssertEqual(value.kpis.heartRate.metric, .positive(58))
        XCTAssertEqual(value.recentSync.a2ReceiptsPosted, 1)
        XCTAssertEqual(value.brief?.provenance, "local_deterministic")
    }
    func testDaysWireRetainsNullZeroAndPositive() throws {
        let value = try WireJSON.decode(KeysetPage<DailySummaryRow>.self, from: Fixtures.data(Fixtures.days))
        XCTAssertEqual(value.items[0].value(for: .steps), .naturalZero(0))
        XCTAssertEqual(value.items[0].value(for: .sleep), .missing)
        XCTAssertEqual(value.items[0].value(for: .heart), .positive(58))
        XCTAssertTrue(value.hasMore)
    }
    func testAllThirteenCatalogEntriesAndStandHoursUnit() throws {
        let value = try WireJSON.decode(MetricCatalogResponse.self, from: Fixtures.data(Fixtures.catalog))
        XCTAssertEqual(Set(value.items.map(\.metricType)), Set(HealthMetricType.allCases.filter { !$0.isOptional }))
        let stand = try XCTUnwrap(value.items.first { $0.metricType == .standHours })
        XCTAssertEqual(stand.rawUnit, "min")
        XCTAssertEqual(stand.normalizedUnit, "h")
        XCTAssertEqual(stand.latestValue, 2) // Already normalized by server: never divide again.
        XCTAssertEqual(stand.unitExplanation, "统一按小时展示，兼容以分钟或小时记录的数据。")
    }
    func testTrendWireBreaksLineAtMissingAndCalendarGap() throws {
        let value = try WireJSON.decode(MetricTrendResponse.self, from: Fixtures.data(Fixtures.trend))
        let points = ChartSeries.points(from: value.points)
        XCTAssertNotEqual(points[0].lineSegment, points[2].lineSegment)
        XCTAssertTrue(points[1].metric.isMissing)
        XCTAssertTrue(points[2].metric.isZero)
        let sparse = ChartSeries.points(from: value.points.filter { $0.state != .missing })
        XCTAssertEqual(sparse.count, 2)
        XCTAssertNotEqual(sparse[0].lineSegment, sparse[1].lineSegment)
    }
    func testDailyChartDoesNotInventSampleCounts() throws {
        let days = try WireJSON.decode(KeysetPage<DailySummaryRow>.self, from: Fixtures.data(Fixtures.days))
        let summary = ChartSeries.summary(ChartSeries.points(from: days.items, metric: .steps))
        XCTAssertTrue(summary.contains("样本数量未提供"))
        XCTAssertFalse(summary.contains("0 条样本"))
    }
    func testSamplesWireAndTombstones() throws {
        let value = try WireJSON.decode(MetricSamplesResponse.self, from: Fixtures.data(Fixtures.samples))
        XCTAssertEqual(value.items.count, 2)
        XCTAssertEqual(value.items.filter { !$0.isDeleted }.count, 1)
        XCTAssertNil(value.items[1].sourceName)
    }
    func testSleepWireSevenStagesAndUTC() throws {
        let value = try WireJSON.decode(SleepResponse.self, from: Fixtures.data(Fixtures.sleep))
        XCTAssertEqual(SleepStage.allCases.count, 7)
        XCTAssertEqual(value.summary.stageMinutes.value(.awake), 0)
        XCTAssertNil(value.summary.stageMinutes.value(.unknown))
        XCTAssertEqual(value.segments[0].startTimeUtc, "2026-11-28T15:30:00Z")
    }
    func testWorkoutsWireMissingDistance() throws {
        let value = try WireJSON.decode(WorkoutsResponse.self, from: Fixtures.data(Fixtures.workouts))
        XCTAssertNil(value.items[0].distanceM)
        XCTAssertEqual(value.availableTypes, ["running"])
    }
    func testPipelineWireA2IsIntermediate() throws {
        let value = try WireJSON.decode(SyncPipelineResponse.self, from: Fixtures.data(Fixtures.pipeline))
        XCTAssertEqual(value.counts.a2ReceiptsPosted, 1)
        XCTAssertTrue(value.a2Disclaimer.contains("不代表手机已取回"))
        XCTAssertFalse(value.cloudModel.enabled)
        XCTAssertEqual(value.items[0].jobLabel, "已完成")
    }
    func testAuditWire() throws {
        let value = try WireJSON.decode(KeysetPage<AuditEventRow>.self, from: Fixtures.data(Fixtures.audit))
        XCTAssertEqual(value.items[0].resourceType, "status")
    }
}
