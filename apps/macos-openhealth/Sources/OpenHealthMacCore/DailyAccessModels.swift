import CoreGraphics
import CryptoKit
import Foundation

public enum DailyAccessOperation: String, Sendable {
    case offers, confirm, restrict, revoke, status
}

public struct DailyAccessScope: Codable, Equatable, Sendable {
    public static let groupNames = [("activity", "活动与训练"), ("body", "身体指标"), ("heart", "心率与体能"),
                                    ("optionalEnhanced", "生活记录"), ("sleep", "睡眠")]
    public static let allGroups = groupNames.map(\.0)
    public var groups: [String]
    public var days: Int
    public var briefs: Bool
    public var hideScores: Bool

    public init(groups: [String] = ["activity", "body", "heart", "sleep"], days: Int = 60,
                briefs: Bool = false, hideScores: Bool = false) {
        self.groups = groups.sorted()
        self.days = days
        self.briefs = briefs
        self.hideScores = hideScores
    }

    public var value: JSONValue {
        .object(["groups": .array(groups.sorted().map(JSONValue.string)), "days": .integer(Int64(days)),
                 "briefs": .bool(briefs), "hide_scores": .bool(hideScores)])
    }

    public var permitsBriefs: Bool { Set(groups) == Set(Self.allGroups) && !hideScores }
    public var isValid: Bool {
        !groups.isEmpty && groups == Array(Set(groups)).sorted() && Set(groups).isSubset(of: Set(Self.allGroups))
            && (1...60).contains(days) && (!briefs || permitsBriefs)
    }
    public var summary: String {
        let labels = Self.groupNames.filter { groups.contains($0.0) }.map(\.1).joined(separator: "、")
        return "近 \(days) 天 · \(labels) · \(hideScores ? "隐藏评分与依据" : "显示评分") · \(briefs ? "包含已归档简报" : "简报关闭")"
    }

    static func parse(_ value: JSONValue) throws -> Self {
        guard case .object(let fields) = value,
              Set(fields.keys) == ["groups", "days", "briefs", "hide_scores"],
              case .array(let values)? = fields["groups"],
              case .integer(let days)? = fields["days"], (1...60).contains(days),
              case .bool(let briefs)? = fields["briefs"], case .bool(let hide)? = fields["hide_scores"]
        else { throw DesktopAdminError.invalidDeviceResponse }
        let groups = try values.map { value -> String in
            guard case .string(let group) = value else { throw DesktopAdminError.invalidDeviceResponse }
            return group
        }
        let scope = Self(groups: groups, days: Int(days), briefs: briefs, hideScores: hide)
        guard groups == scope.groups, groups.count == Set(groups).count, scope.isValid else {
            throw DesktopAdminError.invalidDeviceResponse
        }
        return scope
    }

    public func isSubset(of other: Self) -> Bool {
        !groups.isEmpty && Set(groups).isSubset(of: Set(other.groups)) && (1...other.days).contains(days)
            && (!briefs || other.briefs) && (hideScores || !other.hideScores)
    }
}

public struct DailyOfferResponse: Decodable, Sendable {
    public let offer: [String: JSONValue]
    public init(offer: [String: JSONValue]) { self.offer = offer }
    public var grantId: String? { if case .string(let id)? = offer["grant_id"] { id } else { nil } }
    public var memberId: String? { if case .string(let id)? = offer["member_id"] { id } else { nil } }
    public var deviceId: String? { if case .string(let id)? = offer["device_id"] { id } else { nil } }
    public var scope: DailyAccessScope? { offer["scope"].flatMap { try? DailyAccessScope.parse($0) } }
    public var json: String {
        get throws { String(decoding: try canonical(), as: UTF8.self) }
    }
    public func qrImage() throws -> CGImage {
        try FamilyPairingInvitation.qrImage(data: canonical())
    }
    public func canonical() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(offer)
    }
    public func confirmation(from text: String) throws -> (response: [String: JSONValue], code: String) {
        guard text.utf8.count <= 8192,
              let response = try? JSONDecoder().decode([String: JSONValue].self, from: Data(text.utf8)),
              case .string("oha-daily-response-v1")? = response["protocol"],
              case .string(let grant)? = response["grant_id"], grant == grantId,
              case .string(let device)? = response["device_id"], device == deviceId,
              response["pairing_epoch"] == offer["pairing_epoch"],
              case .string(let digest)? = response["offer_sha256"],
              digest == SHA256.hash(data: try canonical()).map({ String(format: "%02x", $0) }).joined()
        else { throw DesktopAdminError.invalidDeviceResponse }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let leading = SHA256.hash(data: try encoder.encode(response)).prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return (response, String(format: "%06llu", leading % 1_000_000))
    }
}

public struct DailyAccessStatus: Decodable, Sendable {
    public let status: String
    public let grantId: String?
    public let policyVersion: Int?
    public let scope: DailyAccessScope?
    public let offer: [String: JSONValue]?
    public let publication: DailyPublicationStatus?
    public var dayLimit: Int { status == "active" ? (scope?.days ?? 60) : 60 }
    public var editableScope: DailyAccessScope {
        if status == "revoked" || status == "disabled" { return DailyAccessScope() }
        return scope ?? DailyAccessScope()
    }
    public var label: String {
        switch status {
        case "offered": "等待手机确认"
        case "pending": "远端开通或调整待确认"
        case "active": "已允许查看分析"
        case "revoking": "远端撤销待确认"
        case "revoked": "已撤销"
        case "conflict": "发布版本冲突，请撤销后重新开通"
        default: "尚未开通"
        }
    }
}

public struct DailyAccessChange: Decodable, Sendable {
    public let grantId: String, status: String
}


public struct DailyPublicationStatus: Decodable, Sendable {
    public let state: String
    public let error: String?
    public let publishedAt: Int64?
    public var label: String {
        switch error {
        case "protected_key": "等待本机受保护密钥恢复"
        case "version_conflict": "发布版本冲突，需重新开通"
        case "transport": "分析发布暂未确认，将按退避重试"
        case "rejected": "发布被拒绝，请核对 Relay 版本与授权"
        case "projection_or_capacity": "分析生成或容量检查未通过，等待数据修正"
        default: state == "ready" ? "分析已发布" : "等待生成分析"
        }
    }
}
