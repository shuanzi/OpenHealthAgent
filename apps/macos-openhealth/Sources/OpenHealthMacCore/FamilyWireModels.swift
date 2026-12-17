import CoreImage
import CoreImage.CIFilterBuiltins
import CryptoKit
import Foundation

enum FamilyIdentifier {
    static func isUUID(_ value: String) -> Bool {
        UUID(uuidString: value)?.uuidString.lowercased() == value
    }
}

public struct FamilyMembersResponse: Decodable, Equatable, Sendable {
    public let items: [FamilyMember]
}

public struct FamilyMember: Decodable, Equatable, Identifiable, Sendable {
    public var id: String { memberId }
    public let memberId: String, slug: String, displayName: String, role: String
    public let isPrimary: Bool
    public let deviceCount: Int, lastIngestedAt: String?, agentTokenCount: Int, webhookStatus: String
    private let deletionPending: Bool?
    public var deleting: Bool { deletionPending ?? false }

    private enum CodingKeys: String, CodingKey {
        case memberId, slug, displayName, role, isPrimary, deviceCount, lastIngestedAt, agentTokenCount, webhookStatus
        case deletionPending = "deleting"
    }

    public static func isValidSlug(_ value: String) -> Bool {
        value.wholeMatch(of: /[a-z0-9](?:[a-z0-9-]{0,30}[a-z0-9])?/) != nil
    }
}

public struct FamilyMemberDetails: Decodable, Equatable, Sendable {
    public let devices: [FamilyDevice]
    public let agentTokens: [FamilyAgentToken]
    public let webhooks: [FamilyWebhook]

    public static let empty = Self(devices: [], agentTokens: [], webhooks: [])
}

public struct FamilyDevice: Decodable, Equatable, Identifiable, Sendable {
    public enum SyncStatus: String, Sendable {
        case active, pendingEnroll = "pending_enroll", pendingRevoke = "pending_revoke"
        case syncFailed = "sync_failed", revoked

        public var label: String {
            switch self {
            case .active: "已激活"
            case .pendingEnroll: "待远端确认激活"
            case .pendingRevoke: "待远端确认撤销"
            case .syncFailed: "远端同步失败"
            case .revoked: "已撤销"
            }
        }

        public var canRetry: Bool {
            self == .pendingEnroll || self == .pendingRevoke || self == .syncFailed
        }
    }

    public var id: String { deviceId }
    public let deviceId: String, displayName: String, pairingEpoch: String, status: String
    public let createdAt: String, revokedAt: String?
    public let pendingAction: String?
    public var syncStatus: SyncStatus? { SyncStatus(rawValue: status) }

    public var retryLabel: String? {
        switch syncStatus {
        case .pendingRevoke: "重试撤销"
        case .syncFailed where pendingAction == "revoke": "重试撤销"
        case .pendingEnroll: "重试同步"
        case .syncFailed where pendingAction == nil || pendingAction == "enroll": "重试同步"
        default: nil
        }
    }

    public var canRevoke: Bool {
        switch syncStatus {
        case .active, .pendingEnroll: true
        case .syncFailed: pendingAction == nil || pendingAction == "enroll"
        default: false
        }
    }

    public func canRePair(with invitation: FamilyPairingInvitation?) -> Bool {
        guard syncStatus == .revoked else { return false }
        guard let invitation else { return true }
        return invitation.deviceId == deviceId && invitation.pairingEpoch == pairingEpoch
    }
}

public struct FamilyAgentToken: Decodable, Equatable, Identifiable, Sendable {
    public var id: String { tokenId }
    public let tokenId: String, label: String, scopes: [String], allowL3Samples: Bool
    public let allowedMetrics: [String]?, canWriteRecords: Bool, createdAt: String, lastUsedAt: String?
}

public struct FamilyWebhook: Decodable, Equatable, Identifiable, Sendable {
    public var id: String { webhookId }
    public let webhookId: String, label: String, targetUrl: String, eventTypes: [String]
    public let debounceSec: Int, enabled: Bool, signed: Bool, lastTriggeredAt: String?
    public let lastStatusCode: Int?, createdAt: String
}

public enum FamilyWebhookEvent: String, Codable, CaseIterable, Identifiable, Sendable {
    case dailySyncUpdated = "daily_sync_updated"
    case sleepIngested = "sleep_ingested"
    case workoutIngested = "workout_ingested"
    case morningOutlookDue = "morning_outlook_due"
    case eveningReviewDue = "evening_review_due"
    case weeklyReviewDue = "weekly_review_due"
    case morningSyncReminderDue = "morning_sync_reminder_due"
    case eveningSyncReminderDue = "evening_sync_reminder_due"

    public static let scheduledEvents: [Self] = [.morningOutlookDue, .eveningReviewDue, .weeklyReviewDue,
                                                .morningSyncReminderDue, .eveningSyncReminderDue]

    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .dailySyncUpdated: "每日同步更新"
        case .sleepIngested: "睡眠入库"
        case .workoutIngested: "训练入库"
        case .morningOutlookDue: "晨间展望到期"
        case .eveningReviewDue: "晚间复盘到期"
        case .weeklyReviewDue: "周复盘到期"
        case .morningSyncReminderDue: "晨间同步提醒到期"
        case .eveningSyncReminderDue: "晚间同步提醒到期"
        }
    }
}

public enum AgentRecordType: String, CaseIterable, Identifiable, Decodable, Sendable {
    case dailyBrief = "daily_brief"
    case monitoringRecord = "monitoring_record"

    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .dailyBrief: "每日简报"
        case .monitoringRecord: "监控记录"
        }
    }
}

public struct AgentRecord: Decodable, Equatable, Identifiable, Sendable {
    public var id: String { recordId }
    public let recordId: String, recordType: AgentRecordType, localDate: String, recordKey: String
    public let title: String, summaryMarkdown: String, payloadJson: [String: JSONValue]
    public let modelLabel: String?, createdAt: String, updatedAt: String
}

public enum JSONValue: Codable, Equatable, Sendable {
    case null, bool(Bool), integer(Int64), number(Double), string(String), array([JSONValue]), object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let bool = try? value.decode(Bool.self) { self = .bool(bool) }
        else if let integer = try? value.decode(Int64.self) { self = .integer(integer) }
        else if let number = try? value.decode(Double.self) { self = .number(number) }
        else if let string = try? value.decode(String.self) { self = .string(string) }
        else if let array = try? value.decode([JSONValue].self) { self = .array(array) }
        else { self = .object(try value.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .integer(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    public func formattedJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "—"
    }
}

public struct FamilyPairingInvitationResponse: Decodable, Sendable, CustomReflectable {
    public let invite: FamilyPairingInvitation
    public let mailboxId: String?
    public let qrPayload: String

    private enum CodingKeys: String, CodingKey { case invite, mailboxId, qrPayload }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        invite = try values.decode(FamilyPairingInvitation.self, forKey: .invite)
        mailboxId = try values.decodeIfPresent(String.self, forKey: .mailboxId)
        let payload = try values.decodeIfPresent(String.self, forKey: .qrPayload)
        guard mailboxId.map(FamilyIdentifier.isUUID) ?? true,
              payload.map({ (1...4096).contains($0.utf8.count) }) ?? (mailboxId == nil)
        else { throw DesktopAdminError.invalidResponse }
        qrPayload = try payload ?? String(decoding: invite.qrData(), as: UTF8.self)
    }

    public func qrImage() throws -> CGImage { try FamilyPairingInvitation.qrImage(data: Data(qrPayload.utf8)) }
    public var customMirror: Mirror { Mirror(self, children: ["invite": "已隐藏"]) }
}

public struct FamilyPairingMailboxResponse: Decodable, Sendable, CustomReflectable {
    public enum Status: String, Decodable, Sendable {
        case waitingDevice = "waiting_device"
        case responded, completed
    }
    public let status: Status
    public let mailboxId: String
    public let expiresAt: Int64
    public let confirmationCode: String?
    public let deviceResponse: [String: String]?
    public var customMirror: Mirror { Mirror(self, children: ["status": status]) }
}

public struct RelayConnectionVerification: Decodable, Equatable, Sendable {
    public let reachable: Bool
    public let authenticated: Bool
    public let mailboxSupported: Bool
    public let warehouseId: String?
    public let detail: String

    public var isReady: Bool { reachable && authenticated && mailboxSupported && warehouseId.map(FamilyIdentifier.isUUID) == true }
}

public struct FamilyPairingInvitation: Decodable, Sendable, CustomDebugStringConvertible, CustomReflectable {
    private let fields: [String: JSONValue]
    public let expiresAt: Date
    public let memberId: String
    public let deviceId: String
    private let inviteId: String
    let pairingEpoch: String
    private let protocolName: String
    public let dailyOffer: DailyOfferResponse?

    public var debugDescription: String { "FamilyPairingInvitation(配对凭据已隐藏)" }
    public var customMirror: Mirror { Mirror(self, children: ["invite": "已隐藏"]) }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.singleValueContainer().decode([String: JSONValue].self)
        let ids = ["invite_id", "warehouse_id", "member_id", "pairing_epoch", "device_id",
                   "upload_principal_id", "upload_key_id", "recipient_key_id", "receipt_key_id"]
        let keys = ["upload_secret", "recipient_public", "receipt_public"]
        let combined = fields["protocol"] == .string("oha-family-pair-v2")
        guard Set(fields.keys) == Set(ids + keys + ["protocol", "kind", "expires_at", "relay_origin"] + (combined ? ["daily_offer"] : [])),
              combined || fields["protocol"] == .string("oha-family-pair-v1"), fields["kind"] == .string("invite"),
              case .integer(let expires)? = fields["expires_at"], expires > 0,
              case .string(let origin)? = fields["relay_origin"], Self.validRelayOrigin(origin),
              ids.allSatisfy({ key in
                  guard case .string(let value)? = fields[key] else { return false }
                  return FamilyIdentifier.isUUID(value)
              }),
              keys.allSatisfy({ key in
                  guard case .string(let value)? = fields[key] else { return false }
                  return PairingJSON.isBase64URL(value, size: 32)
              }),
              case .string(let member)? = fields["member_id"],
              case .string(let invite)? = fields["invite_id"],
              case .string(let device)? = fields["device_id"],
              case .string(let epoch)? = fields["pairing_epoch"]
        else { throw DesktopAdminError.invalidResponse }
        self.fields = fields
        expiresAt = Date(timeIntervalSince1970: TimeInterval(expires))
        memberId = member
        inviteId = invite
        deviceId = device
        pairingEpoch = epoch
        protocolName = combined ? "oha-family-pair-v2" : "oha-family-pair-v1"
        if combined {
            guard case .object(let compact)? = fields["daily_offer"],
                  Set(compact.keys) == ["grant_id", "daily_signing_key_id", "daily_signing_public", "scope"],
                  case .string(let grant)? = compact["grant_id"], FamilyIdentifier.isUUID(grant),
                  case .string(let signing)? = compact["daily_signing_key_id"], FamilyIdentifier.isUUID(signing),
                  case .string(let publicKey)? = compact["daily_signing_public"], PairingJSON.isBase64URL(publicKey, size: 32),
                  let scope = compact["scope"], (try? DailyAccessScope.parse(scope)) != nil
            else { throw DesktopAdminError.invalidResponse }
            var offer = compact
            for key in ["expires_at", "relay_origin", "warehouse_id", "member_id", "device_id", "pairing_epoch"] {
                offer[key] = fields[key]
            }
            offer["protocol"] = .string("oha-daily-offer-v1")
            dailyOffer = DailyOfferResponse(offer: offer)
        } else { dailyOffer = nil }
    }

    static func validRelayOrigin(_ origin: String) -> Bool {
        guard origin.utf8.allSatisfy({ (33...126).contains($0) }),
              !origin.contains("\\"), let parts = URLComponents(string: origin),
              parts.scheme == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.percentEncodedPath.isEmpty,
              parts.query == nil, parts.fragment == nil else { return false }
        return parts.port.map { (1...65535).contains($0) } ?? true
    }

    public func qrData() throws -> Data { try PairingJSON.canonical(fields) }

    public func qrImage(scale: Int = 4) throws -> CGImage {
        try Self.qrImage(data: qrData(), scale: scale)
    }

    static func qrImage(data: Data, scale: Int = 4) throws -> CGImage {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "L"
        guard scale > 0, let output = filter.outputImage else { throw DesktopAdminError.invalidResponse }
        // Keep an opaque four-module quiet zone and scale by an integer number of pixels.
        let bounds = output.extent.insetBy(dx: -4, dy: -4)
        let paper = CIImage(color: .white).cropped(to: bounds)
        let image = output.composited(over: paper)
            .transformed(by: CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(scale), y: CGFloat(scale)))
        guard let result = CIContext().createCGImage(image, from: image.extent) else {
            throw DesktopAdminError.invalidResponse
        }
        return result
    }

    public func deviceResponse(from text: String) throws -> FamilyDeviceResponse {
        let data = Data(text.utf8)
        let combined = dailyOffer != nil
        guard data.count <= 4096,
              let fields = try? JSONDecoder().decode([String: String].self, from: data),
              Set(fields.keys) == Set(["protocol", "kind", "invite_id", "invite_sha256", "device_id", "pairing_epoch",
                                      "device_signing_key_id", "device_signing_public", "proof"] + (combined ? ["daily_response"] : [])),
              fields["protocol"] == protocolName, fields["kind"] == "device_response",
              fields["invite_id"] == inviteId, fields["device_id"] == deviceId,
              fields["pairing_epoch"] == pairingEpoch,
              let signingId = fields["device_signing_key_id"], FamilyIdentifier.isUUID(signingId),
              let publicKey = fields["device_signing_public"], PairingJSON.isBase64URL(publicKey, size: 32),
              let proof = fields["proof"], PairingJSON.isBase64URL(proof, size: 64)
        else { throw DesktopAdminError.invalidDeviceResponse }
        let digest = SHA256.hash(data: try qrData()).map { String(format: "%02x", $0) }.joined()
        guard fields["invite_sha256"] == digest else { throw DesktopAdminError.invalidDeviceResponse }
        let object = fields.mapValues(JSONValue.string)
        var dailyScope: DailyAccessScope?
        if combined {
            let key = try Curve25519.Signing.PublicKey(rawRepresentation: PairingJSON.decodeBase64URL(publicKey)!)
            guard key.isValidSignature(PairingJSON.decodeBase64URL(proof)!, for:
                Data("OHA-FAMILY-DEVICE-v2\n".utf8) + (try PairingJSON.canonical(object.filter { $0.key != "proof" }))),
                  let encoded = fields["daily_response"]
            else { throw DesktopAdminError.invalidDeviceResponse }
            if !encoded.isEmpty {
                dailyScope = try verifiedDailyScope(encoded, signingId: signingId, publicKey: key)
            }
        }
        let responseDigest = SHA256.hash(data: try PairingJSON.canonical(object))
        let leadingBytes = responseDigest.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return FamilyDeviceResponse(fields: object, confirmationCode: String(format: "%06llu", leadingBytes % 1_000_000), dailyScope: dailyScope)
    }

    private func verifiedDailyScope(_ encoded: String, signingId: String, publicKey: Curve25519.Signing.PublicKey) throws -> DailyAccessScope {
        guard let offer = dailyOffer, let offeredScope = offer.scope,
              let data = PairingJSON.decodeBase64URL(encoded), data.count <= 2048,
              let response = try? JSONDecoder().decode([String: JSONValue].self, from: data),
              Set(response.keys) == ["protocol", "grant_id", "offer_sha256", "device_id", "pairing_epoch",
                                     "device_signing_key_id", "daily_recipient_key_id", "daily_recipient_public", "scope", "proof"],
              data == (try PairingJSON.canonical(response)),
              response["protocol"] == .string("oha-daily-response-v1"), response["grant_id"] == offer.offer["grant_id"],
              response["device_id"] == .string(deviceId), response["pairing_epoch"] == .string(pairingEpoch),
              response["device_signing_key_id"] == .string(signingId),
              response["offer_sha256"] == .string(SHA256.hash(data: try offer.canonical()).map { String(format: "%02x", $0) }.joined()),
              case .string(let recipientId)? = response["daily_recipient_key_id"], FamilyIdentifier.isUUID(recipientId),
              case .string(let recipient)? = response["daily_recipient_public"], PairingJSON.isBase64URL(recipient, size: 32),
              let value = response["scope"], let scope = try? DailyAccessScope.parse(value), scope.isSubset(of: offeredScope),
              case .string(let proof)? = response["proof"], PairingJSON.isBase64URL(proof, size: 64),
              publicKey.isValidSignature(PairingJSON.decodeBase64URL(proof)!, for:
                Data("OHA-DAILY-DEVICE-v1\n".utf8) + (try PairingJSON.canonical(response.filter { $0.key != "proof" })))
        else { throw DesktopAdminError.invalidDeviceResponse }
        return scope
    }
}

public struct FamilyDeviceResponse: Sendable, CustomDebugStringConvertible, CustomReflectable {
    let fields: [String: JSONValue]
    public let confirmationCode: String
    public let dailyScope: DailyAccessScope?
    public var consentSummary: String {
        dailyScope.map { "同步并查看本人分析：\($0.summary)" } ?? "仅同步健康数据，不开通手机分析访问。"
    }

    public static func isValidCode(_ value: String) -> Bool { value.wholeMatch(of: /[0-9]{6}/) != nil }
    public var debugDescription: String { "FamilyDeviceResponse(回码已隐藏)" }
    public var customMirror: Mirror { Mirror(self, children: ["response": "已隐藏"]) }
}

private enum PairingJSON {
    static func canonical(_ fields: [String: JSONValue]) throws -> Data {
        try canonical(.object(fields))
    }

    private static func canonical(_ value: JSONValue) throws -> Data {
        // Protocol keys and string values are ASCII; nested scope objects also need JCS ordering.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        if case .array(let values) = value {
            var data = Data("[".utf8)
            for (index, element) in values.enumerated() {
                if index > 0 { data.append(0x2c) }
                data.append(try canonical(element))
            }
            data.append(0x5d)
            return data
        }
        guard case .object(let fields) = value else { return try encoder.encode(value) }
        var data = Data("{".utf8)
        for (index, key) in fields.keys.sorted().enumerated() {
            if index > 0 { data.append(0x2c) }
            data.append(try encoder.encode(key))
            data.append(0x3a)
            if let value = fields[key] { data.append(try canonical(value)) }
        }
        data.append(0x7d)
        return data
    }

    static func isBase64URL(_ value: String, size: Int) -> Bool {
        decodeBase64URL(value)?.count == size
    }

    static func decodeBase64URL(_ value: String) -> Data? {
        let base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = String(repeating: "=", count: (4 - base64.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded: base64 + padding),
              value == data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        else { return nil }
        return data
    }
}
