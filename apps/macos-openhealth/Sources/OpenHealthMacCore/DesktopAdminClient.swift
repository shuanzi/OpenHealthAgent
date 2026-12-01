import Foundation

public enum DesktopAdminError: Error, Equatable, LocalizedError, Sendable {
    case configurationMissing, configurationInvalid, originMismatch
    case unauthorized, forbidden, conflict, invalidInput, invalidDeviceResponse, notFound
    case runtimeOffline, pausedKey, serviceUnavailable, invalidResponse

    public var errorDescription: String? {
        switch self {
        case .configurationMissing: "尚未配置本机管理凭据。"
        case .configurationInvalid: "本机管理凭据配置无效。"
        case .originMismatch: "管理凭据与只读凭据的本机服务地址不一致。"
        case .unauthorized: "本机管理凭据无效或已撤销。请更新凭据并刷新。"
        case .forbidden: "本机服务拒绝了管理操作。"
        case .conflict: "操作与当前状态冲突。请刷新后核对成员、邀请或设备状态。"
        case .invalidInput: "本机服务拒绝了提交内容。请核对输入。"
        case .invalidDeviceResponse: "回码格式无效或与当前邀请不符。请重新复制手机回码。"
        case .notFound: "本机服务未找到此管理资源。请刷新。"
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
                                        home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        if let path = environment["OHA_DESKTOP_ADMIN_CONFIG"], !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        return home.appendingPathComponent("OpenHealthAgentPersonal/setup/desktop-admin.json")
    }

    public static func load(environment: [String: String] = ProcessInfo.processInfo.environment,
                            home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> Self {
        let url = configurationURL(environment: environment, home: home)
        do { return try decode(Data(contentsOf: url)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            throw DesktopAdminError.configurationMissing
        } catch { throw DesktopAdminError.configurationInvalid }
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
    case invite(memberId: String, deviceDisplayName: String, deviceId: String? = nil)
    case enroll(memberId: String, deviceResponse: FamilyDeviceResponse, confirmationCode: String)
    case revokeDevice(deviceId: String, pairingEpoch: String)
    case retryPairing(deviceId: String, pairingEpoch: String)
    case issueAgentToken(memberId: String, label: String, allowL3Samples: Bool, canWriteRecords: Bool)
    case revokeAgentToken(tokenId: String)
    case saveWebhook(memberId: String, webhookId: String? = nil, label: String, targetURL: String,
                     events: [FamilyWebhookEvent], debounceSeconds: Int, enabled: Bool, sign: Bool)
    case deleteWebhook(webhookId: String)

    fileprivate func requestParts() throws -> (path: String, body: [String: JSONValue], success: Set<Int>) {
        func requireID(_ value: String) throws {
            guard FamilyIdentifier.isUUID(value) else { throw DesktopAdminError.invalidInput }
        }

        switch self {
        case let .createMember(slug, name):
            guard FamilyMember.isValidSlug(slug) else { throw DesktopAdminError.invalidInput }
            return ("members", ["slug": .string(slug), "display_name": .string(name)], [201])
        case let .renameMember(member, name):
            try requireID(member)
            return ("members", ["member_id": .string(member), "display_name": .string(name)], [200])
        case let .deleteMember(member, slug):
            try requireID(member)
            return ("members/\(member)/delete", ["confirm_slug": .string(slug)], [202, 204])
        case let .invite(member, name, device):
            try requireID(member)
            var body: [String: JSONValue] = ["member_id": .string(member), "device_display_name": .string(name)]
            if let device {
                try requireID(device)
                body["device_id"] = .string(device)
            }
            return ("pairings/enroll", body, [201])
        case let .enroll(member, response, code):
            try requireID(member)
            guard FamilyDeviceResponse.isValidCode(code), code == response.confirmationCode else {
                throw DesktopAdminError.invalidDeviceResponse
            }
            return ("pairings/enroll", ["member_id": .string(member), "device_response": .object(response.fields),
                                        "confirmation_code": .string(code)], [200, 202])
        case let .revokeDevice(device, epoch):
            try requireID(device)
            try requireID(epoch)
            return ("pairings/\(device)/revoke", ["pairing_epoch": .string(epoch)], [200, 202])
        case let .retryPairing(device, epoch):
            try requireID(device)
            try requireID(epoch)
            return ("pairings/\(device)/retry", ["pairing_epoch": .string(epoch)], [200, 202])
        case let .issueAgentToken(member, label, l3, write):
            try requireID(member)
            return ("agent-tokens", ["member_id": .string(member), "label": .string(label),
                                     "allow_l3_samples": .bool(l3), "can_write_records": .bool(write)], [201])
        case .revokeAgentToken(let token):
            try requireID(token)
            return ("agent-tokens/\(token)/revoke", [:], [204])
        case let .saveWebhook(member, hook, label, target, events, debounce, enabled, sign):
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

public struct FamilyWebhookSave: Decodable, Sendable, CustomDebugStringConvertible, CustomReflectable {
    public let webhookId: String, enabled: Bool, secretHmacB64: String?

    public var debugDescription: String { "FamilyWebhookSave(签名密钥已隐藏)" }
    public var customMirror: Mirror { Mirror(self, children: ["secret": "已隐藏"]) }
}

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

    public func createPairingInvitation(memberId: String, deviceDisplayName: String, deviceId: String? = nil)
        async throws -> FamilyPairingInvitationResponse {
        let result = try await send(FamilyPairingInvitationResponse.self,
                                    .invite(memberId: memberId, deviceDisplayName: deviceDisplayName, deviceId: deviceId))
        guard result.invite.memberId == memberId, deviceId == nil || result.invite.deviceId == deviceId else {
            throw DesktopAdminError.invalidResponse
        }
        return result
    }

    public func retryPairing(deviceId: String, pairingEpoch: String) async throws -> FamilyPairingStatusResponse {
        let result = try await send(FamilyPairingStatusResponse.self, .retryPairing(deviceId: deviceId, pairingEpoch: pairingEpoch))
        guard result.deviceId == deviceId, result.pairingEpoch == pairingEpoch else {
            throw DesktopAdminError.invalidResponse
        }
        return result
    }

    private func makeRequest(path: String, body: [String: JSONValue]) throws -> URLRequest {
        let url = config.origin.appendingPathComponent("local/v2/\(path)")
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 12)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        config.authorize(&request)
        request.httpBody = try JSONEncoder().encode(body)
        return request
    }

    public func send<T: Decodable & Sendable>(_ type: T.Type, _ action: DesktopAdminAction) async throws -> T {
        let (data, _) = try await perform(action)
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
        let data: Data, response: HTTPURLResponse
        do { (data, response) = try await transport.data(for: request) }
        catch is CancellationError { throw CancellationError() }
        catch { throw DesktopAdminError.runtimeOffline }

        switch response.statusCode {
        case 400, 422: throw DesktopAdminError.invalidInput
        case 401: throw DesktopAdminError.unauthorized
        case 403: throw DesktopAdminError.forbidden
        case 404: throw DesktopAdminError.notFound
        case 409: throw DesktopAdminError.conflict
        case 503 where DesktopClient.containsPausedKey(data): throw DesktopAdminError.pausedKey
        case let status where parts.success.contains(status): return (data, status)
        default: throw DesktopAdminError.serviceUnavailable
        }
    }
}
