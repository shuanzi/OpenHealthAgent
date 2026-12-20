import XCTest
import HealthKit
@testable import HealthBridge

private actor DelayedDailyReader: DailyHealthReading {
    private(set) var readDates: [Date] = []
    private let onRead: (@MainActor @Sendable () -> Void)?

    init(onRead: (@MainActor @Sendable () -> Void)? = nil) { self.onRead = onRead }

    func read(date: Date, groups: Set<HealthDataGroup>, calendar: Calendar) async throws -> DailyLocalRecords {
        readDates.append(date)
        await onRead?()
        // Intentionally simulate a provider that finishes after cancellation.
        if calendar.component(.day, from: date) == 1 { try? await Task.sleep(for: .milliseconds(120)) }
        var result = DailyLocalRecords(date: date, readAt: Date())
        result.metrics = [.activity: [.init(id: "steps", title: "步数", value: Double(calendar.component(.day, from: date)), unit: "步")]]
        return result
    }
}

@MainActor
final class DailyHealthTests: XCTestCase {
    func testSwitchingDatesNeverPublishesAnEmptyReadinessBetweenTwoReadyDays() async throws {
        let model = AppModel.uiTest(stateName: "daily-ready")
        let page = DailyViewModel()
        let today = Calendar.current.startOfDay(for: Date())
        let yesterday = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -1, to: today))
        await page.load(model: model, date: today, hideScores: false, network: false).value
        for date in [yesterday, today, yesterday] {
            let previous = try XCTUnwrap(page.local?.date)
            let request = page.load(model: model, date: date, hideScores: false, network: false)
            XCTAssertEqual(page.displayedDate, previous)
            XCTAssertNotNil(page.remote.day(DailyHealthDates.key(previous))?.readiness)
            XCTAssertEqual(page.local?.date, previous)
            await request.value
            XCTAssertEqual(page.displayedDate, date)
            XCTAssertNotNil(page.remote.day(DailyHealthDates.key(date))?.readiness)
            XCTAssertEqual(page.local?.date, date)
        }
        page.conceal()
    }

    func testDateSwitchCancellationConcealmentAndScopeChangesDiscardPendingDay() async throws {
        let model = AppModel.uiTest(stateName: "daily-ready")
        let page = DailyViewModel()
        let today = Calendar.current.startOfDay(for: Date())
        let yesterday = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -1, to: today))
        await page.load(model: model, date: today, hideScores: false, network: false).value
        let first = page.load(model: model, date: yesterday, hideScores: false, network: false)
        await page.load(model: model, date: today, hideScores: false, network: false).value
        await first.value
        XCTAssertEqual(page.displayedDate, today)
        XCTAssertNotNil(page.remote.day(DailyHealthDates.key(today))?.readiness?.score)

        let hidden = page.load(model: model, date: yesterday, hideScores: true, network: false)
        XCTAssertNil(page.remote.projection)
        await hidden.value
        XCTAssertNil(page.remote.day(DailyHealthDates.key(yesterday))?.readiness?.score)
        let pending = page.load(model: model, date: today, hideScores: true, network: false)
        page.conceal()
        await pending.value
        XCTAssertNil(page.displayedDate)
        XCTAssertNil(page.remote.projection)
        XCTAssertNil(page.local)
    }

    func testDateWithoutAnalysisReplacesOldScoreAndPreservesLocalRecords() async throws {
        let model = AppModel.uiTest(stateName: "daily-today-only")
        let page = DailyViewModel()
        let today = Calendar.current.startOfDay(for: Date())
        let yesterday = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -1, to: today))
        await page.load(model: model, date: today, hideScores: false, network: false).value
        XCTAssertNotNil(page.remote.day(DailyHealthDates.key(today))?.readiness)
        await page.load(model: model, date: yesterday, hideScores: false, network: false).value
        XCTAssertEqual(page.displayedDate, yesterday)
        XCTAssertEqual(page.remote.state, "empty")
        XCTAssertNil(page.remote.projection)
        XCTAssertEqual(page.local?.date, yesterday)
        page.conceal()
    }

    func testCacheFreshnessAndScope() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let noon = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 12)))
        let today = calendar.startOfDay(for: noon)
        let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: today))
        var cache = DailyReadCache()
        let groups: Set<HealthDataGroup> = [.activity, .sleep]
        for date in [today, yesterday] {
            var records = DailyLocalRecords(date: date, readAt: noon)
            records.metrics[.sleep] = [.init(id: "sleep", title: "睡眠", value: 400, unit: "分钟")]
            records.sleepStages["核心"] = 100
            records.events = [.init(id: "1", date: date, title: "睡眠", detail: "", group: .sleep)]
            cache.store(records, groups: groups, calendar: calendar)
        }
        func read(_ date: Date, after seconds: TimeInterval, groups: Set<HealthDataGroup> = [.activity]) -> DailyLocalRecords? {
            cache.records(for: date, groups: groups, calendar: calendar, now: noon.addingTimeInterval(seconds))
        }
        let chart = try XCTUnwrap(read(today, after: 59))
        XCTAssertTrue(chart.metrics.isEmpty && chart.events.isEmpty && chart.sleepStages.isEmpty)
        XCTAssertNil(read(today, after: 60))
        XCTAssertNotNil(read(yesterday, after: 899, groups: groups))
        XCTAssertNil(read(yesterday, after: 900))
        XCTAssertNil(read(yesterday, after: -1))
        XCTAssertNil(read(yesterday, after: 10, groups: [.heart]))
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        XCTAssertNil(read(yesterday, after: 10))
    }

    func testFailedReadAndMidnightNeverReuseIncompleteDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 23, minute: 59, second: 58)))
        let day = calendar.startOfDay(for: now)
        var cache = DailyReadCache()
        var value = DailyLocalRecords(date: day, readAt: now)
        value.failedGroups = [.activity]
        cache.store(value, groups: [.activity], calendar: calendar)
        XCTAssertNil(cache.records(for: day, groups: [.activity], calendar: calendar, now: now))
        value.failedGroups = []
        cache.store(value, groups: [.activity], calendar: calendar)
        XCTAssertNotNil(cache.records(for: day, groups: [.activity], calendar: calendar, now: now))
        XCTAssertNil(cache.records(for: day, groups: [.activity], calendar: calendar, now: now.addingTimeInterval(3)))
    }

    func testRecentAnalysisCheckOnlyCoalescesValidCachedDaysWithUnchangedReceipts() {
        let now = Calendar.current.startOfDay(for: Date()).addingTimeInterval(3600)
        var cache = DailyReadCache()
        let valid = DailyRemoteRecords(state: "ready", expiresAt: now.addingTimeInterval(120))
        XCTAssertTrue(cache.needsAnalysisRefresh(valid, committed: 3, now: now))
        cache.lastAnalysisCheck = (now, 3)
        XCTAssertFalse(cache.needsAnalysisRefresh(valid, committed: 3, now: now.addingTimeInterval(59)))
        XCTAssertTrue(cache.needsAnalysisRefresh(valid, committed: 3, now: now.addingTimeInterval(60)))
        XCTAssertTrue(cache.needsAnalysisRefresh(valid, committed: 4, now: now))
        XCTAssertTrue(cache.needsAnalysisRefresh(.init(state: "updating"), committed: 3, now: now))
        XCTAssertTrue(cache.needsAnalysisRefresh(.init(state: "ready", expiresAt: now), committed: 3, now: now))
    }

    func testRepeatedDailyAndChartReadsUseOnlyTheLastSevenPastDaysAndToday() async throws {
        let model = AppModel.uiTest(stateName: "daily-ready")
        let reader = DelayedDailyReader()
        model.dailyReader = reader
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        for offset in [0, -1, -7, -8] {
            let date = try XCTUnwrap(calendar.date(byAdding: .day, value: offset, to: today))
            let full = try await model.readDailyLocal(date: date)
            _ = try await model.readDailyLocal(date: date)
            let chart = try await model.readDailyLocal(date: date, groups: [.activity])
            XCTAssertEqual(chart.metrics[.activity], full.metrics[.activity])
            let reads = await reader.readDates.filter { $0 == date }
            XCTAssertEqual(reads.count, offset == -8 ? 3 : 1, "offset \(offset)")
        }
    }

    func testHistoryReusesPastDaysWhenCurrentValueChangesAndClipsAtWindowStart() async throws {
        let model = AppModel.uiTest(stateName: "daily-ready")
        let reader = DelayedDailyReader()
        model.dailyReader = reader
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let first = DailyHealthDates.window(now: today, calendar: calendar).lowerBound
        for date in [today, first] {
            let request = try XCTUnwrap(DailyHistory.Request(model: model, date: date, group: .activity, metricID: "steps",
                                                             calendar: calendar, now: today))
            let loaded = await DailyHistory(request, model: model)
            let history = try XCTUnwrap(loaded)
            let points = history.points(current: nil)
            XCTAssertEqual(points.count, date == first ? 1 : 7)
            XCTAssertEqual(points.last?.date, date)
            XCTAssertNil(points.last?.value)
            XCTAssertEqual(history.points(current: 0).last?.value, 0)
            XCTAssertEqual(history.points(current: 42).last?.value, 42)
            for point in points.dropLast() {
                XCTAssertEqual(point.value, Double(calendar.component(.day, from: point.date)))
            }
        }
        let reads = await reader.readDates
        XCTAssertEqual(reads, (-6 ... -1).compactMap { calendar.date(byAdding: .day, value: $0, to: today) })
    }

    func testHistoryDiscardsInFlightReadOnLockOrScopeChange() async throws {
        for locking in [true, false] {
            let model = AppModel.uiTest(stateName: "daily-ready")
            let reader = DelayedDailyReader { [weak model] in
                if locking { model?.setRelayProtectedDataAvailable(false) }
                else { XCTAssertEqual(model?.updateSelection([.sleep]), true) }
            }
            model.dailyReader = reader
            let today = Calendar.current.startOfDay(for: Date())
            let request = try XCTUnwrap(DailyHistory.Request(model: model, date: today, group: .activity, metricID: "steps"))
            let loaded = await DailyHistory(request, model: model)
            XCTAssertNil(loaded)
            XCTAssertNil(DailyHistory.Request(model: model, date: today, group: .activity, metricID: "steps"))
            let reads = await reader.readDates
            XCTAssertEqual(reads.count, 1)
        }
    }

    func testReturningPageShowsLocalRecordsImmediatelyAndPullToRefreshRereads() async throws {
        let model = AppModel.uiTest(stateName: "daily-waiting")
        let reader = DelayedDailyReader()
        model.dailyReader = reader
        let date = Calendar.current.startOfDay(for: Date())
        let first = DailyViewModel()
        await first.load(model: model, date: date, hideScores: false).value
        first.conceal()
        let second = DailyViewModel()
        let request = second.load(model: model, date: date, hideScores: false)
        XCTAssertEqual(second.local?.date, date)
        XCTAssertFalse(second.loading)
        await request.value
        await second.load(model: model, date: date, hideScores: false, refresh: true).value
        let reads = await reader.readDates
        XCTAssertEqual(reads, [date, date])
        second.conceal()
    }

    func testCachedDayDoesNotSurviveLockOrReadingScopeChange() async throws {
        let model = AppModel.uiTest(stateName: "daily-ready")
        let reader = DelayedDailyReader()
        model.dailyReader = reader
        let day = Calendar.current.startOfDay(for: Date())
        _ = try await model.readDailyLocal(date: day)
        model.setRelayProtectedDataAvailable(false)
        do {
            _ = try await model.readDailyLocal(date: day)
            XCTFail("锁定时不应返回缓存")
        } catch is CancellationError {}
        model.setRelayProtectedDataAvailable(true)
        _ = try await model.readDailyLocal(date: day)
        let original = model.selectedGroups
        XCTAssertTrue(model.updateSelection([.activity]))
        XCTAssertTrue(model.updateSelection(original))
        _ = try await model.readDailyLocal(date: day)
        let reads = await reader.readDates
        XCTAssertEqual(reads.count, 3)
    }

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
        XCTAssertEqual(DailyHealthDates.display(instant, format: .weekday, timeZone: calendar.timeZone), "12月15日 星期二")
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Pacific/Kiritimati"))
        XCTAssertEqual(DailyHealthDates.key(instant, calendar: calendar), "2026-12-16")
        XCTAssertEqual(DailyHealthDates.display(instant, format: .dateTime, timeZone: calendar.timeZone), "12月16日 00:00")
        XCTAssertEqual(DailyHealthDates.display(instant, format: .time, timeZone: .gmt), "10:00")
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
        let day = try XCTUnwrap(visible.day(date))
        XCTAssertEqual(Set(day.trends.map(\.key)), ["sleep_rhythm", "daily_activity", "resting_cardiovascular",
                                                   "aerobic_fitness", "strength_maintenance", "body_composition"])
        XCTAssertEqual(Set(day.readiness?.factors.map(\.key) ?? []), ["sleep", "resting_hr", "night_hrv"])
        XCTAssertTrue(day.trends.allSatisfy { $0.recent != nil && $0.previous != nil && $0.unit != nil })
        let hidden = await model.readDailyRemote(date: date, hideScores: true, refresh: false)
        XCTAssertNil(hidden.day(date)?.readiness?.score)
        let hiddenDay = try XCTUnwrap(hidden.day(date))
        XCTAssertEqual(hiddenDay.trends.count, 6)
        XCTAssertTrue(hiddenDay.trends.allSatisfy { $0.recent == nil && $0.previous == nil })
        XCTAssertNil(hiddenDay.sleep?.efficiency)
        XCTAssertNil(hiddenDay.sleep?.debt_hours)
        XCTAssertTrue(hidden.day(date)?.readiness?.factors.isEmpty == true)
        XCTAssertTrue(hidden.day(date)?.readiness?.series.isEmpty == true)
        XCTAssertTrue(hidden.day(date)?.briefs.isEmpty == true)
        XCTAssertTrue(model.updateSelection([.activity, .sleep, .body]))
        let narrowed = await model.readDailyRemote(date: date, hideScores: false, refresh: false)
        XCTAssertNil(narrowed.day(date)?.readiness)
        XCTAssertTrue(narrowed.day(date)?.trends.isEmpty == true)
    }
}

extension DailyHealthTests {
    private func sleepRecords(_ spans: [(HKCategoryValueSleepAnalysis, Int, Int)], day: Int = 0,
                              zone: String = "Asia/Shanghai", month: Int = 12, date: Int = 17) -> DailyLocalRecords {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        let zero = calendar.date(from: DateComponents(year: 2026, month: month, day: date))!
        let selected = calendar.date(byAdding: .day, value: day, to: zero)!
        let samples = spans.map { stage, start, end in
            HKCategorySample(type: HKCategoryType(.sleepAnalysis), value: stage.rawValue,
                             start: zero.addingTimeInterval(Double(start) * 60),
                             end: zero.addingTimeInterval(Double(end) * 60))
        }
        var result = DailyLocalRecords(date: selected, readAt: selected)
        DailyHealthKitReader.addSleep(samples, day: DailyHealthDates.interval(for: selected, calendar: calendar), to: &result)
        return result
    }

    func testSleepStagesBelongToWakeDayRegardlessOfSplit() {
        for split in [-30, 0, 15] {
            let spans: [(HKCategoryValueSleepAnalysis, Int, Int)] = [(.asleepDeep, split, 420), (.asleepCore, -60, split)]
            let night = sleepRecords(spans)
            XCTAssertEqual(night.metrics[.sleep]?.first?.value, 480)
            XCTAssertEqual(night.sleepStages["核心"], Double(60 + split))
            XCTAssertEqual(night.events.first?.date, night.date.addingTimeInterval(-3600))
            XCTAssertEqual(night.events.last?.date, night.date.addingTimeInterval(7 * 3600))
            let previous = sleepRecords(spans, day: -1)
            XCTAssertNil(previous.metrics[.sleep]?.first?.value)
            XCTAssertTrue(previous.sleepStages.isEmpty && previous.events.isEmpty)
        }
    }

    func testSleepGapOverlapNapAndNextNightStayDistinct() {
        var spans: [(HKCategoryValueSleepAnalysis, Int, Int)] = [
            (.inBed, -80, 850), (.asleepCore, -60, -35), (.awake, -35, -15), (.asleepDeep, -15, 420),
            (.asleepCore, 800, 830), (.asleepCore, 1380, 1410), (.asleepREM, 1410, 1800)]
        let night = sleepRecords(spans)
        XCTAssertEqual(night.metrics[.sleep]?.first?.value, 490)
        XCTAssertEqual(night.sleepStages["清醒"], 20)
        XCTAssertEqual(night.events.map { $0.date.timeIntervalSince(night.date) / 60 }, [-60, 420, 800, 830])
        XCTAssertEqual(Set(night.events.map(\.id)).count, 4)
        spans.append((.asleepUnspecified, -60, 420))
        XCTAssertEqual(sleepRecords(spans).metrics[.sleep]?.first?.value, 510)
        XCTAssertEqual(sleepRecords(spans, day: 1).metrics[.sleep]?.first?.value, 420)
    }

    func testMidnightClockJumpDoesNotDoubleCountFollowingMorning() {
        // Santiago starts September 6 at 01:00. Midnight the next day is 23 hours later.
        let spans: [(HKCategoryValueSleepAnalysis, Int, Int)] = [(.asleepCore, 1320, 1350), (.asleepREM, 1350, 1410)]
        let first = sleepRecords(spans, zone: "America/Santiago", month: 9, date: 6)
        let second = sleepRecords(spans, day: 1, zone: "America/Santiago", month: 9, date: 6)
        XCTAssertNil(first.metrics[.sleep]?.first?.value)
        XCTAssertTrue(first.events.isEmpty)
        XCTAssertEqual(second.metrics[.sleep]?.first?.value, 90)
        XCTAssertEqual(second.sleepStages["核心"], 30)
    }

    func testSleepSessionUsesUploadedSecondPrecisionAtGapThreshold() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let zero = calendar.date(from: DateComponents(year: 2026, month: 12, day: 17))!
        let samples = [(-3599.9, -1799.9), (3600.9, 25200.9)].map { start, end in
            HKCategorySample(type: HKCategoryType(.sleepAnalysis),
                             value: HKCategoryValueSleepAnalysis.asleepCore.rawValue,
                             start: zero.addingTimeInterval(start), end: zero.addingTimeInterval(end))
        }
        var result = DailyLocalRecords(date: zero, readAt: zero)
        DailyHealthKitReader.addSleep(samples, day: DailyHealthDates.interval(for: zero, calendar: calendar), to: &result)
        XCTAssertEqual(result.metrics[.sleep]?.first?.value, 390)
        XCTAssertEqual(result.events.map(\.date), [zero.addingTimeInterval(-3600), zero.addingTimeInterval(25200)])
    }

    func testSleepSessionGapThresholdAndLocalMidnight() {
        let spans: [(HKCategoryValueSleepAnalysis, Int, Int)] = [(.asleepCore, -60, -30)]
        XCTAssertEqual(sleepRecords(spans + [(.asleepDeep, 60, 120)]).metrics[.sleep]?.first?.value, 90)
        XCTAssertEqual(sleepRecords(spans + [(.asleepDeep, 61, 120)]).metrics[.sleep]?.first?.value, 59)
        XCTAssertEqual(sleepRecords([(.asleepCore, -60, 0)]).metrics[.sleep]?.first?.value, 60)
        let spring = sleepRecords([(.asleepCore, -60, -10), (.asleepREM, -10, 360), (.asleepCore, 1320, 1380)],
                                  zone: "America/Los_Angeles", month: 3, date: 8)
        XCTAssertEqual(spring.metrics[.sleep]?.first?.value, 420)
    }
}

extension DailyHealthTests {
    private func trend(_ key: String, _ unit: String, _ recent: Double?, _ previous: Double?,
                       direction: String? = nil) -> DailyTrend {
        DailyTrend(key: key, label: key, level: nil, direction: direction, recent: recent,
                   previous: previous, unit: unit, recent_days: 4, previous_days: 10)
    }

    func testDailyDurationAndTrendUnits() {
        XCTAssertEqual(DailyFormatters.duration(317), "5小时17分")
        XCTAssertEqual(DailyFormatters.duration(420), "7小时")
        XCTAssertEqual(DailyFormatters.duration(0), "0小时")
        XCTAssertEqual(trend("sleep_rhythm", "分钟", 408, 432).footer, "30天 6.8←7.2h")
        XCTAssertEqual(trend("sleep_rhythm", "min", 30, 40).footer, "30天 30←40 分钟")
        XCTAssertEqual(trend("sleep_rhythm", "h", 6.8, 7.2).footer, "30天 6.8←7.2h")
        XCTAssertEqual(trend("daily_activity", "count/day", 8120, 7200).footer, "30天 8,120←7,200 步/天")
        XCTAssertEqual(trend("daily_activity", "count/day", 11944.8, 12988.2).footer, "30天 11,945←12,988 步/天")
        XCTAssertEqual(trend("daily_activity", "步", 8120.4, 7200.6).footer, "30天 8,120←7,201 步/天")
        XCTAssertEqual(trend("daily_activity", "h/day", 10.4, 8.2).footer, "30天 10.4←8.2 小时/天")
        let stepsTrend = trend("daily_activity", "count/day", 11944.8, 12988)
        XCTAssertEqual(stepsTrend.activityStepReference(target: 8000)?.label, "目标 8,000")
        XCTAssertEqual(stepsTrend.activityStepReference(target: 8000)?.value, 8000)
        XCTAssertEqual(stepsTrend.activityStepReference(target: nil)?.label, "30天均 11,945")
        XCTAssertEqual(stepsTrend.activityStepReference(target: nil)?.value, 11944.8)
        XCTAssertNil(trend("daily_activity", "count/day", nil, 12988).activityStepReference(target: nil))
        XCTAssertNil(trend("daily_activity", "h/day", 10.4, 8.2).activityStepReference(target: nil))
        for (unit, label) in [("bpm", "次/分"), ("次/分", "次/分"), ("ms", "ms"), ("min/week", "分/周"),
                              ("min/day", "分/天"), ("ml/kg/min", "ml/kg/min"), ("kg", "kg")] {
            XCTAssertEqual(trend("x", unit, 44, 41).footer, "30天 44←41 \(label)")
        }
        XCTAssertEqual(trend("sleep_rhythm", "h", 7, nil).footer, "近期 4 天 · 积累中")
        XCTAssertEqual(trend("sleep_rhythm", "h", nil, 7).footer, "近期 4 天 · 积累中")
    }

    func testTrendSummaryExcludesMissingDirections() {
        let directions: [String?] = ["accelerating", "improving", "steady", "softening", "declining", nil, nil]
        let trends = directions.map { trend("x", "kg", nil, nil, direction: $0) }
        let counts = DailyFormatters.summary(trends)
        XCTAssertEqual(counts.map(\.count), [2, 1, 2])
        XCTAssertTrue(DailyFormatters.summary(Array(trends.suffix(2))).isEmpty)
    }

    func testBaselineConsistencyBeforeDrawing() throws {
        for unit in ["分钟", "min"] {
            let sleep = DailyFactor(key: "sleep", label: "", value: 360, unit: unit, days: 12, baseline: 426, band: "notably_off")
            let valid = try XCTUnwrap(sleep.gauge(local: 6.15))
            XCTAssertEqual(valid.position, 0.12)
            XCTAssertEqual(valid.reference, "平时 7.1h")
            XCTAssertNil(sleep.gauge(local: nil))
            let stale = try XCTUnwrap(sleep.gauge(local: 6.16))
            XCTAssertNil(stale.position)
            XCTAssertEqual(stale.caption, "待 Mac 更新")
        }
        let partial = DailyFactor(key: "sleep", label: "", value: 7, unit: "h", days: 4, baseline: nil, band: nil)
        XCTAssertEqual(partial.gauge(local: 7)?.reference, "基线校准 4/7 天")
        XCTAssertTrue(partial.gauge(local: 7)?.calibrating == true)
        let mixed = DailyFactor(key: "sleep", label: "", value: 8, unit: "h", days: 12, baseline: 7, band: "slightly_off")
        XCTAssertNil(mixed.gauge(local: 8)?.position)
        XCTAssertEqual(mixed.gauge(local: 8)?.caption, "效率偏低")
        let short = DailyFactor(key: "sleep", label: "", value: 6, unit: "h", days: 12, baseline: 7, band: "favorable")
        XCTAssertEqual(short.gauge(local: 6)?.caption, "综合占优")
        for key in ["resting_hr", "resting_heart_rate_bpm", "respiratory_rate", "respiratory_rate_bpm"] {
            let heart = DailyFactor(key: key, label: "", value: 60, unit: "bpm", days: 28, baseline: 63, band: "favorable")
            XCTAssertNil(heart.gauge(local: nil))
            XCTAssertEqual(heart.gauge(local: 61)?.position, 0.22)
            XCTAssertEqual(heart.gauge(local: 61)?.caption, "状态占优")
            XCTAssertEqual(heart.detailBand, "低于平时 · 状态占优")
            XCTAssertEqual(heart.gauge(local: 62)?.caption, "待 Mac 更新")
            XCTAssertNil(heart.gauge(local: 62)?.position)
        }
    }

    func testGoalTrackAndDualWindowBounds() throws {
        XCTAssertNil(DailyGoalProgress(value: 1, target: 0))
        XCTAssertEqual(DailyGoalProgress(value: 0, target: 100)?.ratio, 0)
        XCTAssertEqual(DailyGoalProgress(value: 46, target: 100)?.ratio, 0.46)
        XCTAssertNil(DailyGoalProgress(value: 100, target: 100)?.cut)
        XCTAssertNil(DailyGoalProgress(value: 104, target: 100)?.cut)
        XCTAssertEqual(DailyGoalProgress(value: 105, target: 100)?.cut, 0.88)
        XCTAssertEqual(DailyGoalProgress(value: 125, target: 100)?.cut, 0.8)
        XCTAssertEqual(DailyGoalProgress(value: 400, target: 100)?.cut, 1 / 1.5)
        for (r, p) in [(0.0, 0.0), (-1, -2), (.nan, 1), (2, .infinity)] {
            XCTAssertNil(trend("x", "ms", r, p).comparisonWidths)
        }
        let widths = try XCTUnwrap(trend("x", "ms", -1, 10).comparisonWidths)
        XCTAssertEqual(widths.recent, 0)
        XCTAssertEqual(widths.previous, 1)
    }
}

extension DailyHealthTests {
    func testWorkoutCaptionReflectsOnlyAvailableAnalysis() {
        func caption(_ zones: [Double?]?, load: Double? = nil, acwr: Double? = nil) -> String {
            DailyWorkoutAnalysis(external_uuid: UUID().uuidString, zones: zones, load: load, acwr: acwr).updateCaption
        }
        XCTAssertEqual(caption([nil, 0], load: 12), "心率区间与负荷已更新")
        XCTAssertEqual(caption([12], acwr: 1.2), "心率区间与负荷已更新")
        XCTAssertEqual(caption([nil, 12]), "心率区间已更新")
        XCTAssertEqual(caption(nil, load: 0), "训练负荷已更新")
        XCTAssertEqual(caption([nil, nil], acwr: 0.8), "训练负荷已更新")
        XCTAssertEqual(caption(nil), "训练记录已关联")
        XCTAssertEqual(caption([nil, nil]), "训练记录已关联")
        XCTAssertEqual(caption([]), "训练记录已关联")
    }

    func testBodyCompositionSeparatesLocalWeightAndMacWindowMetric() {
        // Weight is unchanged at 75 kg. The two lean mass windows use 20% and 25% body fat.
        let lean = trend("body_composition", "kg", 60, 56.2, direction: "improving")
        let weight = trend("body_composition", "kg", 75, 75)
        XCTAssertEqual(lean.bodyMetric, "去脂体重")
        XCTAssertEqual(weight.bodyMetric, "体重")
        XCTAssertEqual(lean.footer, "30天去脂体重 60←56.2 kg")
        XCTAssertEqual(weight.footer, "30天体重 75←75 kg")
        var records = DailyLocalRecords(date: Date(), readAt: Date())
        records.metrics[.body] = [.init(id: "body_mass_kg", title: "体重", value: 75, unit: "kg")]
        let local = DailyLocalPresentation(records: records, loading: false, failed: false)
        XCTAssertEqual(local.weightSummary(day: "今日") + " · " + lean.footer, "今日体重 75 kg · 30天去脂体重 60←56.2 kg")
    }

    func testLocalReadStatusBeforeReportingMissingMeasurements() {
        let loading = DailyLocalPresentation(records: nil, loading: true, failed: false)
        let failed = DailyLocalPresentation(records: nil, loading: false, failed: true)
        XCTAssertEqual(loading.weightSummary(day: "今日"), "读取中…")
        XCTAssertEqual(failed.weightSummary(day: "今日"), "读取未完成")
        var records = DailyLocalRecords(date: Date(), readAt: Date())
        let complete = DailyLocalPresentation(records: records, loading: false, failed: false)
        XCTAssertEqual(complete.weightSummary(day: "当日"), "当日未测")
        records.restrictedGroups = [.heart, .body]
        records.failedGroups = [.sleep, .activity]
        let partial = DailyLocalPresentation(records: records, loading: false, failed: false)
        for group in [HealthDataGroup.sleep, .activity, .heart, .body] {
            XCTAssertEqual(loading.notice(group), "读取中…")
            XCTAssertEqual(failed.notice(group), "读取未完成")
            XCTAssertEqual(partial.notice(group), [.sleep, .activity].contains(group) ? "读取未完成" : "受读取范围限制")
            XCTAssertNil(complete.notice(group))
        }
        XCTAssertEqual(partial.weightSummary(day: "今日"), "受读取范围限制")
        XCTAssertNil(partial.notice(.optionalEnhanced))
        XCTAssertEqual(DailyLocalPresentation(records: records, loading: false, failed: true).notice(.heart), "读取未完成")
    }
}
