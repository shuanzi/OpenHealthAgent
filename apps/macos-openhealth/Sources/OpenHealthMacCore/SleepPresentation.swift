import Foundation

public struct SleepStructure {
    public let parts: [(stage: SleepStage, minutes: Double)]
    public let unclassifiedMinutes: Double?

    public static let note = "不含重叠的卧床时长；实际睡眠总计以服务端区间合并去重为准。"

    init(minutes: (SleepStage) -> Double?) {
        let detailed = [SleepStage.deep, .core, .rem].compactMap { stage in
            minutes(stage).flatMap { $0 > 0 ? (stage, $0) : nil }
        }
        let asleep = minutes(.asleep).flatMap { $0 > 0 ? $0 : nil }
        var parts = detailed
        if detailed.isEmpty, let asleep { parts.append((.asleep, asleep)) }
        if let awake = minutes(.awake), awake > 0 { parts.append((.awake, awake)) }
        self.parts = parts
        unclassifiedMinutes = detailed.isEmpty ? nil : asleep
    }
}

extension StageMinutes {
    public var structure: SleepStructure { SleepStructure(minutes: value) }
}

extension SleepStagesSummary {
    public var structure: SleepStructure {
        SleepStructure { stage in
            switch stage {
            case .deep: deepMin
            case .core: coreMin
            case .rem: remMin
            case .asleep: asleepMin
            case .awake: awakeMin
            case .inBed, .unknown: nil
            }
        }
    }
}

public struct SleepTimelineInterval: Identifiable {
    public var id: String { row.id }
    public let row: SleepSegmentRow
    public let start: Date
    public let end: Date

    public init?(_ row: SleepSegmentRow) {
        guard !row.isDeleted,
              let start = DesktopDisplay.instant(row.startTimeUtc),
              let end = DesktopDisplay.instant(row.endTimeUtc), start <= end else { return nil }
        self.row = row
        self.start = start
        self.end = end
    }

    public static func hit(
        in intervals: [Self], at time: Date, stageLabel: String
    ) -> SleepTimelineHit? {
        var first: SleepSegmentRow?
        var count = 0
        for interval in intervals where interval.row.stage.label == stageLabel && interval.start <= time && time < interval.end {
            if first == nil { first = interval.row }
            count += 1
        }
        guard let first else { return nil }
        return SleepTimelineHit(first: first, count: count)
    }

    public var timeZone: TimeZone? {
        let local = row.startTimeLocal
        if local.hasSuffix("Z") { return TimeZone(secondsFromGMT: 0) }
        let suffix = local.suffix(6)
        guard let sign = suffix.first, sign == "+" || sign == "-" else { return nil }
        let parts = suffix.dropFirst().split(separator: ":")
        guard parts.count == 2, let hours = Int(parts[0]), let minutes = Int(parts[1]) else { return nil }
        return TimeZone(secondsFromGMT: (sign == "-" ? -1 : 1) * (hours * 3600 + minutes * 60))
    }

    public static func axisLabel(_ date: Date, first: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let clock = calendar.dateComponents([.hour, .minute], from: date)
        let text = String(format: "%02d:%02d", clock.hour ?? 0, clock.minute ?? 0)
        if text == "00:00", calendar.startOfDay(for: date) > calendar.startOfDay(for: first) {
            return "次日 \(text)"
        }
        return text
    }
}

public struct SleepTimelineHit: Equatable {
    public let first: SleepSegmentRow
    public let count: Int

    public var overlapNote: String {
        count > 1 ? "（含 \(count) 条重叠记录，详见下方明细）" : ""
    }
}
