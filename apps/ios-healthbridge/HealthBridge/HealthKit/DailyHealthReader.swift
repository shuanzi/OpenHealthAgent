import Foundation
import HealthKit

struct DailyMetric: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let value: Double?
    let unit: String
    var measuredAt: Date? = nil
    var minimum: Double? = nil
    var maximum: Double? = nil
}

struct DailyEvent: Identifiable, Equatable, Sendable {
    let id: String
    let date: Date
    let title: String
    let detail: String
    let group: HealthDataGroup
    var durationMinutes: Double? = nil
    var energyKcal: Double? = nil
    var distanceMeters: Double? = nil
}

struct DailyLocalRecords: Equatable, Sendable {
    let date: Date
    var readAt: Date
    var metrics: [HealthDataGroup: [DailyMetric]] = [:]
    var events: [DailyEvent] = []
    var failedGroups: Set<HealthDataGroup> = []
    var sleepStages: [String: Double] = [:]
    var restrictedGroups: Set<HealthDataGroup> = []
    var isSynthetic = false
}

protocol DailyHealthReading: Sendable {
    func read(date: Date, groups: Set<HealthDataGroup>, calendar: Calendar) async throws -> DailyLocalRecords
}

enum DailyHealthDates {
    static func interval(for date: Date, calendar: Calendar) -> DateInterval {
        // Adding a day to a 01:00 DST start can include the next day's first hour.
        calendar.dateInterval(of: .day, for: date)!
    }

    static func mergedSeconds(_ intervals: [DateInterval]) -> Double {
        let sorted = intervals.filter { $0.duration > 0 }.sorted { $0.start < $1.start }
        guard var current = sorted.first else { return 0 }
        var result = 0.0
        for next in sorted.dropFirst() {
            if next.start <= current.end {
                current = DateInterval(start: current.start, end: max(current.end, next.end))
            } else {
                result += current.duration
                current = next
            }
        }
        return result + current.duration
    }

    static func window(now: Date = Date(), calendar: Calendar = .current) -> ClosedRange<Date> {
        let today = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: -59, to: today)!...now
    }

    private static let gregorian = Calendar(identifier: .gregorian)
    private static let isoDay: Date.FormatString = "\(year: .padded(4))-\(month: .twoDigits)-\(day: .twoDigits)"

    static func key(_ date: Date, calendar: Calendar = .current) -> String {
        date.formatted(.verbatim(isoDay, locale: Locale(identifier: "en_US_POSIX"),
                                 timeZone: calendar.timeZone, calendar: gregorian))
    }

    struct DisplayFormat {
        fileprivate let pattern: Date.FormatString
        static let day = Self(pattern: "\(day: .defaultDigits)")
        static let monthDay = Self(pattern: "\(month: .defaultDigits)月\(day: .defaultDigits)日")
        static let weekday = Self(pattern: "\(month: .defaultDigits)月\(day: .defaultDigits)日 \(weekday: .wide)")
        static let time = Self(pattern: "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)")
        static let dateTime = Self(pattern: "\(month: .defaultDigits)月\(day: .defaultDigits)日 \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)")
    }

    static func display(_ date: Date, format: DisplayFormat, timeZone: TimeZone = .current) -> String {
        date.formatted(.verbatim(format.pattern, locale: Locale(identifier: "zh_Hans_CN"),
                                 timeZone: timeZone, calendar: gregorian))
    }
}

/// Each request owns a query. Cancellation stops HealthKit and resumes its continuation once.
private final class DailyQueryState<Value>: @unchecked Sendable {
    let store: HKHealthStore
    private let lock = NSLock()
    private var query: HKQuery?
    private var continuation: CheckedContinuation<Value, Error>?
    private var stopped = false
    init(store: HKHealthStore) { self.store = store }
    func start(_ continuation: CheckedContinuation<Value, Error>, query: HKQuery) {
        lock.lock()
        if stopped {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation
        self.query = query
        // Serialize execute with cancel so a cancelled query cannot subsequently start.
        store.execute(query)
        lock.unlock()
    }
    func finish(_ result: Result<Value, Error>) {
        lock.lock()
        let pending = continuation
        continuation = nil
        query = nil
        stopped = true
        lock.unlock()
        pending?.resume(with: result)
    }
    func cancel() {
        lock.lock()
        stopped = true
        let pending = continuation
        let running = query
        continuation = nil
        query = nil
        lock.unlock()
        if let running { store.stop(running) }
        pending?.resume(throwing: CancellationError())
    }
}

final class DailyHealthKitReader: DailyHealthReading, @unchecked Sendable {
    private let store: HKHealthStore
    init(store: HKHealthStore = HKHealthStore()) { self.store = store }

    func read(date: Date, groups: Set<HealthDataGroup>, calendar: Calendar) async throws -> DailyLocalRecords {
        try Task.checkCancellation()
        let day = DailyHealthDates.interval(for: date, calendar: calendar)
        var result = DailyLocalRecords(date: day.start, readAt: Date())
        let types = Set<HKObjectType>(groups.flatMap { HealthDataCatalog.readTypes(for: $0) })
        let earliestDates = await HealthStoreAdapter(healthStore: store).earliestAuthorizedSampleDates(for: types)
        for group in groups {
            if HealthDataCatalog.readTypes(for: group).contains(where: { type in
                earliestDates[type].map { day.end <= $0 } ?? false
            }) { result.restrictedGroups.insert(group) }
        }
        var definitions: [(HKQuantityTypeIdentifier, String, String, HealthDataGroup, Bool)] = [
            (.stepCount, "步数", "步", .activity, true),
            (.activeEnergyBurned, "活动能量", "千卡", .activity, true),
            (.appleExerciseTime, "锻炼时间", "分钟", .activity, true),
            (.appleStandTime, "站立时间", "分钟", .activity, true),
            (.distanceWalkingRunning, "步行与跑步距离", "米", .activity, true),
            (.heartRate, "心率", "次/分", .heart, false),
            (.restingHeartRate, "静息心率", "次/分", .heart, false),
            (.heartRateVariabilitySDNN, "全天 HRV", "ms", .heart, false),
            (.vo2Max, "有氧适能", "ml/kg/min", .heart, false),
            (.walkingHeartRateAverage, "步行平均心率", "次/分", .heart, false),
            (.bodyMass, "体重", "kg", .body, false),
            (.bodyFatPercentage, "体脂率", "%", .body, false),
            (.bodyMassIndex, "BMI", "", .body, false),
            (.respiratoryRate, "呼吸频率", "次/分", .optionalEnhanced, false),
            (.oxygenSaturation, "血氧", "%", .optionalEnhanced, false),
            (.appleSleepingWristTemperature, "手腕温度", "℃", .optionalEnhanced, false),
            (.walkingSpeed, "步行速度", "m/s", .optionalEnhanced, false),
            (.appleWalkingSteadiness, "步行稳定性", "%", .optionalEnhanced, false),
            (.dietaryWater, "饮水量", "ml", .optionalEnhanced, true),
            (.dietaryCaffeine, "咖啡因", "mg", .optionalEnhanced, true)
        ]
        if #available(iOS 18.0, *) {
            definitions.append((.workoutEffortScore, "训练努力程度", "", .optionalEnhanced, false))
        }
        for (identifier, title, unit, group, cumulative) in definitions where groups.contains(group) {
            guard let type = HKQuantityType.quantityType(forIdentifier: identifier),
                  let definition = HealthDataCatalog.quantityMetric(forRawIdentifier: identifier.rawValue) else { continue }
            try Task.checkCancellation()
            let predicate = HKQuery.predicateForSamples(withStart: day.start, end: day.end, options: [.strictStartDate])
            do {
                if let earliest = earliestDates[type], day.end <= earliest {
                    result.restrictedGroups.insert(group)
                    continue
                }
                var metric = DailyMetric(id: definition.metricType, title: title, value: nil, unit: unit)
                if group == .body || identifier == .vo2Max || identifier == .dietaryWater || identifier == .dietaryCaffeine {
                    let values = try await samples(type: type, predicate: predicate)
                    let quantities = values.compactMap { $0 as? HKQuantitySample }
                    if cumulative {
                        // HealthKit statistics perform cumulative source handling. Samples are used only for timeline events.
                        metric = try await statistic(type: type, predicate: predicate, definition: definition,
                                                     title: title, unit: unit, cumulative: true)
                    } else if let latest = quantities.max(by: { $0.startDate < $1.startDate }) {
                        metric = DailyMetric(id: definition.metricType, title: title,
                            value: latest.quantity.doubleValue(for: definition.healthKitUnit) * definition.healthKitToServerMultiplier,
                            unit: unit, measuredAt: latest.startDate)
                    }
                    if group == .body || identifier == .dietaryWater || identifier == .dietaryCaffeine {
                        result.events += quantities.map {
                            DailyEvent(id: $0.uuid.uuidString, date: $0.startDate, title: title,
                                detail: Self.number($0.quantity.doubleValue(for: definition.healthKitUnit) * definition.healthKitToServerMultiplier) + " " + unit,
                                group: group)
                        }
                    }
                } else {
                    metric = try await statistic(type: type, predicate: predicate, definition: definition,
                                                 title: title, unit: unit, cumulative: cumulative)
                }
                result.metrics[group, default: []].append(metric)
            } catch is CancellationError { throw CancellationError() }
            catch { result.failedGroups.insert(group) }
        }
        if groups.contains(.sleep), let type = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) {
            do {
                let previousDay = calendar.startOfDay(for: day.start.addingTimeInterval(-1))
                // Both edges need context. Tonight's first stages can belong to tomorrow.
                let followingDay = DailyHealthDates.interval(for: day.end, calendar: calendar).end
                let predicate = HKQuery.predicateForSamples(withStart: previousDay, end: followingDay, options: [])
                let sleep = try await samples(type: type, predicate: predicate).compactMap { $0 as? HKCategorySample }
                Self.addSleep(sleep, day: day, to: &result)
            } catch is CancellationError { throw CancellationError() }
            catch { result.failedGroups.insert(.sleep) }
        }
        if groups.contains(.activity) {
            do {
                let predicate = HKQuery.predicateForSamples(withStart: day.start, end: day.end, options: [.strictStartDate])
                let workouts = try await samples(type: HKObjectType.workoutType(), predicate: predicate).compactMap { $0 as? HKWorkout }
                result.events += workouts.map { workout in
                    DailyEvent(id: workout.uuid.uuidString, date: workout.startDate, title: Self.workoutName(workout.workoutActivityType),
                        detail: "\(Self.number(workout.duration / 60)) 分钟", group: .activity,
                        durationMinutes: workout.duration / 60,
                        energyKcal: workout.statistics(for: HKQuantityType(.activeEnergyBurned))?.sumQuantity()?.doubleValue(for: .kilocalorie()),
                        distanceMeters: workout.totalDistance?.doubleValue(for: .meter()))
                }
                result.metrics[.activity, default: []].append(DailyMetric(id: "workouts", title: "体能训练", value: workouts.isEmpty ? nil : Double(workouts.count), unit: "次"))
            } catch is CancellationError { throw CancellationError() }
            catch { result.failedGroups.insert(.activity) }
        }
        if groups.contains(.optionalEnhanced), let type = HKObjectType.categoryType(forIdentifier: .mindfulSession) {
            do {
                let predicate = HKQuery.predicateForSamples(withStart: day.start, end: day.end, options: [.strictStartDate])
                let items = try await samples(type: type, predicate: predicate)
                result.metrics[.optionalEnhanced, default: []].append(DailyMetric(id: "mindful_minutes", title: "正念", value: items.isEmpty ? nil : items.reduce(0) { $0 + $1.endDate.timeIntervalSince($1.startDate) / 60 }, unit: "分钟"))
                result.events += items.map { .init(id: $0.uuid.uuidString, date: $0.startDate, title: "正念", detail: "\(Self.number($0.endDate.timeIntervalSince($0.startDate) / 60)) 分钟", group: .optionalEnhanced) }
            } catch is CancellationError { throw CancellationError() }
            catch { result.failedGroups.insert(.optionalEnhanced) }
        }
        try Task.checkCancellation()
        result.events.sort { $0.date < $1.date }
        result.readAt = Date()
        return result
    }

    private func samples(type: HKSampleType, predicate: NSPredicate) async throws -> [HKSample] {
        let state = DailyQueryState<[HKSample]>(store: store)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let query = HKSampleQuery(sampleType: type, predicate: predicate, limit: HKObjectQueryNoLimit,
                    sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)]) { _, samples, error in
                    if let error { state.finish(.failure(error)) } else { state.finish(.success(samples ?? [])) }
                }
                state.start(continuation, query: query)
            }
        } onCancel: { state.cancel() }
    }

    private func statistic(type: HKQuantityType, predicate: NSPredicate, definition: MetricDefinition,
                           title: String, unit: String, cumulative: Bool) async throws -> DailyMetric {
        let state = DailyQueryState<DailyMetric>(store: store)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let options: HKStatisticsOptions = cumulative ? .cumulativeSum : [.discreteAverage, .discreteMin, .discreteMax]
                let query = HKStatisticsQuery(quantityType: type, quantitySamplePredicate: predicate, options: options) { _, statistics, error in
                    if let error { state.finish(.failure(error)); return }
                    func convert(_ value: HKQuantity?) -> Double? {
                        value.map { $0.doubleValue(for: definition.healthKitUnit) * definition.healthKitToServerMultiplier }
                    }
                    let value = cumulative ? statistics?.sumQuantity() : statistics?.averageQuantity()
                    state.finish(.success(DailyMetric(id: definition.metricType, title: title, value: convert(value), unit: unit,
                        minimum: cumulative ? nil : convert(statistics?.minimumQuantity()), maximum: cumulative ? nil : convert(statistics?.maximumQuantity()))))
                }
                state.start(continuation, query: query)
            }
        } onCancel: { state.cancel() }
    }

    private struct SleepSpan {
        let value: Int
        let startDate: Date
        let endDate: Date

        init(_ sample: HKCategorySample) {
            // Match RFC3339TimestampFormatter: DateFormatter rounds to milliseconds
            // before emitting whole seconds. Even a fraction can cross the 90-minute gap.
            func uploadedTime(_ date: Date) -> Date {
                let milliseconds = (date.timeIntervalSince1970 * 1000).rounded()
                return Date(timeIntervalSince1970: floor(milliseconds / 1000))
            }
            value = sample.value
            startDate = uploadedTime(sample.startDate)
            endDate = uploadedTime(sample.endDate)
        }
    }

    private struct SleepSession {
        let start: Date
        var end: Date
        var samples: [SleepSpan]
    }

    static func addSleep(_ records: [HKCategorySample], day: DateInterval, to result: inout DailyLocalRecords) {
        // Use the same gap as the Mac's main sleep window. Awake and in-bed samples
        // cannot join separate sessions or add minutes to the asleep union.
        let samples = records.map(SleepSpan.init)
        var sessions: [SleepSession] = []
        for sample in samples.sorted(by: { $0.startDate < $1.startDate })
            where isAsleep(sample.value) && sample.endDate > sample.startDate {
            if let index = sessions.indices.last, sample.startDate.timeIntervalSince(sessions[index].end) <= 90 * 60 {
                sessions[index].end = max(sessions[index].end, sample.endDate)
                sessions[index].samples.append(sample)
            } else {
                sessions.append(SleepSession(start: sample.startDate, end: sample.endDate, samples: [sample]))
            }
        }
        func belongs(_ wake: Date) -> Bool { day.start <= wake && wake < day.end }
        let selected = sessions.filter { belongs($0.end) }
        let asleep = selected.flatMap(\.samples)
        let awake = samples.filter { sample in
            guard sample.value == HKCategoryValueSleepAnalysis.awake.rawValue, sample.endDate > sample.startDate else { return false }
            let session = sessions.last { $0.start < sample.endDate && sample.startDate < $0.end }
            return belongs(session?.end ?? sample.endDate)
        }
        let sleep = asleep + awake
        var seconds = 0.0
        for (index, session) in selected.enumerated() {
            let duration = DailyHealthDates.mergedSeconds(session.samples.map { .init(start: $0.startDate, end: $0.endDate) })
            seconds += duration
            result.events += [
                DailyEvent(id: "sleep-start-\(index)", date: session.start, title: "入睡", detail: "可见睡眠开始", group: .sleep),
                DailyEvent(id: "sleep-end-\(index)", date: session.end, title: "醒来",
                           detail: "实际睡眠 \(number(duration / 60)) 分钟", group: .sleep)
            ]
        }
        result.metrics[.sleep] = [DailyMetric(id: "sleep_minutes", title: "实际睡眠", value: asleep.isEmpty ? nil : seconds / 60, unit: "分钟")]
        let stages: [(Int, String)] = [(HKCategoryValueSleepAnalysis.asleepCore.rawValue, "核心"),
            (HKCategoryValueSleepAnalysis.asleepDeep.rawValue, "深睡"),
            (HKCategoryValueSleepAnalysis.asleepREM.rawValue, "快速眼动"),
            (HKCategoryValueSleepAnalysis.awake.rawValue, "清醒")]
        for (value, name) in stages {
            let pieces = sleep.filter { $0.value == value }
            if !pieces.isEmpty { result.sleepStages[name] = DailyHealthDates.mergedSeconds(pieces.map { .init(start: $0.startDate, end: $0.endDate) }) / 60 }
        }
        let stagedMinutes = ["核心", "深睡", "快速眼动"].compactMap { result.sleepStages[$0] }.reduce(0, +)
        let stagedIntervals = asleep.filter { $0.value != HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue }
            .map { DateInterval(start: $0.startDate, end: $0.endDate) }
        if stagedMinutes * 60 > DailyHealthDates.mergedSeconds(stagedIntervals) + 1 { result.sleepStages = [:] }
    }

    static func isAsleep(_ value: Int) -> Bool {
        [HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue, HKCategoryValueSleepAnalysis.asleepCore.rawValue,
         HKCategoryValueSleepAnalysis.asleepDeep.rawValue, HKCategoryValueSleepAnalysis.asleepREM.rawValue].contains(value)
    }
    static func number(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(0...1))) }
    static func workoutName(_ type: HKWorkoutActivityType) -> String {
        switch type {
        case .running: "跑步"
        case .walking: "步行"
        case .cycling: "骑行"
        case .swimming: "游泳"
        case .traditionalStrengthTraining, .functionalStrengthTraining: "力量训练"
        case .yoga: "瑜伽"
        default: "体能训练"
        }
    }
}

struct SyntheticDailyHealthReader: DailyHealthReading {
    func read(date: Date, groups: Set<HealthDataGroup>, calendar: Calendar) async throws -> DailyLocalRecords {
        try Task.checkCancellation()
        var value = DailyLocalRecords(date: calendar.startOfDay(for: date), readAt: Date(), isSynthetic: true)
        let data: [HealthDataGroup: [DailyMetric]] = [
            .activity: [.init(id: "steps", title: "步数", value: 8120, unit: "步"), .init(id: "active_energy_kcal", title: "活动能量", value: 420, unit: "千卡"), .init(id: "exercise_minutes", title: "锻炼时间", value: 42, unit: "分钟")],
            .sleep: [.init(id: "sleep_minutes", title: "实际睡眠", value: 442, unit: "分钟")],
            .heart: [.init(id: "resting_heart_rate_bpm", title: "静息心率", value: 56, unit: "次/分"), .init(id: "hrv_ms", title: "全天 HRV", value: 49, unit: "ms")],
            .body: [.init(id: "body_mass_kg", title: "体重", value: nil, unit: "kg")],
            .optionalEnhanced: [.init(id: "dietary_water_ml", title: "饮水量", value: 1650, unit: "ml")]
        ]
        value.metrics = data.filter { groups.contains($0.key) }
        if groups.contains(.sleep) { value.sleepStages = ["核心": 280, "深睡": 80, "快速眼动": 82] }
        if groups.contains(.activity), let time = calendar.date(bySettingHour: 8, minute: 0, second: 0, of: date) {
            value.events = [.init(id: "synthetic-workout", date: time, title: "步行", detail: "42 分钟 · 合成数据", group: .activity)]
        }
        return value
    }
}
