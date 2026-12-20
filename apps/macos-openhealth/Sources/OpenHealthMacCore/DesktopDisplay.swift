import Foundation
import os

public enum DesktopDisplay {
    public static func number(_ value: Double) -> String {
        if value == 0 { return "0" }
        if value > 0 && value < 0.01 { return "< 0.01" }
        if value < 0 && value > -0.01 { return "> -0.01" }
        return value.formatted(.number.precision(.fractionLength(0...2)).locale(Locale(identifier: "zh_CN")))
    }

    public static func duration(minutes: Double) -> String {
        guard minutes >= 60 else { return "\(number(minutes)) 分钟" }
        let hours = (minutes / 60).rounded(.down)
        let remainder = minutes.truncatingRemainder(dividingBy: 60)
        if remainder == 0 { return "\(number(hours)) 小时" }
        if remainder >= 59.995 { return "\(number(hours + 1)) 小时" }
        return "\(number(hours)) 小时 \(number(remainder)) 分"
    }

    // Swift Regex is not Sendable. Keep the compiled pattern inside the lock, never the date conversion.
    private static let timestamp = OSAllocatedUnfairLock(
        uncheckedState: /([0-9]{4}-[0-9]{2}-[0-9]{2})T([01][0-9]|2[0-3]):([0-5][0-9]):([0-5][0-9])(\.[0-9]+)?(Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])/
    )

    public static func instant(_ value: String) -> Date? {
        let match = timestamp.withLock { value.wholeMatch(of: $0)?.output }
        guard let (_, day, hours, minutes, seconds, fraction, zone) = match else { return nil }
        guard let midnight = LocalDay.utcMidnight(String(day)),
              let hour = Int(hours), let minute = Int(minutes), let second = Int(seconds) else { return nil }
        let fractionOfSecond = fraction.flatMap { Double("0\($0)") } ?? 0
        var offset = 0
        if zone != "Z", let hours = Int(zone.dropFirst().prefix(2)), let minutes = Int(zone.suffix(2)) {
            offset = (zone.first == "-" ? -1 : 1) * (hours * 3600 + minutes * 60)
        }
        return midnight.addingTimeInterval(Double(hour * 3600 + minute * 60 + second - offset) + fractionOfSecond)
    }

    public static func localTime(
        _ value: String?, timeZone: TimeZone = .autoupdatingCurrent, seconds: Bool = false
    ) -> String {
        guard let value, let date = instant(value) else { return "—" }
        let format = seconds ? "yyyy-MM-dd HH:mm:ss" : "yyyy-MM-dd HH:mm"
        return DesktopDateFormats.string(date, timeZone: timeZone, format: format)
    }

    public static func recordedTime(_ value: String?) -> String {
        guard let value, instant(value) != nil else { return "—" }
        // Record timestamps retain the wall clock supplied by the server.
        return String(value.prefix(16)).replacingOccurrences(of: "T", with: " ") + (value.hasSuffix("Z") ? " UTC" : "")
    }

    public static func qualityNote(_ note: String) -> String {
        let prefix = "缺少 "
        guard note.hasPrefix(prefix) else { return "含待核对项" }
        let keys = note.dropFirst(prefix.count).split(separator: "、", omittingEmptySubsequences: false)
        let labels = keys.compactMap { qualityMetrics[$0.trimmingCharacters(in: .whitespaces)] }
        guard !labels.isEmpty, labels.count == keys.count else { return "部分指标缺失" }
        return "缺少 " + labels.joined(separator: "、")
    }

    private static let qualityMetrics: [String: String] = [
        "steps": "步数", "sleep_hours": "实际睡眠", "resting_heart_rate_bpm": "静息心率",
        "active_energy_kcal": "活动能量", "exercise_minutes": "锻炼时长", "workout_count": "体能训练",
        "walking_running_distance_m": "步行与跑步距离", "stand_hours": "站立时长", "heart_rate_bpm": "心率",
        "hrv_ms": "心率变异性", "vo2_max_ml_kg_min": "最大摄氧量", "walking_heart_rate_avg_bpm": "步行平均心率",
        "body_mass_kg": "体重", "bmi": "身体质量指数", "body_fat_percentage": "体脂率"
    ]
}

extension AuditEventRow {
    public var actorLabel: String {
        switch actor {
        case "desktop_read": "桌面端"
        case "relay_worker": "本地同步"
        case "mac_owner", "mac-owner", "owner": "本机服务"
        case "mac_admin": "本机管理"
        case "agent-token", "agent_token": "Personal Agent"
        default: "其他执行者"
        }
    }

    public var actionLabel: String {
        switch action {
        case "read": "只读查询"
        case "batch.commit", "relay.batch.commit": "批次入库"
        case "receipt.post", "relay.receipt.post": "回执发布"
        case "result.publish", "relay.result.publish": "结果发布"
        case "relay.result.prepare": "结果准备"
        case "worker.task.claim": "领取任务"
        case "worker.task.complete": "任务完成"
        case "worker.task.release": "释放任务"
        case "desktop.token.issue": "签发桌面凭据"
        case "desktop.token.rotate": "轮换桌面凭据"
        case "desktop.token.revoke": "撤销桌面凭据"
        case "relay.device.revoke": "撤销设备配对"
        case "relay.credential.revoke": "撤销访问凭据"
        case "desktop.admin_token.issue": "签发桌面管理凭据"
        case "desktop.admin_token.rotate": "轮换桌面管理凭据"
        case "desktop.admin_token.revoke": "撤销桌面管理凭据"
        case "family.members.write": "保存家庭成员"
        case "family.members.delete": "受理家庭成员删除"
        case "family.members.delete_complete": "完成家庭成员删除"
        case "family.pairings.write": "提交设备配对"
        case "family.pairings.revoke": "受理配对撤销"
        case "family.pairings.enroll.active": "激活设备配对"
        case "family.pairings.enroll.revoked", "family.pairings.revoke.revoked": "撤销设备配对"
        case "family.pairings.enroll.failed": "设备配对失败"
        case "family.pairings.revoke.failed": "配对撤销失败"
        case "family.agent-tokens.write": "管理 Agent 凭据"
        case "family.agent-tokens.revoke": "撤销 Agent 凭据"
        case "family.webhooks.write": "保存 Webhook"
        case "family.webhooks.delete": "删除 Webhook"
        case "agent.webhook.delivered": "Webhook 已投递"
        case "agent.webhook.retry": "Webhook 等待重试"
        case "agent.webhook.failed": "Webhook 投递失败"
        case "agent.webhook.rejected": "Webhook 目标被拒绝"
        default: otherActionLabel
        }
    }

    private var otherActionLabel: String {
        if action.hasPrefix("family.") { return "家庭管理操作" }
        guard action.hasPrefix("agent.") else { return "其他操作" }
        let parts = action.split(separator: ".")
        guard parts.count == 3 else { return "Agent 调用" }
        let operation = switch parts[1] {
        case "profile", "get_member_profile": "查询成员资料"
        case "freshness", "get_sync_freshness": "查询同步新鲜度"
        case "brief-context", "get_daily_brief_context": "查询简报上下文"
        case "trends", "get_metric_trend": "查询指标趋势"
        case "sleep", "get_sleep_details": "查询睡眠分期"
        case "workouts", "list_workouts": "查询体能训练"
        case "samples", "get_metric_samples": "查询点级样本"
        case "write_member_record": "写入 Agent 记录"
        case "records" where parts[2] == "201": "创建 Agent 记录"
        case "records", "list_member_records": "访问 Agent 归档"
        case "mcp": "调用 MCP"
        default: "Agent 调用"
        }
        if let status = Int(parts[2]), status >= 400 { return operation + "失败" }
        return operation
    }

    public var resourceLabel: String {
        switch resourceType {
        case "status": "运行状态"
        case "audit": "审计日志"
        case "overview": "每日概览"
        case "days": "每日汇总"
        case "metrics": "指标数据"
        case "sleep": "睡眠分期"
        case "workouts": "体能训练"
        case "pipeline": "同步流水"
        case "members": "家庭成员"
        case "records": "Agent 归档"
        case "家庭管理", "Agent 通知", "Personal Agent": resourceType
        case "本机入库", "本机凭据", "本机任务", "本机结果", "A2 回执", "密文结果": resourceType
        default: "其他资源"
        }
    }
}
