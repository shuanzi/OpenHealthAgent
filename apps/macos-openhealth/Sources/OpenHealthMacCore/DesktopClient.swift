import Foundation

public enum DesktopError: Error, Equatable, LocalizedError, Sendable {
    case configurationMissing, configurationInvalid, runtimeOffline, authInvalid, pausedKey, invalidResponse, serviceUnavailable, invalidCursor, notFound
    case busy, rateLimited, localStorageUnavailable
    public var errorDescription: String? {
        switch self {
        case .configurationMissing: "尚未找到本机桌面只读配置。请完成桌面只读授权后重试。"
        case .configurationInvalid: "桌面只读配置无效。请使用本机服务签发的配置。"
        case .runtimeOffline: "无法连接到本机健康服务。"
        case .authInvalid: "桌面只读授权已失效或被撤销。"
        case .pausedKey: "本机加密仓库访问已暂停。已入库数据完整保留，不会被删除。"
        case .invalidResponse: "本机服务返回的数据格式不符合桌面读取契约。"
        case .serviceUnavailable: "本机健康服务暂时无法完成只读请求。请稍后刷新。"
        case .invalidCursor: "分页信息已失效，请从第一页重新读取。"
        case .notFound: "本机服务未找到此资源。"
        case .busy: "本机服务请求繁忙，请稍后重试。"
        case .rateLimited: "请求过于频繁，请稍后重试。"
        case .localStorageUnavailable: "本机存储暂不可用，请稍后重试；配置草稿已保留。"
        }
    }
}

public struct DesktopConfig: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let origin: URL
    private let token: String
    public var description: String { "DesktopConfig(本机只读授权，凭据已隐藏)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["authorization": "已隐藏"]) }

    public init(protocolName: String, origin: String, token: String) throws {
        guard protocolName == "oha-desktop-read-v2" else { throw DesktopError.configurationInvalid }
        self.origin = try Self.validatedOrigin(origin, token: token)
        self.token = token
    }

    static func validatedOrigin(_ origin: String, token: String) throws -> URL {
        guard Self.isValidToken(token) else { throw DesktopError.configurationInvalid }
        return try validatedLoopbackOrigin(origin)
    }

    static func validatedLoopbackOrigin(_ origin: String) throws -> URL {
        guard let parts = URLComponents(string: origin), parts.scheme == "http",
              parts.host == "127.0.0.1", parts.percentEncodedHost == "127.0.0.1",
              let port = parts.port, (1...65535).contains(port),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.percentEncodedPath.isEmpty,
              let url = parts.url
        else { throw DesktopError.configurationInvalid }
        return url
    }

    private static func isValidToken(_ token: String) -> Bool {
        guard token.range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil else { return false }
        let base64 = token.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "="
        guard let bytes = Data(base64Encoded: base64), bytes.count == 32 else { return false }
        let canonical = bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return token == canonical
    }

    public static func configurationURL(environment: [String: String] = ProcessInfo.processInfo.environment,
                                        home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                        defaults: UserDefaults = .standard, setupDirectory: URL? = nil) -> URL {
        DesktopLocalFile.configurationURL("desktop-read.json", environmentKey: "OHA_DESKTOP_CONFIG",
            environment: environment, home: home, defaults: defaults, setupDirectory: setupDirectory)
    }

    public static func load(environment: [String: String] = ProcessInfo.processInfo.environment,
                            home: URL = FileManager.default.homeDirectoryForCurrentUser,
                            defaults: UserDefaults = .standard, setupDirectory: URL? = nil) throws -> DesktopConfig {
        let path = configurationURL(environment: environment, home: home, defaults: defaults, setupDirectory: setupDirectory)
        do {
            let routed = try DesktopLocalFile.routedCredentialURL(path, name: "desktop-read.json")
            return try decode(DesktopLocalFile.readCredential(routed))
        }
        catch DesktopLocalFile.Failure.missing { throw DesktopError.configurationMissing }
        catch { throw DesktopError.configurationInvalid }
    }
    public static func decode(_ data: Data) throws -> DesktopConfig {
        do {
            let wire = try WireJSON.decode(DesktopConfigWire.self, from: data)
            return try DesktopConfig(protocolName: wire.protocol, origin: wire.origin, token: wire.token)
        } catch { throw DesktopError.configurationInvalid }
    }
    fileprivate func authorize(_ request: inout URLRequest) {
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }
}

struct DesktopConfigWire: Decodable {
    let `protocol`: String, origin: String, token: String, tokenId: String, issuedAt: String
}

public struct DesktopQuery: Equatable, Sendable {
    public var from: String?, to: String?, date: String?, cursor: String?, workoutType: String?
    public var memberId: String? = nil, recordType: String? = nil
    public var recordKey: String?, recordKeyPrefix: String?
    public var weekId: String?
    public var limit: Int = 50
    public var includeDeleted: Bool = false
    public var includeOptional: Bool, includeBaseline: Bool
    public var includeExpired: Bool?, experimentStatus: ExperimentStatus?
    public init(from: String? = nil, to: String? = nil, date: String? = nil, cursor: String? = nil,
                workoutType: String? = nil, limit: Int = 50, includeDeleted: Bool = false,
                memberId: String? = nil, recordType: String? = nil, includeOptional: Bool = false,
                includeBaseline: Bool = false, includeExpired: Bool? = nil, experimentStatus: ExperimentStatus? = nil,
                recordKey: String? = nil, recordKeyPrefix: String? = nil, weekId: String? = nil) {
        self.from = from; self.to = to; self.date = date; self.cursor = cursor
        self.memberId = memberId; self.recordType = recordType
        self.recordKey = recordKey; self.recordKeyPrefix = recordKeyPrefix
        self.weekId = weekId
        self.includeOptional = includeOptional
        self.includeBaseline = includeBaseline
        self.includeExpired = includeExpired
        self.experimentStatus = experimentStatus
        self.workoutType = workoutType; self.limit = min(max(limit, 1), 365); self.includeDeleted = includeDeleted
    }
}

public enum DesktopEndpoint: Equatable, Sendable {
    case status, overview, days, catalog, trend(HealthMetricType), samples(HealthMetricType), sleep, workouts, pipeline, audit
    case members, member(String), records, longevity, memory, experiments, agentSchedules, agentSchedulePreview(AgentScheduleSlot), weeklyReviewTrends
    public var path: String {
        switch self {
        case .status: "/local/v2/status"; case .overview: "/local/v2/overview"; case .days: "/local/v2/days"
        case .members: "/local/v2/members"
        case .member(let id): "/local/v2/members/\(id)"
        case .records: "/local/v2/records"
        case .weeklyReviewTrends: "/local/v2/weekly-review-trends"
        case .agentSchedules: "/local/v2/agent-schedules"
        case .agentSchedulePreview: "/local/v2/agent-schedules/preview"
        case .longevity: "/local/v2/longevity"
        case .memory: "/local/v2/memory"
        case .experiments: "/local/v2/experiments"
        case .catalog: "/local/v2/metrics/catalog"
        case .trend(let metric): "/local/v2/metrics/\(metric.rawValue)/trend"
        case .samples(let metric): "/local/v2/metrics/\(metric.rawValue)/samples"
        case .sleep: "/local/v2/sleep/segments"; case .workouts: "/local/v2/workouts"
        case .pipeline: "/local/v2/sync/pipeline"; case .audit: "/local/v2/audit/events"
        }
    }
    func queryItems(_ q: DesktopQuery) -> [URLQueryItem] {
        var items: [URLQueryItem] = []
        func add(_ key: String, _ value: String?) { if let value { items.append(URLQueryItem(name: key, value: value)) } }
        switch self {
        case .status, .members, .member: break
        case .agentSchedules: break
        case .agentSchedulePreview(let slot): add("slot", slot.rawValue)
        case .weeklyReviewTrends: add("week_id", q.weekId)
        case .catalog: if q.includeOptional { add("include_optional", "true") }
        case .memory: add("include_expired", q.includeExpired?.description)
        case .experiments: add("status", q.experimentStatus?.rawValue)
        case .records:
            add("record_type", q.recordType); add("from", q.from); add("to", q.to)
            add("record_key", q.recordKey); add("record_key_prefix", q.recordKeyPrefix)
            add("cursor", q.cursor); add("limit", String(min(max(q.limit, 1), 100)))
        case .overview, .longevity: add("date", q.date)
        case .sleep: add("date", q.date); add("include_deleted", q.includeDeleted.description)
        case .days, .trend, .samples, .workouts:
            let maximum: Int
            switch self { case .days: maximum = 90; case .trend: maximum = 365; default: maximum = 200 }
            add("from", q.from); add("to", q.to); add("limit", String(min(max(q.limit, 1), maximum)))
            if case .trend = self {
                if q.includeBaseline { add("include_baseline", "true") }
            } else { add("cursor", q.cursor) }
            if case .samples = self { add("include_deleted", q.includeDeleted.description) }
            if case .workouts = self { add("include_deleted", q.includeDeleted.description); add("workout_type", q.workoutType) }
        case .pipeline, .audit: add("cursor", q.cursor); add("limit", String(min(max(q.limit, 1), 100)))
        }
        switch self {
        case .status:
            if let memberId = q.memberId, !memberId.isEmpty { add("member_id", memberId) }
        case .members, .member: break
        default: add("member_id", q.memberId)
        }
        return items
    }
}

public protocol DesktopTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
    func invalidate()
}
public extension DesktopTransport {
    func invalidate() {}
}

/// Reject redirects before a second connection is opened: Bearer never leaves loopback.
private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
public final class URLSessionDesktopTransport: DesktopTransport, Sendable {
    private let session: URLSession
    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.connectionProxyDictionary = [:]
        session = URLSession(configuration: config, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }
    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw DesktopError.invalidResponse }
        return (data, http)
    }
    public func invalidate() { session.finishTasksAndInvalidate() }
    deinit { session.finishTasksAndInvalidate() }
}

public struct DesktopClient: Sendable {
    private let config: DesktopConfig
    public var origin: URL { config.origin }
    private let transport: any DesktopTransport
    public init(config: DesktopConfig, transport: any DesktopTransport = URLSessionDesktopTransport()) {
        self.config = config; self.transport = transport
    }
    public func invalidate() { transport.invalidate() }
    public func request(for endpoint: DesktopEndpoint, query: DesktopQuery = DesktopQuery()) throws -> URLRequest {
        guard var parts = URLComponents(url: config.origin, resolvingAgainstBaseURL: false) else { throw DesktopError.configurationInvalid }
        if case .member(let id) = endpoint, !FamilyIdentifier.isUUID(id) { throw DesktopError.invalidResponse }
        parts.path = endpoint.path
        let items = endpoint.queryItems(query)
        parts.queryItems = items.isEmpty ? nil : items
        // Form decoders interpret a literal '+' as a space; preserve exact filter values.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = parts.url else { throw DesktopError.configurationInvalid }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 12)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        config.authorize(&request)
        return request
    }
    public func fetch<T: Decodable & Sendable>(_ type: T.Type, _ endpoint: DesktopEndpoint,
                                               query: DesktopQuery = DesktopQuery()) async throws -> T {
        let request = try request(for: endpoint, query: query)
        let data: Data, response: HTTPURLResponse
        do { (data, response) = try await transport.data(for: request) }
        catch is CancellationError { throw CancellationError() }
        catch let error as DesktopError { throw error }
        catch { throw DesktopError.runtimeOffline } // Never propagate URLSession errors or response bodies.
        if endpoint == .status, query.memberId?.isEmpty == false, response.statusCode == 400 {
            // Legacy runtimes reject all parameters on status.
            try Task.checkCancellation()
            return try await fetch(type, .status)
        }
        if response.statusCode == 401 || response.statusCode == 403 { throw DesktopError.authInvalid }
        if response.statusCode == 404 {
            switch endpoint {
            case .members, .member, .records, .longevity, .memory, .experiments, .agentSchedules, .agentSchedulePreview, .weeklyReviewTrends: throw DesktopError.notFound
            case .status where query.memberId?.isEmpty == false: throw DesktopError.notFound
            default: break
            }
        }
        if response.statusCode == 400 {
            var legacyQuery = query
            switch endpoint {
            case .records where query.recordKey != nil || query.recordKeyPrefix != nil:
                legacyQuery.recordKey = nil
                legacyQuery.recordKeyPrefix = nil
                return try await fetch(type, endpoint, query: legacyQuery)
            case .catalog where query.includeOptional:
                legacyQuery.includeOptional = false
                return try await fetch(type, endpoint, query: legacyQuery)
            case .trend(let metric) where query.includeBaseline && !metric.isOptional:
                legacyQuery.includeBaseline = false
                return try await fetch(type, endpoint, query: legacyQuery)
            default: break
            }
        }
        if response.statusCode == 400, query.cursor != nil { throw DesktopError.invalidCursor }
        if response.statusCode == 503, Self.containsPausedKey(data) { throw DesktopError.pausedKey }
        if response.statusCode == 429 || response.statusCode == 503 {
            switch endpoint {
            case .agentSchedules, .agentSchedulePreview, .weeklyReviewTrends:
                let failure = try? WireJSON.decode(AgentScheduleSaveError.self, from: data)
                switch (response.statusCode, failure?.error) {
                case (429, "busy"): throw DesktopError.busy
                case (429, "rate_limited"): throw DesktopError.rateLimited
                case (503, "local_storage_unavailable"): throw DesktopError.localStorageUnavailable
                default: break
                }
            default: break
            }
        }
        guard (200..<300).contains(response.statusCode) else { throw DesktopError.serviceUnavailable }
        do { return try WireJSON.decode(type, from: data) }
        catch { throw DesktopError.invalidResponse }
    }

    public func agentSchedules(memberID: String) async throws -> AgentScheduleSnapshot {
        try await fetch(AgentScheduleSnapshot.self, .agentSchedules, query: DesktopQuery(memberId: memberID))
    }

    public func weeklyReviewTrends(memberID: String, weekID: String) async throws -> WeeklyReviewTrendsResponse {
        try await fetch(WeeklyReviewTrendsResponse.self, .weeklyReviewTrends,
                        query: DesktopQuery(memberId: memberID, weekId: weekID))
    }

    public func previewAgentSchedule(memberID: String, slot: AgentScheduleSlot) async throws -> AgentSchedulePreview {
        try await fetch(AgentSchedulePreview.self, .agentSchedulePreview(slot), query: DesktopQuery(memberId: memberID))
    }

    public func records(query: DesktopQuery = DesktopQuery(), recordKey: String? = nil,
                        recordKeyPrefix: String? = nil) async throws -> KeysetPage<AgentRecord> {
        var query = query
        query.recordKey = recordKey ?? query.recordKey
        query.recordKeyPrefix = recordKeyPrefix ?? query.recordKeyPrefix
        return try await fetch(KeysetPage<AgentRecord>.self, .records, query: query)
    }
    static func containsPausedKey(_ data: Data) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return false }
        func contains(_ object: Any) -> Bool {
            if let code = object as? String { return code == "paused_key" }
            if let dictionary = object as? [String: Any] { return dictionary.values.contains(where: contains) }
            return false
        }
        return contains(json)
    }
}
