import Foundation

enum SyncTrigger: Equatable, Sendable {
    case foreground
    case manual
    case networkRestored
}

enum SyncErrorCategory: String, Equatable, Sendable {
    case pairing
    case network
    case timeout
    case server
    case contract
    case conflict
    case healthData
    case unknown

    var userMessage: String {
        switch self {
        case .pairing:
            "请先完成本地 Server 配对"
        case .network:
            "无法连接本地 Server，请检查同一网络"
        case .timeout:
            "连接本地 Server 超时，请稍后重试"
        case .server:
            "本地 Server 暂时不可用，请稍后重试"
        case .contract:
            "同步数据格式不兼容，请检查 Server 版本"
        case .conflict:
            "同步批次冲突，已停止自动重试"
        case .healthData:
            "无法读取健康数据，请检查 Health 设置"
        case .unknown:
            "同步失败，请稍后重试"
        }
    }
}

struct SyncViewState: Equatable, Sendable {
    var isPaired = false
    var isPaused = false
    var isSyncing = false
    var authorizationStates: [HealthDataGroup: AuthorizationGroupState] = [:]
    var lastSuccessAt: Date?
    var localPendingCount = 0
    var serverProcessingBacklogCount = 0
    var serverStatus: String?
    var errorCategory: SyncErrorCategory?

    var errorText: String? {
        errorCategory?.userMessage
    }
}

actor SyncCoordinator {
    typealias PairingLoader = @Sendable () -> PairingConfiguration?
    typealias SecretLoader = @Sendable (String) throws -> Data?
    typealias Collector = @Sendable (String, Date) async throws -> Void
    typealias RemoteSynchronizer = @Sendable (
        PairingConfiguration,
        Date
    ) async throws -> ServerSyncStatus
    typealias LocalPendingCounter = @Sendable () async -> Int

    private let loadPairing: PairingLoader
    private let loadSecret: SecretLoader
    private let collect: Collector
    private let synchronizeRemote: RemoteSynchronizer
    private let localPendingCount: LocalPendingCounter
    private var state: SyncViewState
    private var syncInProgress = false

    init(
        initialState: SyncViewState = SyncViewState(),
        loadPairing: @escaping PairingLoader,
        loadSecret: @escaping SecretLoader,
        collect: @escaping Collector,
        synchronizeRemote: @escaping RemoteSynchronizer,
        localPendingCount: @escaping LocalPendingCounter
    ) {
        state = initialState
        self.loadPairing = loadPairing
        self.loadSecret = loadSecret
        self.collect = collect
        self.synchronizeRemote = synchronizeRemote
        self.localPendingCount = localPendingCount
    }

    func currentState() -> SyncViewState {
        state
    }

    func setPaused(_ paused: Bool) {
        state.isPaused = paused
    }

    func setAuthorizationStates(
        _ authorizationStates: [HealthDataGroup: AuthorizationGroupState]
    ) {
        state.authorizationStates = authorizationStates
    }

    func setPaired(_ paired: Bool) {
        state.isPaired = paired
        if paired, state.errorCategory == .pairing {
            state.errorCategory = nil
        }
    }

    func sync(trigger: SyncTrigger, now: Date = Date()) async -> SyncViewState {
        guard !state.isPaused else {
            state.isSyncing = false
            return state
        }
        guard !syncInProgress else {
            return state
        }
        guard let configuration = loadPairing(),
              (try? loadSecret(configuration.deviceID)) != nil else {
            state.isPaired = false
            state.errorCategory = .pairing
            state.localPendingCount = await localPendingCount()
            return state
        }

        syncInProgress = true
        state.isPaired = true
        state.isSyncing = true
        state.errorCategory = nil

        do {
            try await collect(configuration.deviceID, now)
            let serverStatus = try await synchronizeRemote(configuration, now)
            state.localPendingCount = await localPendingCount()
            state.serverProcessingBacklogCount = max(
                0,
                serverStatus.serverProcessingBacklogCount
            )
            state.serverStatus = Self.boundedServerStatus(serverStatus.serverStatus)
            state.lastSuccessAt = now
        } catch is CancellationError {
            state.localPendingCount = await localPendingCount()
        } catch {
            state.localPendingCount = await localPendingCount()
            state.errorCategory = Self.category(for: error)
        }
        state.isSyncing = false
        syncInProgress = false
        return state
    }

    private static func category(for error: Error) -> SyncErrorCategory {
        if let clientError = error as? HealthServerClientError {
            switch clientError.category {
            case .network: .network
            case .timeout: .timeout
            case .server, .timestampCollision: .server
            case .contract: .contract
            case .pairing: .pairing
            case .conflict: .conflict
            }
        } else if error is HealthAuthorizationError {
            .healthData
        } else {
            .unknown
        }
    }

    private static func boundedServerStatus(_ value: String) -> String {
        let allowed = Set(["ok", "degraded", "unavailable"])
        return allowed.contains(value) ? value : "unknown"
    }
}
