import Foundation

public enum AgentScheduleSlot: String, Codable, CaseIterable, Identifiable, Sendable {
    case morningOutlook = "morning_outlook", eveningReview = "evening_review", weeklyReview = "weekly_review"
    public var id: String { rawValue }
    public var label: String {
        switch self { case .morningOutlook: "晨间展望"; case .eveningReview: "晚间复盘"; case .weeklyReview: "周复盘" }
    }
}

public enum AgentScheduleMissingDataAction: String, Codable, Sendable {
    case silent, remindOnce = "remind_once"
}

/// Uses WireJSON's snake-case decoding; writableFields is the sole POST projection.
public struct AgentScheduleConfig: Codable, Equatable, Sendable {
    public var enabled = false
    public var webhookId: String? = nil
    public var morningEnabled = true
    public var morningStartLocal = "07:00", morningEndLocal = "10:30", morningLateCutoffLocal = "11:00"
    public var eveningEnabled = true
    public var eveningStartLocal = "21:30", eveningEndLocal = "22:00", eveningLateCutoffLocal = "22:15"
    public var weeklyMondayEnabled = true
    public var quietStartLocal = "22:30", quietEndLocal = "07:00"
    public var missingDataAction: AgentScheduleMissingDataAction = .silent
    public private(set) var updatedAt: String? = nil
    public init() {}

    public var writableFields: [String: JSONValue] {
        ["enabled": .bool(enabled), "webhook_id": webhookId.map(JSONValue.string) ?? .null,
         "morning_enabled": .bool(morningEnabled), "morning_start_local": .string(morningStartLocal),
         "morning_end_local": .string(morningEndLocal), "morning_late_cutoff_local": .string(morningLateCutoffLocal),
         "evening_enabled": .bool(eveningEnabled), "evening_start_local": .string(eveningStartLocal),
         "evening_end_local": .string(eveningEndLocal), "evening_late_cutoff_local": .string(eveningLateCutoffLocal),
         "weekly_monday_enabled": .bool(weeklyMondayEnabled), "quiet_start_local": .string(quietStartLocal),
         "quiet_end_local": .string(quietEndLocal), "missing_data_action": .string(missingDataAction.rawValue)]
    }
    public func encode(to encoder: Encoder) throws {
        var fields = writableFields
        fields["updated_at"] = updatedAt.map(JSONValue.string) ?? .null
        try fields.encode(to: encoder)
    }
    public var requiredEventTypes: [String] {
        var result: [FamilyWebhookEvent] = []
        if morningEnabled { result.append(.morningOutlookDue) }
        if eveningEnabled { result.append(.eveningReviewDue) }
        if weeklyMondayEnabled { result.append(.weeklyReviewDue) }
        if missingDataAction == .remindOnce {
            if morningEnabled { result.append(.morningSyncReminderDue) }
            if eveningEnabled { result.append(.eveningSyncReminderDue) }
        }
        return result.map(\.rawValue).sorted()
    }
}

public struct AgentScheduleSnapshot: Codable, Equatable, Sendable {
    public let memberId: String, timezone: String
    public var schedule: AgentScheduleConfig
    public let availableWebhooks: [AgentScheduleWebhookOption]
    public var recentRuns: [AgentScheduleRun]
}

public struct AgentScheduleSaveResponse: Codable, Equatable, Sendable {
    public let memberId: String, timezone: String, schedule: AgentScheduleConfig
}

public struct AgentScheduleWebhookOption: Codable, Equatable, Identifiable, Sendable {
    public var id: String { webhookId }
    public let webhookId: String, label: String, targetUrl: String
    public let enabled: Bool, signed: Bool
    public let eventTypes: [String], requiredEventTypes: [String], missingEventTypes: [String]
    public let compatible: Bool
    public func missingEvents(for config: AgentScheduleConfig) -> [String] {
        config.requiredEventTypes.filter { !eventTypes.contains($0) }
    }
}

public enum AgentScheduleDeliveryState: String, Codable, CaseIterable, Sendable {
    case queued, delivered, archived, failed, expired, missedWindow = "missed_window", cancelled
    public var label: String {
        switch self {
        case .queued: "等待收敛或等待投递"
        case .delivered: "接收端已受理（HTTP 2xx），等待归档"
        case .archived: "已归档"
        case .failed: "投递失败"
        case .expired: "已过发送截止；今日名额保留，不补发"
        case .missedWindow: "窗口内未满足条件或运行时未在线；今日不补发"
        case .cancelled: "已取消"
        }
    }
}

public struct AgentScheduleRun: Codable, Equatable, Identifiable, Sendable {
    public var id: String { "\(localDate):\(scheduleSlot.rawValue)" }
    public let scheduleSlot: AgentScheduleSlot
    public let localDate: String, triggerKind: String
    public let deliveryState: AgentScheduleDeliveryState
    public let eventType: String, reason: String
    public let httpStatus: Int?
    public let recordId: String?
    public let eligibleAt: String, validUntil: String, updatedAt: String
    public var reasonLabel: String { AgentScheduleText.reason(reason) }
    public func encode(to encoder: Encoder) throws {
        try ["schedule_slot": JSONValue.string(scheduleSlot.rawValue), "local_date": .string(localDate),
             "trigger_kind": .string(triggerKind), "delivery_state": .string(deliveryState.rawValue),
             "event_type": .string(eventType), "reason": .string(reason),
             "http_status": httpStatus.map { .integer(Int64($0)) } ?? .null,
             "record_id": recordId.map(JSONValue.string) ?? .null, "eligible_at": .string(eligibleAt),
             "valid_until": .string(validUntil), "updated_at": .string(updatedAt)].encode(to: encoder)
    }
}

public struct AgentSchedulePreview: Codable, Equatable, Sendable {
    public struct DataReadiness: Codable, Equatable, Sendable {
        public let hasSleepToday: Bool, hasRecoveryToday: Bool, hasActivityToday: Bool, hasWeeklyData: Bool
        public let inWindow: Bool, inQuietHours: Bool, alreadyRanToday: Bool
        public var rows: [(String, Bool)] {
            [("今日睡眠", hasSleepToday), ("今日恢复", hasRecoveryToday), ("今日活动", hasActivityToday),
             ("上周数据", hasWeeklyData), ("有效时间窗内", inWindow), ("静默时段内", inQuietHours), ("今日名额已占用", alreadyRanToday)]
        }
    }
    public let localDate: String, timezone: String
    public let slot: AgentScheduleSlot
    public let wouldTrigger: Bool
    public let plannedEventTypes: [String]
    public let reason: String
    public let dataReadiness: DataReadiness
}

public struct AgentScheduleRunResponse: Codable, Equatable, Sendable {
    public let memberId: String, localDate: String, timezone: String, eventId: String, eventType: String
    public let eventTypes: [String], runs: [AgentScheduleRun]
}

public struct AgentScheduleSaveError: Error, Codable, Equatable, LocalizedError, Sendable {
    public let error: String
    public let field: String?
    public let missingEventTypes: [String]?
    public var errorDescription: String? {
        switch error {
        case "schedule_invalid_time_window": "时间格式或顺序无效：\(AgentScheduleText.field(field ?? ""))。须满足开始 < 截止 < 最迟补触，静默起止不能相同。"
        case "schedule_webhook_events_missing": "目标缺少事件：\((missingEventTypes ?? []).map(AgentScheduleText.event).joined(separator: "、"))。请前往家庭与管控修复。"
        default: AgentScheduleText.reason(error)
        }
    }
}

public struct AgentScheduleRunConflict: Error, Codable, Equatable, LocalizedError, Sendable {
    public let error: String
    public let scheduleSlot: AgentScheduleSlot?
    public let localDate: String?, recordId: String?
    public let deliveryState: AgentScheduleDeliveryState?
    public func encode(to encoder: Encoder) throws {
        var fields: [String: JSONValue] = ["error": .string(error)]
        if let slot = scheduleSlot { fields["schedule_slot"] = .string(slot.rawValue) }
        if let date = localDate { fields["local_date"] = .string(date) }
        if let state = deliveryState { fields["delivery_state"] = .string(state.rawValue) }
        if error == "schedule_slot_already_used" { fields["record_id"] = recordId.map(JSONValue.string) ?? .null }
        try fields.encode(to: encoder)
    }
    public var errorDescription: String? {
        if error == "schedule_slot_already_used" {
            return "\(localDate ?? "今日")\(scheduleSlot?.label ?? "该槽位")名额已占用：\(deliveryState?.label ?? "请刷新状态")。"
        }
        return AgentScheduleText.reason(error)
    }
}

public enum AgentScheduleText {
    public static func runConfirmation(slot: AgentScheduleSlot, config: AgentScheduleConfig) -> String {
        let message = "这是一次真实投递，将占用今日该槽位名额并可能触发外部 Agent 触达。槽位：\(slot.label)。"
        if config.morningEnabled && config.weeklyMondayEnabled && slot != .eveningReview {
            return message + "周一合并开启时，本次真实投递将同时占用今日晨间展望与周复盘两个槽位名额，并通过同一次投递触达。"
        }
        return message
    }
    public static func event(_ value: String) -> String { FamilyWebhookEvent(rawValue: value)?.label ?? value }
    public static func field(_ value: String) -> String {
        let names = ["morning_start_local": "晨间开始", "morning_end_local": "晨间截止", "morning_late_cutoff_local": "晨间最迟补触",
                     "evening_start_local": "晚间开始", "evening_end_local": "晚间截止", "evening_late_cutoff_local": "晚间最迟补触",
                     "quiet_start_local": "静默开始", "quiet_end_local": "静默结束"]
        return names[value] ?? "时间字段"
    }
    public static func reason(_ value: String) -> String {
        switch value {
        case "schedule_disabled": "每日协作任务已关闭"
        case "slot_disabled", "schedule_slot_disabled": "该槽位已关闭"
        case "not_monday", "schedule_not_monday": "仅在周一执行周复盘"
        case "webhook_unavailable", "schedule_webhook_unavailable": "签名 Webhook 不可用，请前往家庭与管控配置"
        case "webhook_events_missing", "schedule_webhook_events_missing": "Webhook 缺少所需定时协作事件"
        case "quiet_hours", "schedule_quiet_hours": "当前处于静默时段，静默优先，不投递"
        case "already_ran_today", "schedule_slot_already_used": "今日该槽位名额已占用"
        case "missed_window": "已错过有效窗口，今日不补发"
        case "outside_window": "当前不在有效时间窗内"
        case "waiting_for_data": "等待所需数据"
        case "settling": "等待固定 120 秒收敛"
        case "morning_ready": "晨间数据已就绪"
        case "morning_partial", "morning_cutoff_partial": "晨间截止，按已有数据生成并说明缺项"
        case "evening_ready", "evening_updated": "晚间窗内活动数据已更新"
        case "evening_partial", "evening_cutoff_partial", "evening_snapshot": "晚间截止，按已有活动数据生成"
        case "weekly_ready": "上周数据已就绪"
        case "weekly_merged": "周一与晨间合并，单条事件、单次触达"
        case "missing_data_reminder", "morning_missing_data", "evening_missing_data": "缺少数据，截止时提醒一次并占用今日名额"
        case "manual_test": "显式试运行，已请求真实投递并占用今日名额"
        case "receiver_ignored": "接收端忽略了事件；请核对 Hermes 订阅包含 batch 及所需原子事件，修复后在截止前、非静默时显式试运行"
        case "delivery_failed": "Webhook 投递失败"
        case "window_expired", "schedule_window_expired": "已过发送截止，不能投递"
        case "webhook_changed": "Webhook 已修改，旧待发任务已取消"
        case "configuration_changed": "配置已更改，旧待发任务已取消"
        case "member_unavailable": "成员不可用"
        case "schedule_no_slots_enabled": "请至少开启一个业务槽位"
        case "schedule_webhook_required": "请选择签名 Webhook"
        case "paused_key": "加密仓库密钥访问已暂停；配置草稿已保留"
        case "local_storage_unavailable": "本机存储或运行时暂不可用；配置草稿已保留"
        case "busy", "rate_limited": "请求繁忙，请稍后重试；配置草稿已保留"
        case "unauthorized", "forbidden": "本机服务拒绝授权，请核对桌面凭据"
        case "not_found": "成员已不可用，请刷新成员目录"
        case "schedule_trigger_mismatch": "归档关联与当前任务不匹配"
        case "invalid_request": "提交内容不符合接口要求，请核对配置"
        default: "执行原因：\(value)"
        }
    }
}
