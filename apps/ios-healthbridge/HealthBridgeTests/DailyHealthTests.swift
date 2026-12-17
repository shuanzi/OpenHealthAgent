import XCTest
import HealthKit
@testable import HealthBridge

private actor DelayedDailyReader: DailyHealthReading {
    private(set) var readDates: [Date] = []
    func read(date: Date, groups: Set<HealthDataGroup>, calendar: Calendar) async throws -> DailyLocalRecords {
        readDates.append(date)
        // Intentionally simulate a provider that finishes after cancellation.
        if calendar.component(.day, from: date) == 1 { try? await Task.sleep(for: .milliseconds(120)) }
        var result = DailyLocalRecords(date: date, readAt: date)
        result.metrics = [.activity: [.init(id: "steps", title: "步数", value: Double(calendar.component(.day, from: date)), unit: "步")]]
        return result
    }
}

@MainActor
final class DailyHealthTests: XCTestCase {
    func testWrongFamilyInvitesExplainRecoveryWithoutEchoingCredentials() {
        for text in [
            #"{"protocol":"oha-family-pair-v1","kind":"invite","upload_secret":"private-test-data"}"#,
            #"{"protocol":"oha-family-pair-v2","kind":"invite","expires_at":1,"upload_secret":"private-test-data"}"#,
            #"{"protocol":"oha-family-pair-mailbox-v1","invite":{"upload_secret":"private-test-data"},"mailbox":{"mailbox_secret":"private-test-data"}}"#
        ] {
            let message = DailyAccessView.rejectionMessage(for: text)
            XCTAssertTrue(message.contains("家庭连接码"))
            XCTAssertTrue(message.contains("更新连接信息"))
            XCTAssertTrue(message.contains("生成连接二维码"))
            XCTAssertTrue(message.contains("扫描 Mac 连接或授权码"))
            XCTAssertTrue(message.contains("10 分钟"))
            XCTAssertFalse(message.contains("private-test-data"))
        }
        for text in ["private-test-data", #"{"protocol":"oha-daily-offer-v1"}"#,
                     #"{"protocol":"oha-family-pair-v1","kind":"device_response"}"#] {
            let message = DailyAccessView.rejectionMessage(for: text)
            XCTAssertFalse(message.contains("家庭连接码"))
            XCTAssertFalse(message.contains("private-test-data"))
        }
    }

    func testUnpinnedSelectionFollowsMidnightButHistoricalDateStaysSelected() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let first = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 15)))
        let second = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: first))
        let third = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: second))
        var selection = DailyDateSelection()
        XCTAssertEqual(selection.date(now: first, calendar: calendar), first)
        XCTAssertEqual(selection.date(now: second, calendar: calendar), second)
        selection.choose(first, now: second, calendar: calendar)
        XCTAssertEqual(selection.date(now: third, calendar: calendar), first)
        selection.choose(second, now: second, calendar: calendar)
        XCTAssertEqual(selection.date(now: third, calendar: calendar), third)
    }

    func testAdvicePrefersEveningThenMatchedTrainingThenMorningBeforeBedtime() {
        let id = UUID().uuidString
        let event = DailyEvent(id: id, date: Date(), title: "跑步", detail: "", group: .activity)
        let morning = DailyBrief(slot: "morning_outlook", title: "晨报", summary: "", archived_at: 1)
        let evening = DailyBrief(slot: "evening_review", title: "晚报", summary: "", archived_at: 2)
        func day(_ briefs: [DailyBrief]) -> DailyAnalysisDay {
            .init(local_date: "2026-12-15", generated_at: 2, input_as_of: 1, readiness: nil,
                  sleep: .init(efficiency: nil, debt_hours: nil, regularity: nil, interruptions: nil, bedtime: "22:00"),
                  trends: [], workouts: [.init(external_uuid: id.lowercased(), zones: nil, load: 2, acwr: nil)],
                  week: nil, briefs: briefs)
        }
        guard case .brief(let latest) = day([evening, morning]).advice(events: [event]),
              case .workout(let workout) = day([morning]).advice(events: [event]),
              case .brief(let early) = day([morning]).advice(events: []),
              case .bedtime(let time) = day([]).advice(events: []) else { return XCTFail("建议顺序或训练关联错误") }
        XCTAssertEqual(latest.slot, evening.slot)
        XCTAssertEqual(workout, id)
        XCTAssertEqual(early.slot, morning.slot)
        XCTAssertEqual(time, "22:00")
    }

    func testDayBoundaryUsesCalendarDuringDaylightSaving() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let date = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 8)))
        let interval = DailyHealthDates.interval(for: date, calendar: calendar)
        XCTAssertEqual(interval.duration, 23 * 3600)
        XCTAssertEqual(DailyHealthDates.key(date, calendar: calendar), "2026-03-08")
        XCTAssertEqual(calendar.component(.day, from: interval.end), 9)
    }

    func testISODateUsesGregorianYearWithNonGregorianDeviceCalendar() throws {
        var calendar = Calendar(identifier: .buddhist)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Bangkok"))
        let instant = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-15T10:00:00Z"))
        XCTAssertEqual(DailyHealthDates.key(instant, calendar: calendar), "2026-12-15")
        XCTAssertFalse(DailyHealthDates.display(instant, format: "M月d日 EEEE").contains("Tuesday"))
    }

    func testSleepIntervalsMergeOverlappingSourcesWithoutDoubleCounting() {
        let base = Date(timeIntervalSince1970: 1000)
        let intervals = [DateInterval(start: base, duration: 3600),
                         DateInterval(start: base.addingTimeInterval(1800), duration: 3600),
                         DateInterval(start: base.addingTimeInterval(7200), duration: 1800)]
        XCTAssertEqual(DailyHealthDates.mergedSeconds(intervals), 7200)
        XCTAssertEqual(DailyHealthDates.mergedSeconds([]), 0)
        XCTAssertTrue(DailyHealthKitReader.isAsleep(HKCategoryValueSleepAnalysis.asleepCore.rawValue))
        XCTAssertFalse(DailyHealthKitReader.isAsleep(HKCategoryValueSleepAnalysis.inBed.rawValue))
        XCTAssertFalse(DailyHealthKitReader.isAsleep(HKCategoryValueSleepAnalysis.awake.rawValue))
    }

    func testSyntheticSourceOnlyReturnsSelectedGroupsAndPreservesMissingValues() async throws {
        let source = SyntheticDailyHealthReader()
        let value = try await source.read(date: Date(), groups: [.body], calendar: .current)
        XCTAssertTrue(value.isSynthetic)
        XCTAssertEqual(Set(value.metrics.keys), [.body])
        XCTAssertNil(value.metrics[.body]?.first?.value)
        XCTAssertTrue(value.events.isEmpty)
        XCTAssertTrue(value.sleepStages.isEmpty)
    }

    func testCancelledDateDoesNotOverwriteNewDate() async throws {
        let model = AppModel.uiTest(stateName: "daily-waiting")
        model.dailyReader = DelayedDailyReader()
        let calendar = Calendar.current
        let first = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 1)))
        let second = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 2)))
        let viewModel = DailyViewModel()
        viewModel.load(model: model, date: first, hideScores: false, network: false)
        try await Task.sleep(for: .milliseconds(20))
        viewModel.load(model: model, date: second, hideScores: false, network: false)
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(viewModel.local?.date, second)
        XCTAssertEqual(viewModel.local?.metrics[.activity]?.first?.value, 2)
        viewModel.conceal()
        XCTAssertNil(viewModel.local)
        XCTAssertNil(viewModel.remote.projection)
    }

    func testChangingDateDoesNotStartSyncOrModifyBackfill() async throws {
        let model = AppModel.uiTest(stateName: "daily-ready")
        let initial = model.syncState
        let cutoff = model.historicalSyncCutoff
        let snapshot = try await model.readDailyLocal(date: Date())
        XCTAssertTrue(snapshot.isSynthetic)
        XCTAssertEqual(model.syncState.localPendingCount, initial.localPendingCount)
        XCTAssertEqual(model.syncState.relayCommittedCount, initial.relayCommittedCount)
        XCTAssertFalse(model.syncState.isSyncing)
        XCTAssertEqual(model.historicalSyncCutoff, cutoff)
    }

    func testTurningOffCoreGroupAndHidingScoresRemovesCompositeResults() async throws {
        let model = AppModel.uiTest(stateName: "daily-ready")
        let date = DailyHealthDates.key(Date())
        let visible = await model.readDailyRemote(date: date, hideScores: false, refresh: false)
        XCTAssertNotNil(visible.day(date)?.readiness?.score)
        let hidden = await model.readDailyRemote(date: date, hideScores: true, refresh: false)
        XCTAssertNil(hidden.day(date)?.readiness?.score)
        XCTAssertTrue(hidden.day(date)?.readiness?.factors.isEmpty == true)
        XCTAssertTrue(hidden.day(date)?.readiness?.series.isEmpty == true)
        XCTAssertTrue(hidden.day(date)?.briefs.isEmpty == true)
        XCTAssertTrue(model.updateSelection([.activity, .sleep, .body]))
        let narrowed = await model.readDailyRemote(date: date, hideScores: false, refresh: false)
        XCTAssertNil(narrowed.day(date)?.readiness)
        XCTAssertTrue(narrowed.day(date)?.trends.isEmpty == true)
    }
}
