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
    var serverStatusIsCurrent = false
    var errorCategory: SyncErrorCategory?
    var isRelay = false
    var relayDataMode: RelayDataMode = .synthetic
    var relayPendingUpload = 0
    var relayAwaitingMac = 0
    var relayNeedsAttention = 0
    var relayCommittedCount: UInt64 = 0
    var relayLastSyncedAt: Date?
    var relayLocalIssue: String?

    var errorText: String? {
        if isRelay, errorCategory != nil {
            return "同步未完成，未确认批次保留在本机。请检查连接、受保护存储和配对；容量不足时先等待 Mac 确认。"
        }
        return errorCategory?.userMessage
    }
}

final class SyncPauseState: @unchecked Sendable {
    private let lock = NSLock()
    private var paused: Bool

    init(paused: Bool = false) {
        self.paused = paused
    }

    func setPaused(_ paused: Bool) {
        lock.lock()
        self.paused = paused
        lock.unlock()
    }

    func isPaused() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return paused
    }
}

actor SyncCoordinator {
    typealias PairingLoader = @Sendable () -> PairingConfiguration?
    typealias SecretLoader = @Sendable (String) throws -> Data?
    typealias Collector = @Sendable (String, Date) async throws -> Void
    typealias RemoteSynchronizer = @Sendable (
        PairingConfiguration,
        Date,
        SyncTrigger
    ) async throws -> ServerSyncStatus
    typealias LocalPendingCounter = @Sendable () async -> Int

    private let loadPairing: PairingLoader
    private let loadSecret: SecretLoader
    private let collect: Collector
    private let synchronizeRemote: RemoteSynchronizer
    private let localPendingCount: LocalPendingCounter
    nonisolated private let pauseState: SyncPauseState
    private var state: SyncViewState
    private var syncInProgress = false

    init(
        initialState: SyncViewState = SyncViewState(),
        loadPairing: @escaping PairingLoader,
        loadSecret: @escaping SecretLoader,
        collect: @escaping Collector,
        synchronizeRemote: @escaping RemoteSynchronizer,
        localPendingCount: @escaping LocalPendingCounter,
        pauseState: SyncPauseState = SyncPauseState()
    ) {
        state = initialState
        self.loadPairing = loadPairing
        self.loadSecret = loadSecret
        self.collect = collect
        self.synchronizeRemote = synchronizeRemote
        self.localPendingCount = localPendingCount
        self.pauseState = pauseState
    }

    func currentState() -> SyncViewState {
        state
    }

    nonisolated func isPaused() -> Bool { pauseState.isPaused() }

    nonisolated func setPaused(_ paused: Bool) {
        pauseState.setPaused(paused)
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

    func resetAfterRemoval(deleteLocal: Bool) async {
        pauseState.setPaused(true)
        state = SyncViewState(isPaused: true,
                              authorizationStates: deleteLocal ? [:] : state.authorizationStates,
                              localPendingCount: await localPendingCount())
    }

    func sync(trigger: SyncTrigger, now: Date = Date()) async -> SyncViewState {
        state.isPaused = pauseState.isPaused()
        state.serverStatusIsCurrent = false
        guard !state.isPaused else {
            state.isSyncing = false
            state.localPendingCount = await localPendingCount()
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
        } catch is CancellationError {
            state.localPendingCount = await localPendingCount()
            return finishSync()
        } catch {
            state.errorCategory = .healthData
        }

        state.isPaused = pauseState.isPaused()
        guard !state.isPaused else {
            state.localPendingCount = await localPendingCount()
            return finishSync()
        }

        do {
            let serverStatus = try await synchronizeRemote(configuration, now, trigger)
            state.localPendingCount = await localPendingCount()
            state.serverProcessingBacklogCount = max(
                0,
                serverStatus.serverProcessingBacklogCount
            )
            state.serverStatus = Self.boundedServerStatus(serverStatus.serverStatus)
            state.lastSuccessAt = try Self.serverLastSuccessDate(serverStatus.lastSuccessAt)
            state.serverStatusIsCurrent = true
        } catch is CancellationError {
            state.localPendingCount = await localPendingCount()
        } catch {
            state.localPendingCount = await localPendingCount()
            state.errorCategory = Self.remoteCategory(for: error)
        }
        return finishSync()
    }

    private func finishSync() -> SyncViewState {
        state.isPaused = pauseState.isPaused()
        state.isSyncing = false
        syncInProgress = false
        return state
    }

    private static func remoteCategory(for error: Error) -> SyncErrorCategory {
        if let clientError = error as? HealthServerClientError {
            switch clientError.category {
            case .network: .network
            case .timeout: .timeout
            case .server, .timestampCollision: .server
            case .contract: .contract
            case .pairing: .pairing
            case .conflict: .conflict
            }
        } else {
            .unknown
        }
    }

    private static func boundedServerStatus(_ value: String) -> String {
        let allowed = Set(["ok", "degraded", "unavailable"])
        return allowed.contains(value) ? value : "unknown"
    }

    private static func serverLastSuccessDate(_ value: String?) throws -> Date? {
        guard let value else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) {
            return date
        }
        let standard = ISO8601DateFormatter()
        guard let date = standard.date(from: value) else {
            throw HealthServerClientError(category: .contract, isRetryable: false)
        }
        return date
    }
}
