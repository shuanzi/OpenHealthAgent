import XCTest
@testable import OpenHealthMacCore

@MainActor final class RangeAndSnapshotTests: XCTestCase {
    private final class Clock {
        var now = Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 29, hour: 12))!
    }

    func testMidnightResetsRangeCursorsAndUpdatesFourteenDayQueries() async throws {
        let clock = Clock()
        let transport = FixtureTransport(responses: ["/local/v2/status": Fixtures.status, "/local/v2/days": Fixtures.days])
        let config = try DesktopConfig(protocolName: "oha-desktop-read-v2", origin: "http://127.0.0.1:18789", token: Fixtures.token)
        let model = WorkspaceModel(now: { clock.now }, clientProvider: { DesktopClient(config: config, transport: transport) })
        model.section = .daily
        model.setRange(.fortnight)
        XCTAssertEqual(TimeRange.allCases.map(\.rawValue), ["7 天", "14 天", "30 天", "全部已入库"])
        XCTAssertEqual(model.trendQuery().limit, 14)
        for kind in [PageKind.days, .samples, .workouts] {
            XCTAssertEqual(model.query(for: kind).from, "2026-11-16")
            XCTAssertEqual(model.query(for: kind).to, "2026-11-29")
        }
        await model.refresh()
        XCTAssertNotNil(model.daysForRange)
        model.movePage(.days, forward: true)
        XCTAssertEqual(model.page(.days).pageNumber, 2)
        clock.now = clock.now.addingTimeInterval(86_400)
        model.movePage(.days, forward: true)
        XCTAssertEqual(model.page(.days).pageNumber, 1)
        XCTAssertNil(model.daysForRange)
        await model.refresh()
        XCTAssertEqual(model.rangeEndDate, "2026-11-30")
        XCTAssertEqual(model.query().from, "2026-11-17")
        XCTAssertNotNil(model.daysForRange)
        XCTAssertEqual(model.page(.days).pageNumber, 1)

        clock.now = clock.now.addingTimeInterval(86_400)
        await model.refresh()
        XCTAssertEqual(model.rangeEndDate, "2026-12-01")
        clock.now = clock.now.addingTimeInterval(86_400)
        model.setRange(.month)
        XCTAssertEqual(model.rangeEndDate, "2026-12-02")
        XCTAssertNil(model.daysForRange)

        model.setRangeEndDate(model.rangeEndDate)
        XCTAssertFalse(model.followsToday)
        clock.now = clock.now.addingTimeInterval(86_400)
        await model.refresh()
        XCTAssertEqual(model.rangeEndDate, "2026-12-02")
        XCTAssertEqual(model.today, "2026-12-03")
    }

    func testSleepRequestCannotPublishOldContentsAfterSelectionChanges() async throws {
        let transport = DelayedSleepTransport()
        let config = try DesktopConfig(protocolName: "oha-desktop-read-v2", origin: "http://127.0.0.1:18789", token: Fixtures.token)
        let model = WorkspaceModel(clientProvider: { DesktopClient(config: config, transport: transport) })
        model.section = .sleep
        await model.refresh()
        XCTAssertEqual(model.displayedSleepDate, "2026-11-29")
        XCTAssertFalse(model.visibleSleep.isEmpty)

        model.setSleepDate("2026-11-28")
        XCTAssertNil(model.displayedSleepDate)
        XCTAssertNil(model.sleepForSelection)
        XCTAssertTrue(model.visibleSleep.isEmpty)
        let load = Task { await model.refresh() }
        await transport.waitForRequest()
        XCTAssertTrue(model.isLoading)
        XCTAssertNil(model.sleepForSelection)

        model.setSleepDate("2026-11-27")
        await transport.releaseRequest()
        await load.value
        XCTAssertNil(model.displayedSleepDate)
        XCTAssertEqual(model.sleep?.attributedLocalDate, "2026-11-29")
        await model.refresh()
        XCTAssertEqual(model.displayedSleepDate, "2026-11-27")
        XCTAssertEqual(model.visibleSleep.first?.attributedLocalDate, "2026-11-27")

        model.setSleepDate(nil)
        XCTAssertNil(model.sleepForSelection)
        await model.refresh()
        XCTAssertEqual(model.displayedSleepDate, "2026-11-29")
    }

    func testOverviewDateChangesHidePreviousSnapshotUntilReload() async throws {
        let transport = FixtureTransport(responses: ["/local/v2/status": Fixtures.status, "/local/v2/overview": Fixtures.overview])
        let config = try DesktopConfig(protocolName: "oha-desktop-read-v2", origin: "http://127.0.0.1:18789", token: Fixtures.token)
        let model = WorkspaceModel(clientProvider: { DesktopClient(config: config, transport: transport) })
        await model.refresh()
        XCTAssertEqual(model.overviewForSelection?.localDate, "2026-11-29")
        XCTAssertTrue(model.setOverviewDate("2026-11-28"))
        XCTAssertNil(model.overviewForSelection)
        XCTAssertEqual(HeartKPI.metricType, .restingHeartRateBpm)
    }

    func testOpeningOverviewSleepUsesDisplayedDateAndSidebarRetainsSleepSelection() async throws {
        let transport = SelectionTransport()
        let model = try makeModel(transport)
        model.setOverviewDate("2026-11-26")
        await model.refresh()
        model.setSleepDate("2026-11-28")
        model.openSleep(for: model.overviewForSelection?.localDate)
        XCTAssertEqual(model.section, .sleep)
        await model.refresh()
        XCTAssertEqual(model.displayedSleepDate, "2026-11-26")

        model.setSleepDate("2026-11-28")
        model.section = .overview
        model.section = .sleep
        await model.refresh()
        XCTAssertEqual(model.displayedSleepDate, "2026-11-28")
    }

    func testFailedExplicitRequestsCanResetAndSuccessfullyReload() async throws {
        let transport = SelectionTransport { path, query in
            query["date"] == "2026-11-27" || (path.hasSuffix("/workouts") && query["workout_type"] != nil)
        }
        let model = try makeModel(transport)

        model.section = .sleep
        model.setSleepDate("2026-11-27")
        model.showDeletedSleep(true)
        await model.refresh()
        XCTAssertEqual(model.phase, .requestFailed)
        XCTAssertEqual(model.requestRecovery, .latestSleep)
        model.resetFailedRequest()
        XCTAssertNil(model.selectedSleepDate)
        XCTAssertFalse(model.deletedSleep)
        await model.refresh()
        XCTAssertEqual(model.displayedSleepDate, "2026-11-29")

        model.section = .overview
        model.setOverviewDate("2026-11-27")
        await model.refresh()
        XCTAssertEqual(model.requestRecovery, .latestOverview)
        model.resetFailedRequest()
        XCTAssertNil(model.overviewSelectedDate)
        await model.refresh()
        XCTAssertEqual(model.overviewForSelection?.localDate, "2026-11-29")

        model.section = .workouts
        model.setRange(.fortnight)
        model.setWorkoutType("running")
        await model.refresh()
        XCTAssertEqual(model.requestRecovery, .clearFilters)
        model.resetFailedRequest()
        XCTAssertNil(model.workoutType)
        XCTAssertEqual(model.range, .week)
        await model.refresh()
        XCTAssertEqual(model.phase, .ready(hasIngestedData: true))
        XCTAssertFalse(model.visibleWorkouts.isEmpty)
    }

    func testMetricsHideTrendAndCountsBeforeAndDuringRangeReload() async throws {
        let transport = SelectionTransport(blockPath: "/local/v2/metrics/steps/trend")
        let model = try makeModel(transport)
        model.section = .metrics
        await model.refresh()
        XCTAssertNotNil(model.trendForQuery)
        XCTAssertNotNil(model.samplesForQuery?.totalVisibleHint)

        model.setRange(.fortnight)
        XCTAssertNil(model.trendForQuery)
        XCTAssertNil(model.samplesForQuery)
        XCTAssertTrue(model.visibleSamples.isEmpty)
        let load = Task { await model.refresh() }
        await transport.waitForBlockedRequest()
        XCTAssertTrue(model.isLoading)
        XCTAssertNil(model.trendForQuery)
        XCTAssertNil(model.samplesForQuery)
        await transport.releaseRequest()
        await load.value
        XCTAssertNotNil(model.trendForQuery)
        XCTAssertNotNil(model.samplesForQuery)
        model.showDeleted(true, for: .samples)
        // Deleted-sample filtering does not change the independently loaded trend.
        XCTAssertNotNil(model.trendForQuery)
        XCTAssertNil(model.samplesForQuery)
        await model.refresh()
        XCTAssertNotNil(model.samplesForQuery)
    }

    func testWorkoutDetailsHideBeforeAndDuringReloadAndSelectionIsReconciled() async throws {
        let transport = SelectionTransport(blockPath: "/local/v2/workouts")
        let model = try makeModel(transport)
        model.section = .workouts
        await model.refresh()
        XCTAssertNotNil(model.selectedWorkoutRow)
        model.setRange(.fortnight)
        XCTAssertNil(model.selectedWorkoutRow)
        XCTAssertTrue(model.visibleWorkouts.isEmpty)
        let load = Task { await model.refresh() }
        await transport.waitForBlockedRequest()
        XCTAssertNil(model.selectedWorkoutRow)
        await transport.releaseRequest()
        await load.value
        XCTAssertNotNil(model.workoutsForQuery)
        XCTAssertNil(model.selectedWorkout)
        XCTAssertNil(model.selectedWorkoutRow)
        XCTAssertTrue(model.visibleWorkouts.isEmpty)
    }

    func testOverviewHeadingUsesTargetWhileLoadingAndFiniteRangeClampsAtFirstDay() throws {
        let model = try makeModel(SelectionTransport())
        XCTAssertEqual(model.overviewHeading, "最近概览")
        model.setOverviewDate(try XCTUnwrap(LocalDay.adding(-1, to: model.today)))
        XCTAssertEqual(model.overviewHeading, "历史概览")
        model.setOverviewDate(model.today)
        XCTAssertNil(model.overviewForSelection)
        XCTAssertEqual(model.overviewHeading, "今日概览")
        model.setRangeEndDate("0001-01-01")
        XCTAssertEqual(model.query().from, "0001-01-01")
        XCTAssertEqual(model.query().to, "0001-01-01")
    }

    func testOverviewStepBackRespectsSevenDayLookbackBoundary() throws {
        let model = try makeModel(SelectionTransport())
        XCTAssertNil(model.previousOverviewDate)
        for date in ["0001-01-01", "0001-01-06", "0001-01-07"] {
            XCTAssertTrue(model.setOverviewDate(date))
            XCTAssertNil(model.previousOverviewDate, date)
        }
        XCTAssertTrue(model.setOverviewDate("0001-01-08"))
        XCTAssertEqual(model.previousOverviewDate, "0001-01-07")
        XCTAssertTrue(model.setOverviewDate("2026-11-29"))
        XCTAssertEqual(model.previousOverviewDate, "2026-11-28")
    }

    func testWorkoutPickerRejectsInvalidHistoricalKeysWithoutDiscardingRows() async throws {
        let transport = SelectionTransport()
        let model = try makeModel(transport)
        model.section = .workouts
        await model.refresh()
        XCTAssertTrue(model.workoutTypes.contains(String(repeating: "中", count: 80)))
        XCTAssertFalse(model.workoutTypes.contains(String(repeating: "中", count: 81)))
        XCTAssertFalse(model.workoutTypes.contains("bad\tkey"))
        XCTAssertFalse(model.workoutTypes.contains(""))
        XCTAssertFalse(model.workoutTypes.contains("  "))
        let revision = model.revision
        model.setWorkoutType(String(repeating: "a", count: 81))
        XCTAssertNil(model.workoutType)
        XCTAssertEqual(model.revision, revision)
        XCTAssertFalse(model.visibleWorkouts.isEmpty)
    }

    private func makeModel(_ transport: any DesktopTransport) throws -> WorkspaceModel {
        let clock = Clock()
        let config = try DesktopConfig(protocolName: "oha-desktop-read-v2", origin: "http://127.0.0.1:18789", token: Fixtures.token)
        return WorkspaceModel(now: { clock.now }, clientProvider: { DesktopClient(config: config, transport: transport) })
    }

    func testWorkoutSelectionRemainsVisibleAndIsSentWhenRangeHasOtherTypes() async throws {
        let transport = FixtureTransport(responses: ["/local/v2/status": Fixtures.status, "/local/v2/workouts": Fixtures.workouts])
        let config = try DesktopConfig(protocolName: "oha-desktop-read-v2", origin: "http://127.0.0.1:18789", token: Fixtures.token)
        let model = WorkspaceModel(clientProvider: { DesktopClient(config: config, transport: transport) })
        model.section = .workouts
        model.setWorkoutType("rowing")
        model.setRange(.fortnight)
        await model.refresh()
        XCTAssertEqual(model.workoutType, "rowing")
        XCTAssertEqual(model.workoutTypes.filter { $0 == "rowing" }.count, 1)
        XCTAssertTrue(model.visibleWorkouts.isEmpty)
        let requests = await transport.requests
        let url = try XCTUnwrap(requests.last?.url)
        let parameters = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertTrue(parameters.contains(URLQueryItem(name: "workout_type", value: "rowing")))
    }
}

private actor DelayedSleepTransport: DesktopTransport {
    private var blocked: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        if url.path == "/local/v2/members" {
            return (Data(), try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)))
        }
        let date = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "date" }?.value
        if date == "2026-11-28" {
            await withCheckedContinuation { continuation in
                blocked = continuation
                observer?.resume()
                observer = nil
            }
        }
        let text = url.path == "/local/v2/status"
            ? Fixtures.status
            : Fixtures.sleep.replacingOccurrences(of: "2026-11-29", with: date ?? "2026-11-29")
        return (Fixtures.data(text), try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
    }

    func waitForRequest() async {
        if blocked == nil { await withCheckedContinuation { observer = $0 } }
    }

    func releaseRequest() {
        blocked?.resume()
        blocked = nil
    }
}

private actor SelectionTransport: DesktopTransport {
    let blockPath: String?
    let shouldFail: @Sendable (String, [String: String]) -> Bool
    private var blockedRequest: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?
    private var blockedOnce = false

    init(blockPath: String? = nil, shouldFail: @escaping @Sendable (String, [String: String]) -> Bool = { _, _ in false }) {
        self.blockPath = blockPath
        self.shouldFail = shouldFail
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        if url.path == "/local/v2/members" {
            return (Data(), try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)))
        }
        let path = url.path
        let query = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .compactMap { item in item.value.map { (item.name, $0) } })
        let isFortnight = query["from"] == "2026-11-16"
        if path == blockPath, isFortnight, !blockedOnce {
            blockedOnce = true
            await withCheckedContinuation { continuation in
                blockedRequest = continuation
                observer?.resume()
                observer = nil
            }
        }
        let date = query["date"] ?? "2026-11-29"
        let text: String
        let code: Int
        if shouldFail(path, query) {
            text = #"{"error":"response_too_large"}"#
            code = 503
        } else {
            code = 200
            switch path {
            case "/local/v2/status": text = Fixtures.status
            case "/local/v2/overview": text = Fixtures.overview.replacingOccurrences(of: "2026-11-29", with: date)
            case "/local/v2/sleep/segments": text = Fixtures.sleep.replacingOccurrences(of: "2026-11-29", with: date)
            case "/local/v2/metrics/catalog": text = Fixtures.catalog
            case "/local/v2/metrics/steps/trend": text = Fixtures.trend
            case "/local/v2/metrics/steps/samples": text = Fixtures.samples
            case "/local/v2/workouts":
                if isFortnight {
                    text = #"{"available_types":[],"items":[],"limit":50,"has_more":false}"#
                } else {
                    var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Fixtures.data(Fixtures.workouts)) as? [String: Any])
                    object["available_types"] = ["running", "", "  ", "bad\tkey", String(repeating: "中", count: 80), String(repeating: "中", count: 81)]
                    text = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
                }
            default: throw DesktopError.invalidResponse
            }
        }
        return (Fixtures.data(text), try XCTUnwrap(HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)))
    }

    func waitForBlockedRequest() async {
        if blockedRequest == nil { await withCheckedContinuation { observer = $0 } }
    }

    func releaseRequest() {
        blockedRequest?.resume()
        blockedRequest = nil
    }
}

final class PolishPresentationTests: XCTestCase {
    func testWorkoutLabelsUseNamedAliasesAndAppleRawValues() {
        let labels = [
            "running": "跑步", "walking": "步行", "cycling": "骑行", "swimming": "游泳",
            "hiking": "徒步", "yoga": "瑜伽", "traditional_strength_training": "传统力量训练",
            "functional_strength_training": "功能性力量训练", "high_intensity_interval_training": "高强度间歇训练",
            "elliptical": "椭圆机", "rowing": "划船", "stair_climbing": "楼梯机",
            "outdoor_running": "户外跑步", "indoor_running": "室内跑步", "outdoor_cycling": "户外骑行",
            "indoor_cycling": "室内骑行", "core_training": "核心训练", "pilates": "普拉提",
            "cooldown": "放松拉伸", "flexibility": "柔韧训练", "mixed_cardio": "混合有氧",
            "mind_and_body": "身心训练", "jump_rope": "跳绳", "badminton": "羽毛球",
            "table_tennis": "乒乓球", "tennis": "网球", "basketball": "篮球", "soccer": "足球",
            "dance": "舞蹈", "cross_training": "交叉训练", "strength": "力量训练",
            "healthkit_activity_29": "身心训练", "healthkit_activity_30": "混合代谢有氧",
            "healthkit_activity_33": "热身与恢复", "healthkit_activity_44": "楼梯机",
            "healthkit_activity_68": "爬楼", "healthkit_activity_75": "飞盘运动",
            "healthkit_activity_65": "踢拳", "healthkit_activity_79": "匹克球", "healthkit_activity_82": "多项目运动",
            "healthkit_activity_3000": "其他训练", "healthkit_activity_999": "运动记录 #999"
        ]
        for (type, label) in labels { XCTAssertEqual(WorkoutTypeLabel.text(for: type), label, type) }
        let unknown = ["healthkit_activity_901", "healthkit_activity_902", "future_workout", "future-workout"]
        let fallbacks = unknown.map(WorkoutTypeLabel.text(for:))
        XCTAssertEqual(Set(fallbacks).count, unknown.count)
        XCTAssertTrue(fallbacks.allSatisfy { $0.hasPrefix("运动记录") })
    }

    func testSleepBreakdownSeparatesOverlappingCategories() throws {
        let stages = try WireJSON.decode(StageMinutes.self, from: Fixtures.data(
            #"{"awake":10,"deep":80,"core":200,"rem":30,"asleep":350,"in_bed":450,"unknown":20}"#
        ))
        let structure = stages.structure
        XCTAssertEqual(structure.parts.map(\.stage), [.deep, .core, .rem, .awake])
        XCTAssertEqual(structure.parts.map(\.minutes), [80, 200, 30, 10])
        XCTAssertEqual(structure.unclassifiedMinutes, 350)
        let asleepOnly = try WireJSON.decode(StageMinutes.self, from: Fixtures.data(#"{"asleep":90,"in_bed":120,"unknown":3}"#))
        XCTAssertEqual(asleepOnly.structure.parts.map(\.stage), [.asleep])
        XCTAssertNil(asleepOnly.structure.unclassifiedMinutes)
        XCTAssertEqual(DesktopDisplay.duration(minutes: 450), "7 小时 30 分")
        XCTAssertEqual(DesktopDisplay.duration(minutes: 60), "1 小时")
        XCTAssertEqual(DesktopDisplay.duration(minutes: 42.5), "42.5 分钟")
    }

    func testSleepTimelineCountsConcurrentRecordsOfSameStageAndKeepsCompactTicks() throws {
        func interval(id: String, stage: String, start: String, end: String, deleted: Bool = false) throws -> SleepTimelineInterval? {
            let row = try WireJSON.decode(SleepSegmentRow.self, from: Fixtures.data(
                #"{"row_cursor_id":"\#(id)","stage":"\#(stage)","start_time_utc":"2026-11-29T\#(start)Z","end_time_utc":"2026-11-29T\#(end)Z","start_time_local":"2026-11-29T22:00:00+08:00","end_time_local":"2026-11-30T01:00:00+08:00","duration_minutes":180,"attributed_local_date":"2026-11-30","is_deleted":\#(deleted)}"#
            ))
            return SleepTimelineInterval(row)
        }
        let intervals = try [
            interval(id: "first", stage: "deep", start: "14:00:00", end: "17:00:00"),
            interval(id: "second", stage: "deep", start: "15:00:00", end: "17:00:00"),
            interval(id: "other", stage: "core", start: "15:00:00", end: "17:00:00"),
            interval(id: "deleted", stage: "deep", start: "15:00:00", end: "17:00:00", deleted: true),
        ].compactMap { $0 }
        let first = try XCTUnwrap(intervals.first)
        let midnight = try XCTUnwrap(DesktopDisplay.instant("2026-11-29T16:00:00Z"))
        let last = first.end
        let hit = try XCTUnwrap(SleepTimelineInterval.hit(in: intervals, at: midnight, stageLabel: "深睡"))
        XCTAssertEqual(hit.first.id, "first")
        XCTAssertEqual(hit.count, 2)
        XCTAssertEqual(hit.overlapNote, "（含 2 条重叠记录，详见下方明细）")
        XCTAssertNil(SleepTimelineInterval.hit(in: intervals, at: last, stageLabel: "深睡"))
        let zone = try XCTUnwrap(first.timeZone)
        XCTAssertEqual(SleepTimelineInterval.axisLabel(midnight, first: first.start, timeZone: zone), "次日 00:00")
        XCTAssertEqual(SleepTimelineInterval.axisLabel(last, first: first.start, timeZone: zone), "01:00")
    }

    func testWorkoutWithoutDistanceHasNoDistanceLabel() throws {
        let workouts = try WireJSON.decode(WorkoutsResponse.self, from: Fixtures.data(Fixtures.workouts))
        let workout = try XCTUnwrap(workouts.items.first)
        XCTAssertNil(workout.distanceLabel)
        XCTAssertEqual(workout.displayType, WorkoutTypeLabel.text(for: workout.workoutType))
    }

    func testChartScaleIncludesExtremaAndZeroForSmallValues() throws {
        let positive = #"{"local_date":"2026-11-25","state":"positive","value":0.004,"min_value":0.001,"max_value":0.008,"sample_count":2}"#
        let zero = #"{"local_date":"2026-11-26","state":"natural_zero","value":0,"sample_count":1}"#
        let negativeRange = #"{"local_date":"2026-11-27","state":"positive","value":-0.004,"min_value":-0.03,"max_value":-0.001,"sample_count":2}"#
        let other = #"{"local_date":"2026-11-28","state":"positive","value":0.02,"sample_count":1}"#
        let negative = #"{"local_date":"2026-11-29","state":"positive","value":-0.004,"sample_count":1}"#
        let missing = #"{"local_date":"2026-11-30","state":"missing","sample_count":0}"#

        func domain(_ rows: String...) throws -> ClosedRange<Double> {
            let data = Fixtures.data("[" + rows.joined(separator: ",") + "]")
            let wire = try WireJSON.decode([TrendPoint].self, from: data)
            return ChartSeries.yDomain(for: ChartSeries.points(from: wire))
        }
        XCTAssertEqual(try domain(positive, zero).upperBound, 0.0096, accuracy: 0.000001)
        let mixed = try domain(negativeRange, other)
        XCTAssertEqual(mixed.lowerBound, -0.036, accuracy: 0.000001)
        XCTAssertEqual(mixed.upperBound, 0.024, accuracy: 0.000001)
        XCTAssertEqual(try domain(negativeRange).upperBound, 0)
        let belowZero = try domain(negative, missing)
        XCTAssertEqual(belowZero.lowerBound, -0.0048, accuracy: 0.000001)
        XCTAssertEqual(belowZero.upperBound, 0)
        XCTAssertEqual(try domain(), 0...1)
        XCTAssertEqual(try domain(zero), 0...1)
        XCTAssertEqual(try domain(missing), 0...1)
        XCTAssertEqual(ChartSeries.barWidth(plotWidth: 600, pointCount: 1), 36)
        XCTAssertEqual(ChartSeries.barWidth(plotWidth: 200, pointCount: 20), 5.2, accuracy: 0.0001)
        XCTAssertEqual(DesktopDisplay.number(0.004), "< 0.01")
        XCTAssertEqual(DesktopDisplay.number(-0.004), "> -0.01")
        XCTAssertEqual(DesktopDisplay.number(0), "0")
        XCTAssertEqual(DesktopDisplay.number(-0.0), "0")
    }

    func testChartOrdersLeapDayAndBreaksAtInvalidOrDuplicateDates() {
        let dates = ["2024-03-01", "2024-02-28", "2024-02-29", "2024-03-02", "2024-03-02",
                     "2024-03-32", "2024-04-01", "2024-04-02"]
        let wire = dates.enumerated().map { index, date in
            TrendPoint(localDate: date, state: .positive, value: Double(index), minValue: nil, maxValue: nil,
                       sampleCount: 1, confidence: nil)
        }
        let chart = ChartPresentation(points: ChartSeries.points(from: wire))
        XCTAssertEqual(chart.points.map(\.localDate), dates.sorted())
        XCTAssertEqual(chart.points.map(\.lineSegment), [0, 0, 0, 0, 1, 2, 3, 3])
        XCTAssertEqual(chart.axisDates, ["2024-02-28", "2024-03-01", "2024-03-02", "2024-04-01", "2024-04-02"])
        XCTAssertEqual(chart.byDate["2024-03-02"]?.metric.value, 4)
        XCTAssertTrue(chart.summary.contains("8 条样本"))
    }

    func testFirstAndLastDaysAndProlepticCalendar() {
        XCTAssertNil(LocalDay.adding(-1, to: "0001-01-01"))
        XCTAssertNil(LocalDay.adding(1, to: "9999-12-31"))
        for invalid in ["2026-02-30", "1900-02-29", "1500-02-29", "0000-12-31", "10000-01-01", "2024-13-01",
                        "2024-00-01", "2024-01-00", "2024-1-01", "+123-01-01", "2024-+1-01", "2024-01-０１", "2024-01-01\n"] {
            XCTAssertNil(LocalDay.adding(1, to: invalid), invalid)
        }
        XCTAssertEqual(LocalDay.adding(1, to: "2000-02-28"), "2000-02-29")
        XCTAssertEqual(LocalDay.adding(1, to: "1900-02-28"), "1900-03-01")
        XCTAssertEqual(LocalDay.adding(1, to: "0001-01-01"), "0001-01-02")
        XCTAssertEqual(LocalDay.adding(1, to: "1582-10-09"), "1582-10-10")
        XCTAssertEqual(LocalDay.distance("1582-10-04", "1582-10-15"), 11)
    }

    func testStrictTimestampAndRecordedTimeRequireFullValidInput() {
        let zone = TimeZone(secondsFromGMT: 0)!
        let invalid = ["2026-02-30T12:00:00Z", "2026-02-29T12:00:00Z", "2024-02-29T12:00:00Z trailing",
                       "2024-02-29T12:00:00+08:00\n", "2024-02-29T24:00:00Z", "2024-02-29T12:60:00Z",
                       "2024-02-29T12:00:60Z", "2024-02-29T12:00:00+08:60", "2024-02-29T12:00:00",
                       "0000-12-31T12:00:00Z", "REVIEW_SENTINEL"]
        for value in invalid {
            XCTAssertNil(DesktopDisplay.instant(value), value)
            XCTAssertEqual(DesktopDisplay.localTime(value, timeZone: zone), "—", value)
            XCTAssertEqual(DesktopDisplay.recordedTime(value), "—", value)
        }
        XCTAssertEqual(DesktopDisplay.recordedTime(nil), "—")
        XCTAssertEqual(DesktopDisplay.recordedTime("2024-02-29T12:10:00.75+08:00"), "2024-02-29 12:10")
        XCTAssertEqual(DesktopDisplay.recordedTime("2024-02-29T12:10:00Z"), "2024-02-29 12:10 UTC")
        XCTAssertEqual(DesktopDisplay.localTime("1582-10-10T00:00:00Z", timeZone: zone), "1582-10-10 00:00")
    }

    func testLocalTimestampUsesInstantAndExplicitTimeZone() {
        let zone = TimeZone(secondsFromGMT: 8 * 3600)!
        XCTAssertEqual(DesktopDisplay.localTime("2026-11-29T18:12:32.123Z", timeZone: zone), "2026-11-30 02:12")
        XCTAssertEqual(DesktopDisplay.localTime("2026-11-29T18:12:32+08:00", timeZone: zone, seconds: true), "2026-11-29 18:12:32")
        XCTAssertEqual(DesktopDisplay.localTime("invalid", timeZone: zone), "—")
    }

    func testSigningLabelsHandleTodayAndExpired() throws {
        for (days, severity, expected) in [(0, "warning", "不足 1 天"), (-1, "expired", "已过期"), (0, "expired", "已过期"), (2, "warning", "剩余 2 天")] {
            let profile = try WireJSON.decode(SigningProfileStatus.self, from: Fixtures.data(
                #"{"id":"mac","display_name":"Mac 签名","days_remaining":\#(days),"severity":"\#(severity)"}"#
            ))
            XCTAssertEqual(profile.remainingLabel, expected)
            XCTAssertEqual(profile.isExpired, days < 0 || severity == "expired")
        }
    }

    func testAuditAndQualityLabelsAreLocalized() throws {
        let audit = try WireJSON.decode(KeysetPage<AuditEventRow>.self, from: Fixtures.data(Fixtures.audit))
        let row = try XCTUnwrap(audit.items.first)
        XCTAssertEqual(row.actorLabel, "桌面端")
        XCTAssertEqual(row.actionLabel, "只读查询")
        XCTAssertEqual(row.resourceLabel, "运行状态")
        XCTAssertEqual(DesktopDisplay.qualityNote("缺少 active_energy_kcal、resting_heart_rate_bpm、steps"), "缺少 活动能量、静息心率、步数")
        XCTAssertEqual(DesktopDisplay.qualityNote("缺少 future_metric"), "部分指标缺失")
        XCTAssertEqual(DesktopDisplay.qualityNote("缺少 REVIEW:0123"), "部分指标缺失")
        XCTAssertEqual(DesktopDisplay.qualityNote("缺少 steps、0123"), "部分指标缺失")
        XCTAssertEqual(DesktopDisplay.qualityNote("原因 REVIEW_SENTINEL"), "含待核对项")
        XCTAssertEqual(DesktopDisplay.qualityNote("6789012"), "含待核对项")
    }
}
