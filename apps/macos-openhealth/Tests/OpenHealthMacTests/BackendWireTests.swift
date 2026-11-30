import XCTest
@testable import OpenHealthMacCore

/// Unedited SQLCipher synthetic response snapshot supplied by the backend worker.
/// Source: docs/evidence/pd_s2a_backend_wire_samples.json (integration snapshot, not personal data).
final class BackendWireTests: XCTestCase {
    private func fixture<T: Decodable>(_ key: String, as type: T.Type) throws -> T {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "backend-wire-v2", withExtension: "json"))
        let objects = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return try WireJSON.decode(type, from: JSONSerialization.data(withJSONObject: XCTUnwrap(objects[key])))
    }
    func testAllTenBackendEndpoints() throws {
        XCTAssertTrue(try fixture("status", as: SystemStatusModel.self).databaseReady)
        XCTAssertNotNil(try fixture("overview", as: OverviewResponse.self).brief)
        XCTAssertFalse(try fixture("days", as: KeysetPage<DailySummaryRow>.self).items.isEmpty)
        XCTAssertEqual(try fixture("catalog", as: MetricCatalogResponse.self).items.count, 13)
        XCTAssertFalse(try fixture("trend", as: MetricTrendResponse.self).points.isEmpty)
        XCTAssertFalse(try fixture("samples", as: MetricSamplesResponse.self).items.isEmpty)
        XCTAssertEqual(Set(try fixture("sleep", as: SleepResponse.self).segments.map(\.stage)), Set(SleepStage.allCases))
        XCTAssertFalse(try fixture("workouts", as: WorkoutsResponse.self).items.isEmpty)
        XCTAssertFalse(try fixture("pipeline", as: SyncPipelineResponse.self).cloudModel.enabled)
        XCTAssertFalse(try fixture("audit", as: KeysetPage<AuditEventRow>.self).items.isEmpty)
    }
    func testBackendEmptyOverviewAndSleepStayMissing() throws {
        let overview = try fixture("empty_overview", as: OverviewResponse.self)
        XCTAssertNil(overview.localDate)
        XCTAssertNil(overview.brief)
        XCTAssertEqual(overview.kpis.steps.metric, .missing)
        XCTAssertEqual(overview.kpis.workouts.metric, .missing)
        let sleep = try fixture("empty_sleep", as: SleepResponse.self)
        XCTAssertNil(sleep.attributedLocalDate)
        XCTAssertEqual(sleep.summary.state.classify(sleep.summary.asleepTotalMinutes), .missing)
        XCTAssertTrue(sleep.segments.isEmpty)
    }
    func testBackendDeletedNullSampleAndMissingTimezone() throws {
        let samples = try fixture("nullable_samples", as: MetricSamplesResponse.self)
        XCTAssertTrue(samples.items[0].isDeleted)
        XCTAssertNil(samples.items[0].value)
        XCTAssertEqual(TriStateMetricValue(samples.items[0].value), .missing)
        let nullable = Fixtures.samples.replacingOccurrences(of: "\"+08:00\"", with: "null")
        let unknownOffset = try WireJSON.decode(MetricSamplesResponse.self, from: Fixtures.data(nullable))
        XCTAssertNil(unknownOffset.items[0].timezoneOffset)
    }
    func testBackendWorkoutNullDurationAndUnknownOriginalTimezone() throws {
        let workouts = try fixture("nullable_workouts", as: WorkoutsResponse.self)
        XCTAssertNil(workouts.items[0].durationSec)
        XCTAssertNil(workouts.items[0].timezoneOffset)
        XCTAssertTrue(workouts.items[0].startTimeLocal.hasSuffix("+00:00"))
        XCTAssertEqual(TriStateMetricValue(workouts.items[0].durationSec), .missing)
    }
    func testBackendPausedStatusIsNotEmptyReadyWarehouse() throws {
        let status = try fixture("paused_status", as: SystemStatusModel.self)
        XCTAssertEqual(status.processorStatus, .pausedKey)
        XCTAssertFalse(status.databaseReady)
        XCTAssertFalse(status.hasIngestedData)
    }
    func testBackendStandHoursAlreadyNormalized() throws {
        let catalog = try fixture("catalog", as: MetricCatalogResponse.self)
        let stand = try XCTUnwrap(catalog.items.first { $0.metricType == .standHours })
        XCTAssertEqual(stand.normalizedUnit, "h")
        XCTAssertEqual(stand.rawUnit, "min")
        XCTAssertTrue(stand.rawUnitNote?.contains("60") == true)
    }
}
