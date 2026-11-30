import Foundation

/// Use the server's merged statistics; raw overlapping segments are never summed for speech.
public enum SleepAccessibilitySummary {
    public static func text(for sleep: SleepResponse) -> String {
        let validSegments = sleep.segments.filter { !$0.isDeleted }
        func duration(_ minutes: Double?) -> String {
            guard !validSegments.isEmpty, let minutes else { return "未记录，暂无数据" }
            if minutes == 0 { return "0 分钟，实测为 0" }
            return minutes.formatted(.number.precision(.fractionLength(0...2)).locale(Locale(identifier: "zh_CN"))) + " 分钟"
        }
        let stages = SleepStage.allCases.map { stage in
            "\(stage.label)：\(duration(sleep.summary.stageMinutes.value(stage)))"
        }.joined(separator: "；")
        let asleepTotal = sleep.summary.state == .missing ? nil : sleep.summary.asleepTotalMinutes
        return "睡眠分期时间轴，共 \(validSegments.count) 条有效分段记录。实际睡眠：\(duration(asleepTotal))。\(stages)。"
    }
}
