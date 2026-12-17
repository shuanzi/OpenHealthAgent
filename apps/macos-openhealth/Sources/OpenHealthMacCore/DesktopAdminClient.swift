import Foundation

public enum DesktopAdminError: Error, Equatable, LocalizedError, Sendable {
    case configurationMissing, configurationInvalid, originMismatch
    case unauthorized, forbidden, conflict, invalidInput, invalidDeviceResponse, notFound, unsupportedEndpoint
    case runtimeOffline, pausedKey, serviceUnavailable, invalidResponse, combinedPairingUnavailable
    case memoryEtagConflict(currentEtag: String?)
    case memoryFormatCorrupted

    public var requiresMemoryReload: Bool {
        switch self {
        case .memoryEtagConflict, .memoryFormatCorrupted: true
        default: false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .configurationMissing: "尚未配置本机管理凭据。"
        case .configurationInvalid: "本机管理凭据配置无效。"
        case .originMismatch: "管理凭据与只读凭据的本机服务地址不一致。"
        case .unauthorized: "本机管理凭据无效或已撤销。请更新凭据并刷新。"
        case .forbidden: "本机服务拒绝了管理操作。"
        case .memoryEtagConflict: "记忆文件已在外部更新。请刷新，核对最新内容后再操作。"
        case .memoryFormatCorrupted: "记忆文件格式需要修复。请在编辑器中检查文件头，再刷新。"
        case .conflict: "操作与当前状态冲突。请刷新后核对成员、邀请或设备状态。"
        case .invalidInput: "本机服务拒绝了提交内容。请核对输入。"
        case .invalidDeviceResponse: "回码格式无效或与当前邀请不符。请重新复制手机回码。"
        case .notFound: "本机服务未找到此管理资源。请刷新。"
        case .unsupportedEndpoint: "当前本机后台服务版本较旧，尚未支持此操作。请升级并重启本机服务。"
        case .combinedPairingUnavailable: "本机服务未能创建含本人分析的连接邀请。请升级并重启本机服务，或关闭分析选项后选择仅同步。"
        case .runtimeOffline: "无法连接到本机管理服务。"
        case .pausedKey: "本机加密仓库访问已暂停。"
        case .serviceUnavailable: "本机管理请求暂时无法完成。请稍后重试。"
        case .invalidResponse: "本机服务返回的管理数据格式无效。"
        }
    }
}

public struct DesktopAdminConfig: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let origin: URL
    private let token: String

    public var description: String { "DesktopAdminConfig(本机管理授权，凭据已隐藏)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["authorization": "已隐藏"]) }

    public init(protocolName: String, origin: String, token: String) throws {
        guard protocolName == "oha-desktop-admin-v1",
              let url = try? DesktopConfig.validatedOrigin(origin, token: token)
        else { throw DesktopAdminError.configurationInvalid }
        self.origin = url
        self.token = token
    }

    public static func configurationURL(environment: [String: String] = ProcessInfo.processInfo.environment,
                                        home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                        defaults: UserDefaults = .standard, setupDirectory: URL? = nil) -> URL {
        DesktopLocalFile.configurationURL("desktop-admin.json", environmentKey: "OHA_DESKTOP_ADMIN_CONFIG",
            environment: environment, home: home, defaults: defaults, setupDirectory: setupDirectory)
    }

    public static func load(environment: [String: String] = ProcessInfo.processInfo.environment,
                            home: URL = FileManager.default.homeDirectoryForCurrentUser,
                            defaults: UserDefaults = .standard, setupDirectory: URL? = nil) throws -> Self {
        let url = configurationURL(environment: environment, home: home, defaults: defaults, setupDirectory: setupDirectory)
        let readURL = DesktopConfig.configurationURL(environment: environment, home: home,
                                                      defaults: defaults, setupDirectory: setupDirectory)
        do {
            let routed = try routedCredentialURL(url, readURL: readURL, environment: environment)
            return try decode(DesktopLocalFile.readCredential(routed))
        }
        catch DesktopLocalFile.Failure.missing { throw DesktopAdminError.configurationMissing }
        catch { throw DesktopAdminError.configurationInvalid }
    }

    static func routedCredentialURL(_ url: URL, readURL: URL, environment: [String: String]) throws -> URL {
        if environment["OHA_DESKTOP_ADMIN_CONFIG"]?.isEmpty == false {
            return try DesktopLocalFile.routedCredentialURL(url, name: "desktop-admin.json")
        }
        return try DesktopLocalFile.routedCredentialURL(url, name: "desktop-admin.json", readURL: readURL)
    }

    public static func decode(_ data: Data) throws -> Self {
        guard let wire = try? WireJSON.decode(DesktopConfigWire.self, from: data) else {
            throw DesktopAdminError.configurationInvalid
        }
        return try Self(protocolName: wire.protocol, origin: wire.origin, token: wire.token)
    }

    fileprivate func authorize(_ request: inout URLRequest) {
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }
}

public enum DesktopAdminAction: Sendable {
    case createMember(slug: String, displayName: String)
    case renameMember(memberId: String, displayName: String)
    case deleteMember(memberId: String, confirmSlug: String)
    case invite(memberId: String, deviceDisplayName: String, deviceId: String? = nil, dailyScope: DailyAccessScope? = nil)
    case enroll(memberId: String, deviceResponse: FamilyDeviceResponse, confirmationCode: String, mailboxId: String? = nil)
    case revokeDevice(deviceId: String, pairingEpoch: String)
    case retryPairing(deviceId: String, pairingEpoch: String)
    case issueAgentToken(memberId: String, label: String, allowL3Samples: Bool, canWriteRecords: Bool,
                         canWriteMemory: Bool = false, canReadMemory: Bool? = nil)
    case savePreferences(memberId: String, preferences: MemberPreferences)
    case resolveMemoryProposal(memberId: String, entryId: String, action: MemoryProposalAction,
                               expectedEtag: String, targetSection: String? = nil)
    case compactMemory(memberId: String, expectedEtag: String? = nil)
    case createExperiment(memberId: String, tagKey: String, title: String, targetMetric: String, startedDate: String? = nil)
    case updateExperiment(memberId: String, experimentId: String, status: ExperimentStatus? = nil,
                          logCorrection: BehaviorLogCorrection? = nil)
    case revokeAgentToken(tokenId: String)
    case saveWebhook(memberId: String, webhookId: String? = nil, label: String, targetURL: String,
                     events: [FamilyWebhookEvent], debounceSeconds: Int, enabled: Bool, sign: Bool, rotateSecret: Bool? = nil)
    case saveAgentSchedule(memberId: String, config: AgentScheduleConfig)
    case runAgentSchedule(memberId: String, slot: AgentScheduleSlot)
    case deleteWebhook(webhookId: String)
    case daily(operation: DailyAccessOperation, body: [String: JSONValue])

    fileprivate func requestParts() throws -> (path: String, body: [String: JSONValue], success: Set<Int>) {
        func requireID(_ value: String) throws {
            guard FamilyIdentifier.isUUID(value) else { throw DesktopAdminError.invalidInput }
        }

        switch self {
        case let .daily(operation, body):
            return ("daily/\(operation.rawValue)", body, operation == .offers ? [201] : [200, 202])
        case let .createMember(slug, name):
            guard FamilyMember.isValidSlug(slug) else { throw DesktopAdminError.invalidInput }
            return ("members", ["slug": .string(slug), "display_name": .string(name)], [201])
        case let .renameMember(member, name):
            try requireID(member)
            return ("members", ["member_id": .string(member), "display_name": .string(name)], [200])
        case let .deleteMember(member, slug):
            try requireID(member)
            return ("members/\(member)/delete", ["confirm_slug": .string(slug)], [202, 204])
        case let .invite(member, name, device, dailyScope):
            try requireID(member)
            var body: [String: JSONValue] = ["member_id": .string(member), "device_display_name": .string(name)]
            if let device {
                try requireID(device)
                body["device_id"] = .string(device)
            }
            if let dailyScope {
                guard dailyScope.isValid else { throw DesktopAdminError.invalidInput }
                body["daily_scope"] = dailyScope.value
            }
            return ("pairings/invitations", body, [201])
        case let .enroll(member, response, code, mailbox):
            try requireID(member)
            guard FamilyDeviceResponse.isValidCode(code), code == response.confirmationCode else {
                throw DesktopAdminError.invalidDeviceResponse
            }
            var body: [String: JSONValue] = ["member_id": .string(member), "device_response": .object(response.fields),
                                             "confirmation_code": .string(code)]
            if let mailbox {
                try requireID(mailbox)
                body["mailbox_id"] = .string(mailbox)
            }
            return ("pairings/enroll", body, [200, 202])
        case let .revokeDevice(device, epoch):
            try requireID(device)
            try requireID(epoch)
            return ("pairings/\(device)/revoke", ["pairing_epoch": .string(epoch)], [200, 202])
        case let .retryPairing(device, epoch):
            try requireID(device)
            try requireID(epoch)
            return ("pairings/\(device)/retry", ["pairing_epoch": .string(epoch)], [200, 202])
        case let .issueAgentToken(member, label, l3, write, writeMemory, readMemory):
            try requireID(member)
            var body: [String: JSONValue] = [
                "member_id": .string(member), "label": .string(label),
                "allow_l3_samples": .bool(l3), "can_write_records": .bool(write)
            ]
            if writeMemory { body["can_write_memory"] = .bool(true) }
            if let readMemory {
                var scopes = ["read:l1", "read:l2", "records:read"]
                if l3 { scopes.append("read:l3") }
                if write { scopes.append("records:write") }
                if readMemory { scopes.append("memory:read") }
                if writeMemory { scopes.append("memory:write") }
                body["scopes"] = .array(scopes.map(JSONValue.string))
            }
            return ("agent-tokens", body, [201])
        case let .savePreferences(member, preferences):
            try requireID(member)
            let body: [String: JSONValue] = [
                "sleep_target_min": preferences.sleepTargetMin.map { .integer(Int64($0)) } ?? .null,
                "max_hr_override": preferences.maxHrOverride.map { .integer(Int64($0)) } ?? .null,
                "age_years": preferences.ageYears.map { .integer(Int64($0)) } ?? .null,
                "step_target": preferences.stepTarget.map { .integer(Int64($0)) } ?? .null
            ].merging([
                "elder_mobility_enabled": preferences.elderMobilityEnabled,
                "hide_scores_mode": preferences.hideScoresMode,
                "health_age_opt_in": preferences.healthAgeOptIn
            ].compactMapValues { $0.map(JSONValue.bool) }) { _, new in new }
            return ("members/\(member)/preferences", body, [200])
        case let .resolveMemoryProposal(member, entry, action, etag, section):
            try requireID(member)
            guard entry.wholeMatch(of: /mem_[0-9]{8}_[0-9]{2,}/) != nil else { throw DesktopAdminError.invalidInput }
            var body: [String: JSONValue] = ["member_id": .string(member), "action": .string(action.rawValue),
                                             "expected_etag": .string(etag)]
            if let section { body["target_section"] = .string(section) }
            return ("memory/proposals/\(entry)/resolve", body, [200])
        case let .compactMemory(member, etag):
            try requireID(member)
            var body: [String: JSONValue] = ["member_id": .string(member)]
            if let etag { body["expected_etag"] = .string(etag) }
            return ("memory/compact", body, [200])
        case let .createExperiment(member, tag, title, metric, started):
            try requireID(member)
            var body: [String: JSONValue] = ["member_id": .string(member), "tag_key": .string(tag),
                                             "title": .string(title), "target_metric": .string(metric)]
            if let started { body["started_date"] = .string(started) }
            return ("experiments", body, [201])
        case let .updateExperiment(member, experiment, status, correction):
            try requireID(member)
            try requireID(experiment)
            var body: [String: JSONValue] = ["member_id": .string(member)]
            if let status { body["status"] = .string(status.rawValue) }
            if let correction {
                var fields: [String: JSONValue] = ["local_date": .string(correction.localDate), "occurred": .bool(correction.occurred)]
                if let value = correction.valueText { fields["value_text"] = .string(value) }
                body["log_correction"] = .object(fields)
            }
            return ("experiments/\(experiment)", body, [200])
        case .revokeAgentToken(let token):
            try requireID(token)
            return ("agent-tokens/\(token)/revoke", [:], [204])
        case let .saveAgentSchedule(member, config):
            try requireID(member)
            return ("members/\(member)/agent-schedule", config.writableFields, [200])
        case let .runAgentSchedule(member, slot):
            try requireID(member)
            return ("members/\(member)/agent-schedule/run", ["slot": .string(slot.rawValue)], [202])
        case let .saveWebhook(member, hook, label, target, events, debounce, enabled, sign, rotate):
            try requireID(member)
            var body: [String: JSONValue] = [
                "member_id": .string(member), "label": .string(label), "target_url": .string(target),
                "event_types": .array(events.map { .string($0.rawValue) }), "debounce_sec": .integer(Int64(debounce)),
                "enabled": .bool(enabled), "sign": .bool(sign)
            ]
            if let hook {
                try requireID(hook)
                body["webhook_id"] = .string(hook)
            }
            if let rotate { body["rotate_secret"] = .bool(rotate) }
            return ("webhooks", body, hook == nil ? [201] : [200])
        case .deleteWebhook(let hook):
            try requireID(hook)
            return ("webhooks/\(hook)/delete", [:], [204])
        }
    }
}

public struct FamilyPairingStatusResponse: Decodable, Equatable, Sendable {
    public enum Status: String, Decodable, Sendable {
        case active, pending, revoked
        case syncFailed = "sync_failed"
    }
    public let deviceId: String, pairingEpoch: String, status: Status
}

public typealias FamilyPairingResult = FamilyPairingStatusResponse

public struct FamilyAgentTokenIssue: Decodable, Sendable, CustomDebugStringConvertible, CustomReflectable {
    public let tokenId: String, token: String, mcpConfig: [String: JSONValue], cliConfig: [String: JSONValue]

    public var cliEnvironment: String? {
        guard case .string(let origin)? = cliConfig["origin"],
              case .string("OPENHEALTH_AGENT_TOKEN")? = cliConfig["token_env"],
              let parts = URLComponents(string: origin), ["http", "https"].contains(parts.scheme ?? ""),
              parts.host != nil, parts.user == nil, parts.password == nil, parts.percentEncodedPath.isEmpty,
              parts.query == nil, parts.fragment == nil,
              origin.utf8.allSatisfy({ (33...126).contains($0) }), !origin.contains("'"), !origin.contains("\\")
        else { return nil }
        return """
        export OPENHEALTH_ORIGIN='\(origin)'
        read -rs OPENHEALTH_AGENT_TOKEN
        export OPENHEALTH_AGENT_TOKEN
        """
    }

    public var debugDescription: String { "FamilyAgentTokenIssue(Agent 凭据已隐藏)" }
    public var customMirror: Mirror { Mirror(self, children: ["token": "已隐藏"]) }
}

public struct FamilyWebhookSave: Decodable, Sendable, Identifiable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var id: String { webhookId }
    public let webhookId: String, enabled: Bool, secretHmacB64: String?
    public let signingSecret: String?, standardWebhookSecret: String?

    public var description: String { debugDescription }
    public var debugDescription: String { "FamilyWebhookSave(签名密钥已隐藏)" }
    public var customMirror: Mirror { Mirror(self, children: ["secret": "已隐藏"]) }

    /// Deliberately contains placeholders, never a secret or a URL with embedded credentials.
    public static let hermesSubscribeTemplate = "hermes webhook subscribe openhealth-daily --signature generic --secret '<STANDARD_WEBHOOK_SECRET>' --skills openhealth-personal-agent --events morning_outlook_due,evening_review_due,weekly_review_due,morning_sync_reminder_due,evening_sync_reminder_due,batch --prompt '按 openhealth-personal-agent Skill 处理元数据，回查、分别归档并只触达一次：{__raw__}' --deliver '<已授权平台>' --deliver-chat-id '<个人目标ID>'"
}

public typealias WebhookCreateResult = FamilyWebhookSave

public struct DesktopAdminClient: Sendable {
    private let config: DesktopAdminConfig
    private let transport: any DesktopTransport
    public var origin: URL { config.origin }

    public init(config: DesktopAdminConfig, transport: any DesktopTransport = URLSessionDesktopTransport()) {
        self.config = config
        self.transport = transport
    }

    public func request(for action: DesktopAdminAction) throws -> URLRequest {
        let parts = try action.requestParts()
        return try makeRequest(path: parts.path, body: parts.body)
    }

    public func saveAgentSchedule(memberID: String, config: AgentScheduleConfig) async throws -> AgentScheduleSaveResponse {
        try await send(AgentScheduleSaveResponse.self, .saveAgentSchedule(memberId: memberID, config: config))
    }

    public func runAgentSchedule(memberID: String, slot: AgentScheduleSlot) async throws -> AgentScheduleRunResponse {
        try await send(AgentScheduleRunResponse.self, .runAgentSchedule(memberId: memberID, slot: slot))
    }

    public func createPairingInvitation(memberId: String, deviceDisplayName: String, deviceId: String? = nil,
                                        dailyScope: DailyAccessScope? = nil)
        async throws -> FamilyPairingInvitationResponse {
        let action = DesktopAdminAction.invite(memberId: memberId, deviceDisplayName: deviceDisplayName, deviceId: deviceId,
                                               dailyScope: dailyScope)
        let result: FamilyPairingInvitationResponse
        do { result = try await send(FamilyPairingInvitationResponse.self, action) }
        catch DesktopAdminError.invalidInput where dailyScope != nil {
            throw DesktopAdminError.combinedPairingUnavailable
        }
        catch DesktopAdminError.notFound, DesktopAdminError.unsupportedEndpoint {
            guard dailyScope == nil else { throw DesktopAdminError.combinedPairingUnavailable }
            let parts = try action.requestParts()
            let request = try makeRequest(path: "pairings/enroll", body: parts.body)
            let (data, _) = try await perform(request, success: parts.success)
            result = try decode(FamilyPairingInvitationResponse.self, from: data)
        }
        guard result.invite.memberId == memberId, deviceId == nil || result.invite.deviceId == deviceId else {
            throw DesktopAdminError.invalidResponse
        }
        if let dailyScope {
            guard result.invite.dailyOffer?.scope == dailyScope else { throw DesktopAdminError.combinedPairingUnavailable }
        } else if result.invite.dailyOffer != nil { throw DesktopAdminError.invalidResponse }
        return result
    }

    public func retryPairing(deviceId: String, pairingEpoch: String) async throws -> FamilyPairingStatusResponse {
        let result = try await send(FamilyPairingStatusResponse.self, .retryPairing(deviceId: deviceId, pairingEpoch: pairingEpoch))
        guard result.deviceId == deviceId, result.pairingEpoch == pairingEpoch else {
            throw DesktopAdminError.invalidResponse
        }
        return result
    }

    public func pollPairingMailbox(mailboxId: String) async throws -> FamilyPairingMailboxResponse {
        guard FamilyIdentifier.isUUID(mailboxId) else { throw DesktopAdminError.invalidInput }
        let request = try makeRequest(path: "pairings/mailboxes/\(mailboxId)")
        let (data, _) = try await perform(request, success: [200])
        let result = try decode(FamilyPairingMailboxResponse.self, from: data)
        guard result.mailboxId == mailboxId else { throw DesktopAdminError.invalidResponse }
        return result
    }

    func checkLocalAuthorization() async throws {
        // The nil UUID cannot be issued by the service. Its lookup authenticates locally
        // and returns not_found without contacting Relay or creating an invitation.
        let request = try makeRequest(path: "pairings/mailboxes/00000000-0000-0000-0000-000000000000")
        let (data, _) = try await perform(request, success: [404])
        guard (try? WireJSON.decode([String: String].self, from: data)) == ["error": "not_found"] else {
            throw DesktopAdminError.invalidResponse
        }
    }

    public func verifyRelayConnection() async throws -> RelayConnectionVerification {
        let request = try makeRequest(path: "relay/verify", body: [:])
        let (data, _) = try await perform(request, success: [200])
        return try decode(RelayConnectionVerification.self, from: data)
    }

    private func makeRequest(path: String, body: [String: JSONValue]? = nil) throws -> URLRequest {
        let url = config.origin.appendingPathComponent("local/v2/\(path)")
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 12)
        request.httpMethod = body == nil ? "GET" : "POST"
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        config.authorize(&request)
        return request
    }

    public func send<T: Decodable & Sendable>(_ type: T.Type, _ action: DesktopAdminAction) async throws -> T {
        let (data, _) = try await perform(action)
        return try decode(type, from: data)
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do { return try WireJSON.decode(type, from: data) }
        catch { throw DesktopAdminError.invalidResponse }
    }

    @discardableResult public func submit(_ action: DesktopAdminAction) async throws -> Int {
        let (_, status) = try await perform(action)
        return status
    }

    private func perform(_ action: DesktopAdminAction) async throws -> (Data, Int) {
        let parts = try action.requestParts()
        let request = try makeRequest(path: parts.path, body: parts.body)
        return try await perform(request, success: parts.success)
    }

    private func perform(_ request: URLRequest, success: Set<Int>) async throws -> (Data, Int) {
        let data: Data, response: HTTPURLResponse
        do { (data, response) = try await transport.data(for: request) }
        catch is CancellationError { throw CancellationError() }
        catch { throw DesktopAdminError.runtimeOffline }

        if request.url?.path.contains("/agent-schedule") == true, !success.contains(response.statusCode) {
            if response.statusCode == 409, let conflict = try? WireJSON.decode(AgentScheduleRunConflict.self, from: data) {
                throw conflict
            }
            if let failure = try? WireJSON.decode(AgentScheduleSaveError.self, from: data) { throw failure }
        }
        if response.statusCode == 409 || response.statusCode == 422,
           let body = try? WireJSON.decode(ManagementErrorResponse.self, from: data) {
            if response.statusCode == 409, body.error == "memory_etag_conflict" {
                throw DesktopAdminError.memoryEtagConflict(currentEtag: body.currentEtag)
            }
            if response.statusCode == 422, body.error == "memory_format_corrupted" {
                throw DesktopAdminError.memoryFormatCorrupted
            }
        }
        switch response.statusCode {
        case 400, 422: throw DesktopAdminError.invalidInput
        case 401: throw DesktopAdminError.unauthorized
        case 403: throw DesktopAdminError.forbidden
        case 404 where !success.contains(404): throw DesktopAdminError.notFound
        case 405 where !success.contains(405): throw DesktopAdminError.unsupportedEndpoint
        case 409: throw DesktopAdminError.conflict
        case 503 where DesktopClient.containsPausedKey(data): throw DesktopAdminError.pausedKey
        case let status where success.contains(status): return (data, status)
        default: throw DesktopAdminError.serviceUnavailable
        }
    }
}


private struct ManagementErrorResponse: Decodable {
    let error: String
    let currentEtag: String?
}
