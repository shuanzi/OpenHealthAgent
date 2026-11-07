import Foundation
import HealthKit

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var syncState: SyncViewState
    @Published private(set) var removalMessage: String?
    @Published private(set) var removalActive = false
    @Published private(set) var pairingValidationMessage: String?
    @Published private(set) var selectedGroups: Set<HealthDataGroup>
    let isAvailable: Bool
    let unavailableMessage: String?

    private let coordinator: SyncCoordinator
    private let authorizationRequest: @Sendable (
        Set<HealthDataGroup>
    ) async throws -> [HealthDataGroup: AuthorizationGroupState]
    private let selectionSave: @Sendable (Set<HealthDataGroup>) throws -> Void
    private let pairingValidate: @Sendable (
        PairingConfiguration,
        Data
    ) async throws -> Void
    private let pairingCommit: @Sendable (
        PairingConfiguration,
        Data
    ) async throws -> Void
    private let retryFailedItems: @Sendable () async throws -> Void
    private let networkMonitor: NetworkMonitor?
    private var syncOperationActive = false
    private var pairingOperationActive = false
    private var authorizationOperationActive = false
    private let removeBridgeData: @Sendable (BridgeRemovalAction) async throws -> Void
    private let pendingRemoval: @Sendable () -> Bool
    private let persistPause: @Sendable (Bool) -> Void

    init(
        coordinator: SyncCoordinator,
        initialState: SyncViewState = SyncViewState(),
        selectedGroups: Set<HealthDataGroup> = Set(HealthDataGroup.allCases),
        authorizationRequest: @escaping @Sendable (
            Set<HealthDataGroup>
        ) async throws -> [HealthDataGroup: AuthorizationGroupState],
        selectionSave: @escaping @Sendable (Set<HealthDataGroup>) throws -> Void,
        pairingValidate: @escaping @Sendable (
            PairingConfiguration,
            Data
        ) async throws -> Void,
        pairingCommit: @escaping @Sendable (
            PairingConfiguration,
            Data
        ) async throws -> Void,
        retryFailedItems: @escaping @Sendable () async throws -> Void,
        removeBridgeData: @escaping @Sendable (BridgeRemovalAction) async throws -> Void = { _ in throw CancellationError() },
        pendingRemoval: @escaping @Sendable () -> Bool = { false },
        persistPause: @escaping @Sendable (Bool) -> Void = { _ in },
        networkMonitor: NetworkMonitor? = nil,
        isAvailable: Bool = true,
        unavailableMessage: String? = nil
    ) {
        self.coordinator = coordinator
        syncState = initialState
        self.selectedGroups = selectedGroups
        self.authorizationRequest = authorizationRequest
        self.selectionSave = selectionSave
        self.pairingValidate = pairingValidate
        self.pairingCommit = pairingCommit
        self.retryFailedItems = retryFailedItems
        self.removeBridgeData = removeBridgeData
        self.pendingRemoval = pendingRemoval
        self.persistPause = persistPause
        self.networkMonitor = networkMonitor
        self.isAvailable = isAvailable
        self.unavailableMessage = unavailableMessage
        networkMonitor?.onNetworkRestored = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.sync(trigger: .networkRestored)
            }
        }
    }

    var isOnboardingComplete: Bool {
        isAvailable && syncState.isPaired && hasRequestedAllSelectedGroups
    }

    func startNetworkMonitoring() {
        guard isAvailable else { return }
        networkMonitor?.start()
    }

    func stopNetworkMonitoring() {
        guard isAvailable else { return }
        networkMonitor?.stop()
    }

    func setGroup(_ group: HealthDataGroup, selected: Bool) {
        guard isAvailable, !pendingRemoval(), !pairingOperationActive, !removalActive, !syncOperationActive else { return }
        var next = selectedGroups
        if selected {
            next.insert(group)
        } else {
            guard next.count > 1 else { return }
            next.remove(group)
        }
        do {
            try selectionSave(next)
            selectedGroups = next
        } catch {
            syncState.errorCategory = .unknown
        }
    }

    func requestAuthorization() async {
        guard isAvailable, !pendingRemoval(), !pairingOperationActive, !removalActive, !syncOperationActive else { return }
        authorizationOperationActive = true
        defer { authorizationOperationActive = false }
        let groups = selectedGroups
        guard !groups.isEmpty else {
            syncState.errorCategory = .healthData
            return
        }
        do {
            try selectionSave(groups)
            let states = try await authorizationRequest(groups)
            await coordinator.setAuthorizationStates(states)
            syncState = await coordinator.currentState()
            if syncState.isPaired, hasRequestedAllSelectedGroups {
                await sync(trigger: .manual)
            }
        } catch {
            var next = await coordinator.currentState()
            next.errorCategory = .healthData
            syncState = next
        }
    }

    func savePairing(serverURL: String, deviceID: String, secret: String) async {
        guard isAvailable else { return }
        guard !pendingRemoval(), !removalActive, !syncOperationActive, !pairingOperationActive else {
            pairingValidationMessage = "同步进行中，暂时无法更新配对"
            return
        }
        pairingOperationActive = true
        do {
            let trimmedDeviceID = deviceID.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedSecret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let validatedURL = LocalServerURLValidator.validate(serverURL),
                  !trimmedDeviceID.isEmpty,
                  !trimmedSecret.isEmpty else {
                throw PairingInputError.invalid
            }
            let configuration = PairingConfiguration(
                serverURL: validatedURL,
                deviceID: trimmedDeviceID
            )
            let secretData = Data(trimmedSecret.utf8)
            try await pairingValidate(configuration, secretData)
            try await pairingCommit(configuration, secretData)
            pairingOperationActive = false
            pairingValidationMessage = nil
            await coordinator.setPaired(true)
            syncState = await coordinator.currentState()
            if hasRequestedAllSelectedGroups {
                await sync(trigger: .manual)
            }
        } catch {
            pairingOperationActive = false
            if error as? SecurePairingCommitError == .pendingOutboxForPreviousDevice {
                pairingValidationMessage = "仍有待上传数据，完成或清空当前设备队列后才能更换 device ID"
            } else {
                pairingValidationMessage = "无法验证本地 Server 配对，请检查地址、device ID、secret 与设备时钟"
            }
        }
    }

    func syncNow() async {
        await sync(trigger: .manual)
    }

    func syncOnForeground() async {
        await sync(trigger: .foreground)
    }

    func retryFailed() async {
        guard isAvailable, !pendingRemoval(), !pairingOperationActive, !removalActive, !syncOperationActive else { return }
        syncOperationActive = true
        do {
            try await retryFailedItems()
            syncOperationActive = false
            await sync(trigger: .manual)
        } catch {
            syncOperationActive = false
            var next = await coordinator.currentState()
            next.errorCategory = .unknown
            syncState = next
        }
    }

    func setPaused(_ paused: Bool) {
        guard isAvailable, !removalActive, paused || !pendingRemoval() else { return }
        persistPause(paused)
        syncState.isPaused = paused
        coordinator.setPaused(paused)
    }

    func removeLocalData(_ action: BridgeRemovalAction) async {
        guard isAvailable, !removalActive else { return }
        setPaused(true)
        guard !syncOperationActive, !pairingOperationActive, !authorizationOperationActive else {
            removalMessage = "已暂停新的同步，请等待当前操作结束后重试。"
            return
        }
        removalActive = true
        defer { removalActive = false }
        do {
            try await removeBridgeData(action)
            await coordinator.resetAfterRemoval(deleteLocal: action == .deleteLocal)
            syncState = await coordinator.currentState()
            if action == .deleteLocal { selectedGroups = Set(HealthDataGroup.allCases) }
            removalMessage = "本机操作已完成；云端数据仍保留，服务端凭据需另行撤销。"
        } catch {
            syncState.isPaused = true
            removalMessage = "本机清理未完成，同步保持暂停。请重试清理。"
        }
    }

    private func sync(trigger: SyncTrigger) async {
        guard isAvailable,
              !pendingRemoval(), !removalActive,
              !pairingOperationActive,
              !syncOperationActive,
              hasRequestedAllSelectedGroups else {
            return
        }
        syncOperationActive = true
        defer { syncOperationActive = false }
        syncState = await coordinator.sync(trigger: trigger)
    }

    private var hasRequestedAllSelectedGroups: Bool {
        !selectedGroups.isEmpty && selectedGroups.allSatisfy { group in
            (syncState.authorizationStates[group] ?? .notRequested) != .notRequested
        }
    }
}

extension AppModel {
    static func production() -> AppModel {
        production(build: buildProduction)
    }

    static func production(build: () throws -> AppModel) -> AppModel {
        do {
            return try build()
        } catch {
            return unavailable()
        }
    }

    private static func buildProduction() throws -> AppModel {
            let fileManager = FileManager.default
            let applicationSupport = try fileManager.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            ).appendingPathComponent("HealthBridge", isDirectory: true)
            try ProtectedFileStore.ensureDirectory(applicationSupport)

            let outboxStore = try FileOutboxStore(root: applicationSupport)
            let stateStore = try HealthStateStore(root: applicationSupport)
            let pairingStore = PairingStore()
            let secretStore = KeychainSecretStore()
            let selectionStore = HealthSelectionStore()
            let healthStore = HealthStoreAdapter()
            let statusTimestamps = SyncStatusTimestampCoordinator()
            let removal = BridgeRemovalController(pairing: pairingStore, secrets: secretStore) {
                try await outboxStore.removeAll()
                try await stateStore.removeAll()
                selectionStore.clear()
            }
            let pauseState = SyncPauseState(paused: removal.isPaused)
            let selectedCollector = SelectedHealthCollector(
                selectionStore: selectionStore
            ) { groups, deviceID, now in
                let reader = HealthKitReader(
                    healthStore: healthStore,
                    outboxStore: outboxStore,
                    stateStore: stateStore,
                    groups: groups
                )
                try await reader.collectIncremental(deviceID: deviceID, now: now)
            }
            let remotePipeline = RemoteSyncPipeline(
                outboxStore: outboxStore,
                secretStore: secretStore,
                statusTimestamps: statusTimestamps,
                pauseState: pauseState
            )
            let pairingValidator = CandidatePairingValidator(
                statusTimestamps: statusTimestamps
            )
            let existingPairing = pairingStore.load()
            let hasCompletePairing: Bool
            if let existingPairing {
                hasCompletePairing = (try secretStore.load(for: existingPairing.deviceID)) != nil
            } else {
                hasCompletePairing = false
            }
            let selectedGroups = selectionStore.selectedGroups()
            let initialState = SyncViewState(
                isPaired: hasCompletePairing,
                isPaused: removal.isPaused,
                authorizationStates: selectionStore.authorizationStates()
            )
            let coordinator = SyncCoordinator(
                initialState: initialState,
                loadPairing: { pairingStore.load() },
                loadSecret: { try secretStore.load(for: $0) },
                collect: { deviceID, now in
                    try await selectedCollector.collect(deviceID: deviceID, now: now)
                },
                synchronizeRemote: { configuration, now, trigger in
                    try await remotePipeline.synchronize(
                        configuration: configuration,
                        now: now,
                        trigger: trigger
                    )
                },
                localPendingCount: { await outboxStore.localPendingCount() },
                pauseState: pauseState
            )
            let authorizationManager = HealthAuthorizationManager(healthStore: healthStore)
            let authorizationRequester = PersistedAuthorizationRequester(
                selectionStore: selectionStore,
                requester: { groups in
                    try await authorizationManager.request(groups: groups)
                }
            )
            let pairingCommitter = SecurePairingCommitter(
                pairingStore: pairingStore,
                secretStore: secretStore,
                pendingDeviceIDs: { await outboxStore.pendingDeviceIDs() }
            )
            return AppModel(
                coordinator: coordinator,
                initialState: initialState,
                selectedGroups: selectedGroups,
                authorizationRequest: { groups in
                    try await authorizationRequester.request(groups: groups)
                },
                selectionSave: { try selectionStore.saveSelectedGroups($0) },
                pairingValidate: { configuration, candidateSecret in
                    _ = try await pairingValidator.validate(
                        configuration: configuration,
                        secret: candidateSecret
                    )
                },
                pairingCommit: { configuration, candidateSecret in
                    try await pairingCommitter.commit(
                        configuration,
                        secret: candidateSecret
                    )
                },
                retryFailedItems: { try await outboxStore.retryAllFailed() },
                removeBridgeData: { try await removal.perform($0) },
                pendingRemoval: { removal.hasPendingRemoval },
                persistPause: { removal.savePaused($0) },
                networkMonitor: NetworkMonitor()
            )
    }

    static func uiTest(stateName: String?) -> AppModel {
        switch stateName {
        case "status":
            testFixture(
                state: SyncViewState(
                    isPaired: true,
                    authorizationStates: Dictionary(
                        uniqueKeysWithValues: HealthDataGroup.allCases.map { ($0, .requested) }
                    ),
                    lastSuccessAt: Date(timeIntervalSince1970: 1_752_300_000),
                    localPendingCount: 4,
                    serverProcessingBacklogCount: 2,
                    serverStatus: "ok"
                )
            )
        case "error":
            testFixture(
                state: SyncViewState(
                    isPaired: true,
                    authorizationStates: Dictionary(
                        uniqueKeysWithValues: HealthDataGroup.allCases.map { ($0, .requested) }
                    ),
                    localPendingCount: 4,
                    serverProcessingBacklogCount: 2,
                    serverStatus: "unavailable",
                    errorCategory: .network
                )
            )
        case "unavailable":
            unavailable()
        case "paired-unrequested":
            testFixture(state: SyncViewState(isPaired: true))
        case "paired-partial-authorization":
            testFixture(
                state: SyncViewState(
                    isPaired: true,
                    authorizationStates: [.sleep: .requested]
                )
            )
        default:
            testFixture(state: SyncViewState())
        }
    }

    private static func unavailable() -> AppModel {
        let state = SyncViewState(errorCategory: .unknown)
        let coordinator = SyncCoordinator(
            initialState: state,
            loadPairing: { nil },
            loadSecret: { _ in nil },
            collect: { _, _ in },
            synchronizeRemote: { _, _, _ in throw CancellationError() },
            localPendingCount: { 0 }
        )
        return AppModel(
            coordinator: coordinator,
            initialState: state,
            selectedGroups: Set(HealthDataGroup.allCases),
            authorizationRequest: { _ in throw CancellationError() },
            selectionSave: { _ in throw CancellationError() },
            pairingValidate: { _, _ in throw CancellationError() },
            pairingCommit: { _, _ in throw CancellationError() },
            retryFailedItems: { throw CancellationError() },
            isAvailable: false,
            unavailableMessage: "无法打开受保护的本地存储。为保护健康数据，HealthBridge 已停止授权、配对与同步。"
        )
    }

    private static func testFixture(state: SyncViewState) -> AppModel {
        let coordinator = SyncCoordinator(
            initialState: state,
            loadPairing: { nil },
            loadSecret: { _ in nil },
            collect: { _, _ in },
            synchronizeRemote: { _, _, _ in
                ServerSyncStatus(
                    deviceID: "ui-test",
                    lastBatchAt: nil,
                    lastSuccessAt: nil,
                    serverProcessingBacklogCount: 0,
                    serverStatus: "ok"
                )
            },
            localPendingCount: { state.localPendingCount }
        )
        return AppModel(
            coordinator: coordinator,
            initialState: state,
            selectedGroups: Set(HealthDataGroup.allCases),
            authorizationRequest: { groups in
                Dictionary(uniqueKeysWithValues: groups.map { ($0, .requested) })
            },
            selectionSave: { _ in },
            pairingValidate: { _, _ in },
            pairingCommit: { _, _ in },
            retryFailedItems: {}
        )
    }
}

private enum PairingInputError: Error {
    case invalid
}

struct SelectedHealthCollector: Sendable {
    typealias Collector = @Sendable (
        Set<HealthDataGroup>,
        String,
        Date
    ) async throws -> Void

    let selectionStore: HealthSelectionStore
    let collector: Collector

    func collect(deviceID: String, now: Date) async throws {
        let groups = selectionStore.selectedGroups()
        guard !groups.isEmpty else {
            throw HealthSelectionStoreError.emptySelection
        }
        try await collector(groups, deviceID, now)
    }
}

actor RemoteSyncPipeline {
    private let outboxStore: FileOutboxStore
    private let secretStore: SecretStoring
    private var configuration: PairingConfiguration?
    private var client: HealthServerClient?
    private var uploader: OutboxUploader?
    private let protocolClasses: [AnyClass]?
    private let uploadTimestampSource: () -> Int
    private let statusTimestamps: SyncStatusTimestampCoordinator
    private let pauseState: SyncPauseState

    init(
        outboxStore: FileOutboxStore,
        secretStore: SecretStoring,
        protocolClasses: [AnyClass]? = nil,
        uploadTimestampSource: @escaping () -> Int = {
            Int(Date().timeIntervalSince1970)
        },
        statusTimestamps: SyncStatusTimestampCoordinator = SyncStatusTimestampCoordinator(),
        pauseState: SyncPauseState = SyncPauseState()
    ) {
        self.outboxStore = outboxStore
        self.secretStore = secretStore
        self.protocolClasses = protocolClasses
        self.uploadTimestampSource = uploadTimestampSource
        self.statusTimestamps = statusTimestamps
        self.pauseState = pauseState
    }

    func synchronize(
        configuration nextConfiguration: PairingConfiguration,
        now: Date,
        trigger: SyncTrigger
    ) async throws -> ServerSyncStatus {
        if configuration != nextConfiguration || client == nil || uploader == nil {
            let nextClient = HealthServerClient(
                configuration: nextConfiguration,
                secretStore: secretStore,
                protocolClasses: protocolClasses,
                timestampSource: uploadTimestampSource
            )
            configuration = nextConfiguration
            client = nextClient
            uploader = OutboxUploader(
                store: outboxStore,
                client: nextClient,
                timestampSource: uploadTimestampSource,
                shouldContinue: { [pauseState] in !pauseState.isPaused() }
            )
        }
        guard let client, let uploader else {
            throw HealthServerClientError(category: .pairing, isRetryable: false)
        }
        if trigger == .networkRestored {
            try await outboxStore.retryScheduledFailures()
        }
        let outcome = try await uploader.uploadEligible(now: now)
        if outcome.stoppedEarly || pauseState.isPaused() {
            throw CancellationError()
        }
        let persistedFailures = OutboxUploadOutcome(
            failureCategories: try await outboxStore.failedItemCategories()
        )
        if let failure = persistedFailures.firstFailure {
            throw Self.clientError(for: failure)
        }
        let timestamp = try await statusTimestamps.nextTimestamp(
            for: nextConfiguration.deviceID
        )
        return try await client.fetchSyncStatus(timestamp: timestamp)
    }

    private static func clientError(
        for category: OutboxFailureCategory
    ) -> HealthServerClientError {
        switch category {
        case .network:
            HealthServerClientError(category: .network, isRetryable: true)
        case .timeout:
            HealthServerClientError(category: .timeout, isRetryable: true)
        case .server, .timestampCollision:
            HealthServerClientError(category: .server, isRetryable: true)
        case .contract:
            HealthServerClientError(category: .contract, isRetryable: false)
        case .pairing:
            HealthServerClientError(category: .pairing, isRetryable: false)
        case .conflict:
            HealthServerClientError(category: .conflict, isRetryable: false)
        }
    }
}

private final class CandidateSecretStore: SecretStoring, @unchecked Sendable {
    private let deviceID: String
    private let secret: Data

    init(deviceID: String, secret: Data) {
        self.deviceID = deviceID
        self.secret = secret
    }

    func save(_ secret: Data, for deviceID: String) throws {}

    func load(for deviceID: String) throws -> Data? {
        deviceID == self.deviceID ? secret : nil
    }

    func delete(for deviceID: String) throws {}
}

struct CandidatePairingValidator: Sendable {
    let protocolClasses: [AnyClass]?
    let statusTimestamps: SyncStatusTimestampCoordinator

    init(
        protocolClasses: [AnyClass]? = nil,
        statusTimestamps: SyncStatusTimestampCoordinator = SyncStatusTimestampCoordinator()
    ) {
        self.protocolClasses = protocolClasses
        self.statusTimestamps = statusTimestamps
    }

    func validate(
        configuration: PairingConfiguration,
        secret: Data
    ) async throws -> ServerSyncStatus {
        let candidateStore = CandidateSecretStore(
            deviceID: configuration.deviceID,
            secret: secret
        )
        let client = HealthServerClient(
            configuration: configuration,
            secretStore: candidateStore,
            protocolClasses: protocolClasses
        )
        let timestamp = try await statusTimestamps.nextTimestamp(
            for: configuration.deviceID
        )
        return try await client.fetchSyncStatus(timestamp: timestamp)
    }
}

actor SyncStatusTimestampCoordinator {
    typealias Sleeper = @Sendable () async throws -> Void

    private let wallClock: @Sendable () -> Int
    private let sleeper: Sleeper
    private var lastTimestampByDevice: [String: Int] = [:]

    init(
        wallClock: @escaping @Sendable () -> Int = {
            Int(Date().timeIntervalSince1970)
        },
        sleeper: @escaping Sleeper = {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    ) {
        self.wallClock = wallClock
        self.sleeper = sleeper
    }

    func nextTimestamp(for deviceID: String) async throws -> Int {
        while true {
            try Task.checkCancellation()
            let now = wallClock()
            if let lastTimestamp = lastTimestampByDevice[deviceID],
               now <= lastTimestamp {
                try await sleeper()
                continue
            }
            lastTimestampByDevice[deviceID] = now
            return now
        }
    }
}

struct PersistedAuthorizationRequester: Sendable {
    typealias Requester = @Sendable (
        Set<HealthDataGroup>
    ) async throws -> [HealthDataGroup: AuthorizationGroupState]

    let selectionStore: HealthSelectionStore
    let requester: Requester

    func request(
        groups: Set<HealthDataGroup>
    ) async throws -> [HealthDataGroup: AuthorizationGroupState] {
        _ = try await requester(groups)
        selectionStore.markAuthorizationRequested(groups)
        return selectionStore.authorizationStates()
    }
}
