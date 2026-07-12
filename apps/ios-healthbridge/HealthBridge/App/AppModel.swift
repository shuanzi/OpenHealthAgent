import Foundation
import HealthKit

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var syncState: SyncViewState
    @Published private(set) var pairingValidationMessage: String?

    private let coordinator: SyncCoordinator
    private let authorizationRequest: @Sendable (
        Set<HealthDataGroup>
    ) async throws -> [HealthDataGroup: AuthorizationGroupState]
    private let pairingSave: @Sendable (String, String, String) throws -> Void
    private let retryFailedItems: @Sendable () async throws -> Void
    private let networkMonitor: NetworkMonitor?

    init(
        coordinator: SyncCoordinator,
        initialState: SyncViewState = SyncViewState(),
        authorizationRequest: @escaping @Sendable (
            Set<HealthDataGroup>
        ) async throws -> [HealthDataGroup: AuthorizationGroupState],
        pairingSave: @escaping @Sendable (String, String, String) throws -> Void,
        retryFailedItems: @escaping @Sendable () async throws -> Void,
        networkMonitor: NetworkMonitor? = nil
    ) {
        self.coordinator = coordinator
        syncState = initialState
        self.authorizationRequest = authorizationRequest
        self.pairingSave = pairingSave
        self.retryFailedItems = retryFailedItems
        self.networkMonitor = networkMonitor
        networkMonitor?.onNetworkRestored = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.sync(trigger: .networkRestored)
            }
        }
    }

    var isOnboardingComplete: Bool {
        syncState.isPaired
    }

    func startNetworkMonitoring() {
        networkMonitor?.start()
    }

    func stopNetworkMonitoring() {
        networkMonitor?.stop()
    }

    func requestAuthorization(
        groups: Set<HealthDataGroup> = Set(HealthDataGroup.allCases)
    ) async {
        do {
            let states = try await authorizationRequest(groups)
            await coordinator.setAuthorizationStates(states)
            syncState = await coordinator.currentState()
        } catch {
            var next = await coordinator.currentState()
            next.errorCategory = .healthData
            syncState = next
        }
    }

    func savePairing(serverURL: String, deviceID: String, secret: String) async {
        do {
            try pairingSave(serverURL, deviceID, secret)
            pairingValidationMessage = nil
            await coordinator.setPaired(true)
            syncState = await coordinator.sync(trigger: .manual)
        } catch {
            pairingValidationMessage = "请输入有效的本地 Server、device ID 和 secret"
        }
    }

    func syncNow() async {
        await sync(trigger: .manual)
    }

    func syncOnForeground() async {
        await sync(trigger: .foreground)
    }

    func retryFailed() async {
        do {
            try await retryFailedItems()
            await sync(trigger: .manual)
        } catch {
            var next = await coordinator.currentState()
            next.errorCategory = .unknown
            syncState = next
        }
    }

    func setPaused(_ paused: Bool) {
        syncState.isPaused = paused
        Task { [weak self] in
            guard let self else { return }
            await coordinator.setPaused(paused)
            syncState = await coordinator.currentState()
        }
    }

    private func sync(trigger: SyncTrigger) async {
        syncState = await coordinator.sync(trigger: trigger)
    }
}

extension AppModel {
    static func production() -> AppModel {
        do {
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
            let healthStore = HealthStoreAdapter()
            let reader = HealthKitReader(
                healthStore: healthStore,
                outboxStore: outboxStore,
                stateStore: stateStore
            )
            let remotePipeline = RemoteSyncPipeline(
                outboxStore: outboxStore,
                secretStore: secretStore
            )
            let existingPairing = pairingStore.load()
            let hasCompletePairing: Bool
            if let existingPairing {
                hasCompletePairing = (try secretStore.load(for: existingPairing.deviceID)) != nil
            } else {
                hasCompletePairing = false
            }
            let initialState = SyncViewState(isPaired: hasCompletePairing)
            let coordinator = SyncCoordinator(
                initialState: initialState,
                loadPairing: { pairingStore.load() },
                loadSecret: { try secretStore.load(for: $0) },
                collect: { deviceID, now in
                    try await reader.collectIncremental(deviceID: deviceID, now: now)
                },
                synchronizeRemote: { configuration, now in
                    try await remotePipeline.synchronize(
                        configuration: configuration,
                        now: now
                    )
                },
                localPendingCount: { await outboxStore.localPendingCount() }
            )
            let authorizationManager = HealthAuthorizationManager(healthStore: healthStore)
            return AppModel(
                coordinator: coordinator,
                initialState: initialState,
                authorizationRequest: { groups in
                    try await authorizationManager.request(groups: groups)
                },
                pairingSave: { rawURL, rawDeviceID, rawSecret in
                    let deviceID = rawDeviceID.trimmingCharacters(in: .whitespacesAndNewlines)
                    let secret = rawSecret.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let serverURL = LocalServerURLValidator.validate(rawURL),
                          !deviceID.isEmpty,
                          !secret.isEmpty else {
                        throw PairingInputError.invalid
                    }
                    try secretStore.save(Data(secret.utf8), for: deviceID)
                    try pairingStore.save(
                        PairingConfiguration(serverURL: serverURL, deviceID: deviceID)
                    )
                },
                retryFailedItems: { try await outboxStore.retryAllFailed() },
                networkMonitor: NetworkMonitor()
            )
        } catch {
            return testFixture(state: SyncViewState(errorCategory: .unknown))
        }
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
                    localPendingCount: 4,
                    serverProcessingBacklogCount: 2,
                    serverStatus: "unavailable",
                    errorCategory: .network
                )
            )
        default:
            testFixture(state: SyncViewState())
        }
    }

    private static func testFixture(state: SyncViewState) -> AppModel {
        let coordinator = SyncCoordinator(
            initialState: state,
            loadPairing: { nil },
            loadSecret: { _ in nil },
            collect: { _, _ in },
            synchronizeRemote: { _, _ in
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
            authorizationRequest: { groups in
                Dictionary(uniqueKeysWithValues: groups.map { ($0, .requested) })
            },
            pairingSave: { _, _, _ in },
            retryFailedItems: {}
        )
    }
}

private enum PairingInputError: Error {
    case invalid
}

private actor RemoteSyncPipeline {
    private let outboxStore: FileOutboxStore
    private let secretStore: SecretStoring
    private var configuration: PairingConfiguration?
    private var client: HealthServerClient?
    private var uploader: OutboxUploader?

    init(outboxStore: FileOutboxStore, secretStore: SecretStoring) {
        self.outboxStore = outboxStore
        self.secretStore = secretStore
    }

    func synchronize(
        configuration nextConfiguration: PairingConfiguration,
        now: Date
    ) async throws -> ServerSyncStatus {
        if configuration != nextConfiguration || client == nil || uploader == nil {
            let nextClient = HealthServerClient(
                configuration: nextConfiguration,
                secretStore: secretStore
            )
            configuration = nextConfiguration
            client = nextClient
            uploader = OutboxUploader(store: outboxStore, client: nextClient)
        }
        guard let client, let uploader else {
            throw HealthServerClientError(category: .pairing, isRetryable: false)
        }
        try await uploader.uploadEligible(now: now)
        return try await client.fetchSyncStatus()
    }
}
