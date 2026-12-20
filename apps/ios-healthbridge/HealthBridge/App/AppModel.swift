import Foundation
#if DEBUG
import CryptoKit
#endif
import HealthKit
import RelayPhone
import RelaySecurity
import UIKit

enum FamilyMailboxState: Equatable {
    case sending, waiting, unavailable, expired
}

/// Display-only facts for the current in-memory sync session; never restored from receipts.
struct RelaySyncSessionProgress: Equatable {
    var isReading = false
    var completedTypes = 0
    var totalTypes = 0
    var currentTypeLabel: String?
    var lastQueriedTypeCount = 0
    var sessionInitialUnconfirmed = 0
    var sessionEnqueuedBatches = 0
    var sessionA2Confirmed = 0
    var rateLimitedUntil: Date?
    var pacedUploadUntil: Date?

    var sessionDenominator: Int { sessionInitialUnconfirmed + sessionEnqueuedBatches }
}

struct RelaySyncBatchProgress: Equatable {
    let total: Int
    let reachedA1: Int
    let confirmedA2: Int
    var a1Fraction: Double { Double(reachedA1) / Double(total) }
    var a2Fraction: Double { Double(confirmedA2) / Double(total) }
    var a1Percent: Int { reachedA1 * 100 / total }
    var a2Percent: Int { confirmedA2 * 100 / total }
}

enum RelaySyncDateFormat {
    static func cutoff(_ date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}

struct HistoricalAccessRestriction: Equatable {
    let earliestDate: Date
    let latestDate: Date
    let restrictedTypeCount: Int
    let totalSelectedTypeCount: Int

    var formattedDates: String {
        let earliest = RelaySyncDateFormat.cutoff(earliestDate)
        let latest = RelaySyncDateFormat.cutoff(latestDate)
        return earliest == latest ? earliest : "\(earliest) 至 \(latest)"
    }
}

struct PreparedDirectPairing: Sendable {
    let configuration: PairingConfiguration?
    let hasSecret: Bool
}

struct PreparedProductionStores: Sendable {
    let root: URL
    let syntheticState: HealthStateStore
    let personalState: HealthStateStore
    let directState: HealthStateStore
    let outbox: FileOutboxStore
    let syntheticOutbox: PhoneOutbox
    let personalOutbox: PhoneOutbox
    let syntheticStartup: RelayPreparedStartup
    let personalStartup: RelayPreparedStartup
    let directPairing: PreparedDirectPairing

    func close() async {
        await syntheticState.close()
        await personalState.close()
        await directState.close()
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var syncState: SyncViewState {
        didSet {
            if oldValue.isPaired != syncState.isPaired || oldValue.relayDataMode != syncState.relayDataMode {
                clearDailyCache()
            }
        }
    }
    @Published private(set) var removalMessage: String?
    @Published private(set) var removalActive = false { didSet { resumePendingForegroundWake() } }
    @Published private(set) var localDataResetVersion = 0
    @Published private(set) var pairingValidationMessage: String?
    @Published private(set) var selectedGroups: Set<HealthDataGroup>
    @Published private(set) var pairingConfiguration: PairingConfiguration?
    @Published private(set) var isRelayMode = false
    @Published private(set) var relayEnrollment: String?
    @Published private(set) var relayFingerprint: String?
    @Published private(set) var familyResponse: PhoneFamilyResponse?
    @Published private(set) var familyMailboxState: FamilyMailboxState?
    @Published private(set) var isFamilyOnboarding = false
    @Published private(set) var familyCollectionResult: HealthCollectionResult?
    @Published private(set) var historicalSyncCutoff: Date?
    @Published private(set) var historicalBackfillPending = false
    @Published private(set) var collectionPending = false
    @Published private(set) var historicalBackfillMessage: String? {
        didSet { historicalBackfillMessageIsCoverage = false }
    }
    private var historicalBackfillMessageIsCoverage = false
    @Published private(set) var limitedHistoricalAccess: HistoricalAccessRestriction? {
        didSet {
            if limitedHistoricalAccess != oldValue { clearDailyCache() }
            if limitedHistoricalAccess != oldValue, historicalBackfillMessageIsCoverage {
                historicalBackfillMessage = nil
            }
        }
    }
    private var historicalAccessGeneration = 0
    private(set) var historicalAccessRefreshTask: Task<Void, Never>?
    @Published private(set) var isCollectingBackfill = false
    @Published private(set) var isCollectingRelay = false
    @Published private(set) var sessionProgress = RelaySyncSessionProgress()
    @Published private(set) var collectionInterrupted = false
    private(set) var hasRelaySyncSession = false
    private(set) var sessionTrackedBatchIDs: Set<String> = []
    private(set) var sessionConfirmedBatchIDs: Set<String> = []
    private(set) var pendingPacedWake = false
    private var lastDeterminateProgress: RelaySyncBatchProgress?
    // Reuse the existing locked signal for synchronous Sendable HTTP continuation checks.
    private let relayForegroundStopped = SyncPauseState()
    private var relayProtectionStopped = SyncPauseState()
    private var relayRunsInForeground = false
    private var relayCollectionTask: Task<RelayCollectionOutcome, Error>?
    private var relayTransportTask: Task<PhoneOutboxPassResult, Error>?
    @Published private(set) var resultSnapshot: PhoneResultSnapshot?
    @Published private(set) var resultRefreshing = false { didSet { resumePendingForegroundWake() } }
    @Published private(set) var resultOperationActive = false { didSet { resumePendingForegroundWake() } }
    @Published private(set) var closingProtectedStoresCount = 0
    #if DEBUG
    var afterClosingProtectedStore: ((Int) async -> Void)?
    #endif
    @Published private(set) var resultLoadFailed = false
    private var resultTask: Task<Void, Never>?
    private var resultExpiryTask: Task<Void, Never>?
    private var resultViewGeneration = UUID()
    private let syntheticRelayController: RelayPhoneController?
    private let personalRelayController: RelayPhoneController?
    var dailyReader: (any DailyHealthReading)?
    private var dailyCache = DailyReadCache()
    @Published private(set) var dailyCacheGeneration = UUID()
    private var dailyFixtureScenario: String?
    private let relayHealthStore: any HealthStoreReading
    private let authorizationStateLoad: @Sendable () -> [HealthDataGroup: AuthorizationGroupState]
    private let savePendingRelayMode: @Sendable (RelayDataMode?) -> Void
    private let saveFamilyOnboarding: @Sendable (Bool) -> Void
    private var relayController: RelayPhoneController? {
        syncState.relayDataMode == .personal ? personalRelayController : syntheticRelayController
    }
    private var legacyCanSwitch: (() async -> Bool)?
    #if DEBUG
    private let syntheticQueueObservation = RM5QueueObservation.fromEnvironment(resultSession: AppModel.rm5ResultObservation)
    private var queueObservation: RM5QueueObservation? {
        syncState.relayDataMode == .synthetic ? syntheticQueueObservation : nil
    }
    private var currentRM5ResultObservation: String? {
        syncState.relayDataMode == .synthetic ? Self.rm5ResultObservation : nil
    }

    static let rm5BuildObservation = RM5QueueObservation.buildObservation()
    static let rm5ResultObservation: String? = {
        guard let session = ProcessInfo.processInfo.environment["RM5_RESULT_OBSERVATION"],
              rm5BuildObservation?.hasSuffix(":" + session) == true else { return nil }
        return session
    }()
    @Published private(set) var rm5ResultEvidence = ""
    let rm5USBCredential = RM5USBCredential.fromEnvironment()
    @Published private(set) var rm5USBRecipient: String?
    @Published private(set) var rm5USBStatus: String?
    private var rm5USBExpiryTask: Task<Void, Never>?

    func prepareRM5USBCredential() {
        guard syncState.relayDataMode == .synthetic, UIApplication.shared.isProtectedDataAvailable,
              let relayEnrollment, let rm5USBCredential else { return }
        rm5USBRecipient = rm5USBCredential.prepare(enrollment: relayEnrollment, offerFingerprint: relayFingerprint)
        guard rm5USBRecipient != nil else { return }
        rm5USBExpiryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(600)) } catch { return }
            self?.invalidateRM5USBCredential()
        }
    }

    func importRM5USBCredential(locallyVerified: Bool) async -> Bool {
        guard syncState.relayDataMode == .synthetic, locallyVerified, !isBusy, UIApplication.shared.isProtectedDataAvailable,
              !syncState.isPaired, let relayEnrollment, let rm5USBCredential else { return false }
        defer {
            rm5USBExpiryTask?.cancel()
            rm5USBExpiryTask = nil
            rm5USBRecipient = nil
        }
        do {
            let key = try rm5USBCredential.consume(enrollment: relayEnrollment, offerFingerprint: relayFingerprint)
            if rm5USBCredential.offline {
                guard key == Data("RM5-PUBLIC-USB-CREDENTIAL-TEST-1".utf8) else { throw RelayError.invalidProtocol }
            } else {
                let activated = await activateRelayPairing(uploadKey: RelayEnvelope.base64(key), locallyVerified: locallyVerified)
                guard activated else { throw RelayError.invalidProtocol }
            }
            rm5USBStatus = "PASS"
            return true
        } catch {
            rm5USBStatus = "FAIL"
            return false
        }
    }

    func invalidateRM5USBCredential() {
        rm5USBExpiryTask?.cancel()
        rm5USBExpiryTask = nil
        rm5USBCredential?.invalidate()
        rm5USBRecipient = nil
        rm5USBStatus = nil
    }
    #endif
    let isAvailable: Bool
    let isPreparingStorage: Bool
    let unavailableMessage: String?
    private(set) var protectedStores: [HealthStateStore] = []
    private(set) var isNetworkMonitoring = false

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
    @Published private(set) var syncOperationActive = false { didSet { resumePendingForegroundWake() } }
    @Published private(set) var pairingOperationActive = false { didSet { resumePendingForegroundWake() } }
    @Published private(set) var authorizationOperationActive = false { didSet { resumePendingForegroundWake() } }
    private let removeBridgeData: @Sendable (BridgeRemovalAction) async throws -> Void
    private let pendingRemoval: @Sendable () -> Bool
    private let persistPause: @Sendable (Bool) -> Void
    private let protectedDataAvailable: @MainActor () -> Bool
    private var consumedDrainDeadline: Date?
    private var lastRelayCollectionAttemptAt: Date?
    private static let relayCollectionRetryInterval: TimeInterval = 60

    init(
        coordinator: SyncCoordinator,
        initialState: SyncViewState = SyncViewState(),
        selectedGroups: Set<HealthDataGroup> = HealthDataGroup.coreGroups,
        pairingConfiguration: PairingConfiguration? = nil,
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
        isPreparingStorage: Bool = false,
        unavailableMessage: String? = nil,
        relayController: RelayPhoneController? = nil,
        personalRelayController: RelayPhoneController? = nil,
        relayHealthStore: any HealthStoreReading = HealthStoreAdapter(),
        authorizationStateLoad: @escaping @Sendable () -> [HealthDataGroup: AuthorizationGroupState] = { [:] },
        savePendingRelayMode: @escaping @Sendable (RelayDataMode?) -> Void = { _ in },
        saveFamilyOnboarding: @escaping @Sendable (Bool) -> Void = { _ in },
        protectedDataAvailable: @escaping @MainActor () -> Bool = { UIApplication.shared.isProtectedDataAvailable }
    ) {
        self.coordinator = coordinator
        syncState = initialState
        isRelayMode = initialState.isRelay
        self.selectedGroups = selectedGroups
        self.pairingConfiguration = pairingConfiguration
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
        self.isPreparingStorage = isPreparingStorage
        self.unavailableMessage = unavailableMessage
        syntheticRelayController = relayController
        self.personalRelayController = personalRelayController
        protectedStores = [relayController?.healthState, personalRelayController?.healthState].compactMap { $0 }
        self.relayHealthStore = relayHealthStore
        self.authorizationStateLoad = authorizationStateLoad
        self.savePendingRelayMode = savePendingRelayMode
        self.saveFamilyOnboarding = saveFamilyOnboarding
        self.protectedDataAvailable = protectedDataAvailable
        refreshHistoricalBackfillState()
        networkMonitor?.onNetworkRestored = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isClosingProtectedStores else { return }
                if self.isRelayMode, self.syncState.relayDataMode == .personal, self.relayForegroundStopped.isPaused() { return }
                await self.sync(trigger: .networkRestored)
            }
        }
    }

    deinit {
        resultExpiryTask?.cancel()
        historicalAccessRefreshTask?.cancel()
    }

    var isOnboardingComplete: Bool {
        isAvailable && syncState.isPaired && hasRequestedAllSelectedGroups
    }

    var isBusy: Bool {
        syncOperationActive || pairingOperationActive || authorizationOperationActive || removalActive || resultOperationActive || isClosingProtectedStores
    }

    var isClosingProtectedStores: Bool { closingProtectedStoresCount > 0 }
    var isProtectedStoreBusy: Bool { syncOperationActive || removalActive || isClosingProtectedStores }

    var onBackgroundDeliveryStateChanged: ((Set<HealthDataGroup>, Bool) -> Void)?
    private(set) var syncJournal: SyncJournal?
    private(set) var activeRelaySource: SyncLogEntry.Source?
    var onRelayDrained: ((_ readSelectedTypes: Bool) -> Void)?
    var onRelayBacklog: (() -> Void)?

    func syncBackgroundDeliveryRegistration() {
        let personal = isRelayMode && syncState.relayDataMode == .personal
        onBackgroundDeliveryStateChanged?(personal ? effectivePersonalReadGroups : [], personal && isBackgroundRelayEligible)
    }

    private var relayDataAvailable: Bool { protectedDataAvailable() && !relayProtectionStopped.isPaused() }

    var requiresRemovalRetry: Bool { pendingRemoval() }

    var isBackgroundRelayEligible: Bool {
        isAvailable && isRelayMode && syncState.relayDataMode == .personal && syncState.isPaired
            && !syncState.isPaused && !requiresRemovalRetry && hasRequestedAllSelectedGroups
    }

    var hasBackgroundResidualWork: Bool {
        collectionInterrupted || collectionPending || historicalBackfillPending || syncState.relayPendingUpload > 0
            || syncState.localPendingCount >= 400
    }

    var isFamilyRelay: Bool { isRelayMode && relayController?.draft?.family != nil }
    var effectivePersonalReadGroups: Set<HealthDataGroup> {
        isFamilyRelay ? selectedGroups : selectedGroups.intersection(HealthDataGroup.coreGroups)
    }

    var isCurrentHistoricalWindowRestricted: Bool {
        guard let restriction = limitedHistoricalAccess, let cutoff = historicalSyncCutoff else { return false }
        return restriction.latestDate > cutoff.addingTimeInterval(3600)
    }

    func isWindowRestrictedBySystem(_ window: HistoricalBackfillWindow, now: Date = Date()) -> Bool {
        guard let restriction = limitedHistoricalAccess else { return false }
        return restriction.latestDate > now.addingTimeInterval(-Double(window.rawValue) * 86_400 + 3600)
    }

    var historicalAccessRecoveryText: String? {
        guard let restriction = limitedHistoricalAccess else { return nil }
        return "系统当前限制 \(restriction.restrictedTypeCount) 项健康数据的历史读取（起点：\(restriction.formattedDates)）。请前往系统「健康 → 头像 → App → HealthBridge」改为「所有已记录的数据」，返回后在「设置 → 补同步历史数据」点击「重新扫描当前窗口」。"
    }

    private var canRefreshHistoricalAccessRestriction: Bool {
        isAvailable && isRelayMode && syncState.relayDataMode == .personal && syncState.isPaired
            && hasRequestedAllSelectedGroups && !removalActive && !pendingRemoval() && relayDataAvailable
    }

    private func clearHistoricalAccessRestriction() {
        historicalAccessGeneration &+= 1
        historicalAccessRefreshTask?.cancel()
        historicalAccessRefreshTask = nil
        limitedHistoricalAccess = nil
    }

    func scheduleHistoricalAccessRestrictionRefresh() {
        historicalAccessRefreshTask?.cancel()
        historicalAccessRefreshTask = nil
        historicalAccessGeneration &+= 1
        let generation = historicalAccessGeneration
        guard canRefreshHistoricalAccessRestriction else { limitedHistoricalAccess = nil; return }
        let types = Set<HKObjectType>(effectivePersonalReadGroups.flatMap { HealthDataCatalog.readTypes(for: $0) })
        let store = relayHealthStore
        // Keep permission metadata out of all sync/receipt/authorization wait chains.
        // Capture the store rather than self across the await so deinit can cancel the task.
        historicalAccessRefreshTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let dates = await store.earliestAuthorizedSampleDates(for: types)
            guard let self, generation == self.historicalAccessGeneration else { return }
            self.historicalAccessRefreshTask = nil
            guard !Task.isCancelled else { return }
            guard self.canRefreshHistoricalAccessRestriction else { self.limitedHistoricalAccess = nil; return }
            let selectedDates = dates.filter { types.contains($0.key) }.map(\.value)
            if let earliest = selectedDates.min(), let latest = selectedDates.max() {
                self.limitedHistoricalAccess = HistoricalAccessRestriction(earliestDate: earliest, latestDate: latest,
                    restrictedTypeCount: selectedDates.count, totalSelectedTypeCount: types.count)
            } else { self.limitedHistoricalAccess = nil }
        }
    }

    func refreshHistoricalAccessRestriction() async {
        scheduleHistoricalAccessRestrictionRefresh()
        // The model alone owns this task; a caller's cancellation must not cancel a shared refresh.
        let task = historicalAccessRefreshTask
        await task?.value
    }
    var hasRetainedPersonalOwner: Bool { relayController?.hasRetainedPersonalOwner == true }
    var hasPendingFamilyDraft: Bool { relayController?.hasPendingFamilyDraft == true }
    var familyMailboxID: String? {
        guard isRelayMode, !removalActive, !requiresRemovalRetry, hasPendingFamilyDraft, familyResponse != nil else { return nil }
        return relayController?.draft?.family?.mailbox?.mailboxID
    }

    var canViewResults: Bool {
        isRelayMode && syncState.isPaired && !removalActive && !pendingRemoval()
            && (relayController?.draft?.resultKeys != nil || hasResultFixture)
    }

    func refreshProcessingResults() {
        #if DEBUG
        if let resultFixture {
            showResultSnapshot(resultFixture)
            return
        }
        #endif
        guard canViewResults, relayDataAvailable, !isBusy,
              let outbox = relayController?.outbox else { return }
        resultRefreshing = true
        resultOperationActive = true
        resultLoadFailed = false
        let generation = resultViewGeneration
        resultTask = Task { [weak self] in
            // A refresh may persist ciphertext just before cancellation or the page closes.
            defer {
                self?.resultOperationActive = false
                self?.scheduleResultCacheExpiry()
            }
            do {
                let local = try await outbox.processingResults()
                guard let self, self.canPresentResults(generation) else { return }
                self.showResultSnapshot(local)
                self.scheduleResultCacheExpiry()
                #if DEBUG
                var prefetchOrder: Int?
                if self.currentRM5ResultObservation != nil {
                    let bytes = try await outbox.resultAcceptanceEvidence(for: local?.latest)
                    guard self.canPresentResults(generation) else { return }
                    guard let bytes else { throw PhoneOutboxError.invalidRelayResponse }
                    let object = try CanonicalJSON.object(bytes)
                    prefetchOrder = (object["proof"] as? [String: Any])?["order"] as? Int
                }
                #endif
                let refreshed = try await outbox.processingResults(refresh: true,
                    shouldContinue: { [coordinator = self.coordinator, protection = self.relayProtectionStopped,
                                       foreground = self.relayForegroundStopped] in
                        !coordinator.isPaused() && !protection.isPaused() && !foreground.isPaused()
                    })
                await self.refreshRelayTransportDeadlines(outbox)
                guard self.canPresentResults(generation) else { return }
                self.showResultSnapshot(refreshed)
                #if DEBUG
                if let session = self.currentRM5ResultObservation {
                    guard let refreshed, refreshed.availability == .waiting || refreshed.availability == .ready else {
                        throw PhoneOutboxError.invalidRelayResponse
                    }
                    let evidence = try await outbox.resultAcceptanceEvidence(for: refreshed.latest)
                    guard self.canPresentResults(generation) else { return }
                    guard let evidence else { throw PhoneOutboxError.invalidRelayResponse }
                    var object = try CanonicalJSON.object(evidence)
                    if let prefetchOrder { object["prefetch_order"] = prefetchOrder }
                    self.rm5ResultEvidence = session + ":" + String(decoding: try CanonicalJSON.encode(object), as: UTF8.self)
                }
                #endif
                self.resultRefreshing = false
                self.resultTask = nil
            } catch {
                guard let self, self.canPresentResults(generation) else { return }
                await self.refreshRelayTransportDeadlines(outbox)
                self.showResultSnapshot(nil)
                self.resultLoadFailed = true
                self.resultRefreshing = false
                self.resultTask = nil
            }
        }
    }

    private var hasResultFixture: Bool {
        #if DEBUG
        return resultFixture != nil
        #else
        return false
        #endif
    }

    #if DEBUG
    private var resultFixture: PhoneResultSnapshot?
    #endif

    func hideProcessingResults() {
        #if DEBUG
        rm5ResultEvidence = ""
        #endif
        resultViewGeneration = UUID()
        resultTask?.cancel()
        resultTask = nil
        resultSnapshot = nil
        resultRefreshing = false
        resultLoadFailed = false
    }

    private func canPresentResults(_ generation: UUID) -> Bool {
        resultViewGeneration == generation && !Task.isCancelled && canViewResults
            && UIApplication.shared.isProtectedDataAvailable
    }

    private func showResultSnapshot(_ snapshot: PhoneResultSnapshot?) {
        #if DEBUG
        rm5ResultEvidence = ""
        #endif
        resultSnapshot = snapshot
    }

    func scheduleResultCacheExpiry() {
        resultExpiryTask?.cancel()
        resultExpiryTask = nil
        guard !removalActive, !pendingRemoval(), UIApplication.shared.isProtectedDataAvailable,
              let relayController, let owner = relayController.draft, owner.resultKeys != nil else { return }
        let outbox = relayController.outbox
        resultExpiryTask = Task { [weak self] in
            while !Task.isCancelled && UIApplication.shared.isProtectedDataAvailable && self != nil {
                if let visible = self?.resultSnapshot?.expiresAt, visible <= Date() {
                    self?.showResultSnapshot(nil)
                }
                let stored = try? await outbox.pruneResultCache(for: owner)
                guard !Task.isCancelled else { return }
                let cutoff = [stored, self?.resultSnapshot?.expiresAt].compactMap { $0 }.min()
                guard let cutoff else { return }
                do { try await Task.sleep(for: .seconds(max(0, cutoff.timeIntervalSinceNow))) }
                catch { return }
            }
        }
    }

    func startNetworkMonitoring() {
        guard isAvailable else { return }
        isNetworkMonitoring = networkMonitor != nil
        networkMonitor?.start()
    }

    func stopNetworkMonitoring() {
        guard isAvailable else { return }
        isNetworkMonitoring = false
        networkMonitor?.stop()
    }

    func setGroup(_ group: HealthDataGroup, selected: Bool) {
        guard HealthDataGroup.coreGroups.contains(group) else { return }
        var next = selectedGroups
        if selected {
            next.insert(group)
        } else {
            next.remove(group)
        }
        _ = updateSelection(next)
    }

    @discardableResult
    func updateSelection(_ groups: Set<HealthDataGroup>) -> Bool {
        let core = groups.intersection(HealthDataGroup.coreGroups)
        guard isAvailable, !pendingRemoval(), !isBusy, !core.isEmpty else { return false }
        do {
            try persistSelection(core.union(selectedGroups.intersection([.optionalEnhanced])))
            return true
        } catch {
            syncState.errorCategory = .unknown
            return false
        }
    }

    var supportsOptionalEnhancedRead: Bool {
        isFamilyRelay && syncState.relayDataMode == .personal && syncState.isPaired
    }

    func setOptionalEnhancedEnabled(_ enabled: Bool) async -> Bool {
        guard isAvailable, supportsOptionalEnhancedRead, !pendingRemoval(), !isBusy else { return false }
        let ownsAuthorizationLock = enabled
        if ownsAuthorizationLock { authorizationOperationActive = true }
        defer { if ownsAuthorizationLock { authorizationOperationActive = false } }
        do {
            if enabled {
                _ = try await authorizationRequest([.optionalEnhanced])
                try persistSelection(selectedGroups.union([.optionalEnhanced]))
                syncState.authorizationStates[.optionalEnhanced] = .requested
            } else {
                try persistSelection(selectedGroups.subtracting([.optionalEnhanced]))
            }
            scheduleHistoricalAccessRestrictionRefresh()
            return true
        } catch {
            return false
        }
    }

    private func persistSelection(_ groups: Set<HealthDataGroup>) throws {
        let changed = groups != selectedGroups
        try selectionSave(groups)
        selectedGroups = groups
        if changed { clearDailyCache() }
        if changed, isRelayMode, syncState.relayDataMode == .personal { familyCollectionResult = nil }
        refreshHistoricalBackfillState()
        if changed {
            clearHistoricalAccessRestriction()
            scheduleHistoricalAccessRestrictionRefresh()
        }
        syncBackgroundDeliveryRegistration()
    }

    func requestAuthorization() async {
        guard isAvailable, !pendingRemoval(), !isBusy else { return }
        let groups = selectedGroups.intersection(HealthDataGroup.coreGroups)
        if isRelayMode && syncState.relayDataMode == .synthetic {
            syncState.authorizationStates = Dictionary(uniqueKeysWithValues: groups.map { ($0, .requested) })
            scheduleHistoricalAccessRestrictionRefresh()
            syncBackgroundDeliveryRegistration()
            if syncState.isPaired { await sync(trigger: .manual) }
            return
        }
        authorizationOperationActive = true
        var ownsAuthorizationLock = true
        defer { if ownsAuthorizationLock { authorizationOperationActive = false } }
        guard !groups.isEmpty else {
            syncState.errorCategory = .healthData
            return
        }
        do {
            try selectionSave(selectedGroups)
            var states = try await authorizationRequest(groups)
            clearDailyCache()
            if let enhancedState = syncState.authorizationStates[.optionalEnhanced] {
                states[.optionalEnhanced] = enhancedState
            }
            await coordinator.setAuthorizationStates(states)
            if isRelayMode { syncState.authorizationStates = states; syncState.errorCategory = nil }
            else { syncState = await coordinator.currentState() }
            ownsAuthorizationLock = false
            authorizationOperationActive = false
            syncBackgroundDeliveryRegistration()
            scheduleHistoricalAccessRestrictionRefresh()
            if syncState.isPaired, hasRequestedAllSelectedGroups {
                await sync(trigger: .manual)
            }
        } catch {
            syncState.errorCategory = .healthData
        }
    }

    @discardableResult
    func startRelaySetup(mode: RelayDataMode, familyOnboarding: Bool = false) async -> Bool {
        guard isAvailable, !isBusy, !pendingRemoval() else { return false }
        pairingOperationActive = true
        defer { pairingOperationActive = false }
        do {
            let controller = mode == .personal ? personalRelayController : syntheticRelayController
            try await controller?.requireModeIsolation()
            if let legacyCanSwitch, !(await legacyCanSwitch()) {
                pairingValidationMessage = "请先完成或清除原有直连队列，并断开原连接。"
                return false
            }
            if mode == .personal {
                let defaults: Set<HealthDataGroup> = familyOnboarding ? HealthDataGroup.coreGroups : [.activity, .sleep, .heart]
                try persistSelection(defaults)
            }
            hideProcessingResults()
            #if DEBUG
            invalidateRM5USBCredential()
            #endif
            relayEnrollment = nil
            relayFingerprint = nil
            familyResponse = try? controller?.pendingFamilyResponse()
            familyMailboxState = nil
            isFamilyOnboarding = mode == .personal && familyOnboarding
            isRelayMode = true
            syncState.isRelay = true
            syncState.relayDataMode = mode
            if mode == .synthetic { clearHistoricalAccessRestriction() }
            resetRelaySyncSession()
            collectionInterrupted = false
            refreshHistoricalBackfillState()
            syncState.errorCategory = nil
            syncState.authorizationStates = mode == .synthetic
                ? Dictionary(uniqueKeysWithValues: selectedGroups.map { ($0, .requested) })
                : authorizationStateLoad()
            pairingValidationMessage = nil
            savePendingRelayMode(mode)
            saveFamilyOnboarding(isFamilyOnboarding)
            syncBackgroundDeliveryRegistration()
            return true
        } catch {
            pairingValidationMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func startDirectSetup() -> Bool {
        guard isAvailable, !isBusy, !pendingRemoval() else { return false }
        guard syntheticRelayController?.hasIdentity != true, personalRelayController?.hasIdentity != true else {
            pairingValidationMessage = "请先在本机数据管理中清除中转模式数据，再切换连接方式。"
            return false
        }
        isRelayMode = false
        clearHistoricalAccessRestriction()
        resetRelaySyncSession()
        collectionInterrupted = false
        syncState.isRelay = false
        syncState.authorizationStates = authorizationStateLoad()
        pairingValidationMessage = nil
        savePendingRelayMode(nil)
        isFamilyOnboarding = false
        saveFamilyOnboarding(false)
        syncBackgroundDeliveryRegistration()
        return true
    }

    func savePairing(serverURL: String, deviceID: String, secret: String) async {
        guard isAvailable else { return }
        guard !pendingRemoval(), !isBusy else {
            pairingValidationMessage = "同步进行中，暂时无法更新配对"
            return
        }
        guard !isRelayMode else {
            pairingValidationMessage = "请先明确清除中转模式的本机数据，再切换本地直连。"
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
            savePendingRelayMode(nil)
            pairingConfiguration = configuration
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

    func startHistoricalBackfill(_ window: HistoricalBackfillWindow) async {
        guard isAvailable, isRelayMode, syncState.relayDataMode == .personal, syncState.isPaired,
              !isBusy, !syncState.isPaused, !pendingRemoval(), relayDataAvailable,
              hasRequestedAllSelectedGroups, let relayController else { return }
        syncOperationActive = true
        syncState.isSyncing = true
        defer {
            syncOperationActive = false
            syncState.isSyncing = false
        }
        do {
            scheduleHistoricalAccessRestrictionRefresh()
            let result = try await relayController.startHistoricalBackfill(days: window.rawValue)
            refreshHistoricalBackfillState()
            if case .alreadyCovered = result {
                historicalBackfillMessage = isWindowRestrictedBySystem(window) ? historicalAccessRecoveryText
                    : "所选范围已覆盖，无需重新读取。已同步记录会自动跳过或按身份去重。"
                historicalBackfillMessageIsCoverage = true
                return
            }
            historicalBackfillMessage = nil
            if case .started = result { resetRelaySyncSession() }
            await synchronizeRelay(allowBackfillRounds: true, foregroundDrain: true)
        } catch {
            refreshHistoricalBackfillState()
            historicalBackfillMessage = relayController.hasPendingHistoricalAnchorReset
                ? "历史回补请求已保存，将在下次同步自动恢复。原队列与已同步记录保留。"
                : "暂时无法启动历史回补，请解锁手机后重试。原队列与已同步记录保留。"
        }
    }

    func rescanHistoricalWindow() async {
        guard isAvailable, isRelayMode, syncState.relayDataMode == .personal, syncState.isPaired,
              !isBusy, !syncState.isPaused, !pendingRemoval(), relayDataAvailable,
              hasRequestedAllSelectedGroups, let relayController else { return }
        syncOperationActive = true
        syncState.isSyncing = true
        defer {
            syncOperationActive = false
            syncState.isSyncing = false
        }
        do {
            scheduleHistoricalAccessRestrictionRefresh()
            _ = try await relayController.rescanCurrentHistoricalWindow()
            refreshHistoricalBackfillState()
            historicalBackfillMessage = nil
            resetRelaySyncSession()
            await synchronizeRelay(allowBackfillRounds: true, foregroundDrain: true)
        } catch {
            refreshHistoricalBackfillState()
            historicalBackfillMessage = relayController.hasPendingHistoricalAnchorReset
                ? "历史重扫请求已保存，将在下次同步自动恢复。原队列与已同步记录保留。"
                : "暂时无法启动历史重扫，请解锁手机后重试。原队列与已同步记录保留。"
        }
    }

    func historicalBackfillDisposition(for window: HistoricalBackfillWindow, now: Date = Date()) -> HistoricalBackfillStartResult {
        let requested = now.addingTimeInterval(-Double(window.rawValue) * 86_400)
        if let historicalSyncCutoff, historicalSyncCutoff <= requested {
            return historicalBackfillPending ? .resumedExisting(cutoff: historicalSyncCutoff) : .alreadyCovered(cutoff: historicalSyncCutoff)
        }
        return .started(cutoff: requested)
    }

    var historicalBackfillStatusText: String? {
        guard historicalBackfillPending || isCollectingBackfill else { return nil }
        if isCollectingBackfill { return "正在分批补同步历史数据…已同步记录会自动跳过或按身份去重。" }
        let action: String
        if syncState.isPaused { action = "点击「恢复同步」后继续" }
        else if !syncState.isPaired { action = "请先完成配对" }
        else if !hasRequestedAllSelectedGroups || syncState.errorCategory == .healthData { action = "请先「确认读取权限」" }
        else if syncState.errorCategory == .contract || syncState.errorCategory == .conflict { action = "处理问题后点击「修复后重试」" }
        else if syncState.errorCategory != nil || syncState.relayNeedsAttention > 0 {
            action = syncState.localPendingCount >= 400
                ? "点击「重试失败项」恢复上传，并等待 Mac 确认已有批次后继续读取"
                : "点击「重试失败项」继续"
        }
        else if syncState.localPendingCount >= 400 { action = "请等待 Mac 确认已有批次、释放队列容量后继续" }
        else { action = "点击「立即同步」继续" }
        return "历史回补还有剩余分页，\(action)。已同步记录会自动跳过或按身份去重；批次入库确认与历史读取进度分别显示。"
    }

    var familyReadComplete: Bool {
        !collectionInterrupted && !isCollectingRelay && !collectionPending && !historicalBackfillPending && syncState.relayLocalIssue == nil
            && (syncState.localPendingCount > 0 || syncState.relayLastSyncedAt != nil
                || syncState.lastSuccessAt != nil
                || familyCollectionResult == .queriedSelectedTypes(hasNewData: true)
                || familyCollectionResult == .queriedSelectedTypes(hasNewData: false))
    }

    var familySentComplete: Bool {
        familyReadComplete && !familyCheckedWithoutData && syncState.relayPendingUpload == 0 && syncState.relayNeedsAttention == 0
            && (syncState.relayAwaitingMac > 0 || relayHasA2Confirmation)
    }

    var familyReceivedComplete: Bool {
        familySentComplete && syncState.relayAwaitingMac == 0 && relayHasA2Confirmation
    }

    private var relayHasA2Confirmation: Bool {
        syncState.relayCommittedCount > 0 || sessionProgress.sessionA2Confirmed > 0 || syncState.lastSuccessAt != nil
    }

    var familyCheckedWithoutData: Bool {
        familyReadComplete && familyCollectionResult == .queriedSelectedTypes(hasNewData: false)
            && syncState.localPendingCount == 0
    }

    var familyReadStatusText: String {
        if isCollectingRelay { return "正在读取" }
        if collectionInterrupted { return "读取已中断，待继续扫描" }
        if syncState.relayLocalIssue != nil { return "读取未完成" }
        if historicalBackfillPending { return "历史待继续" }
        if collectionPending { return "还有数据待读取" }
        return familyReadComplete ? "已读取" : "待开始"
    }

    var familySendStatusText: String {
        if isCollectingRelay { return "待读取" }
        if syncState.relayNeedsAttention > 0 { return "需处理" }
        if familyCheckedWithoutData { return "暂无新数据" }
        if familySentComplete { return "已发送" }
        if syncState.relayPendingUpload == 0 && syncState.relayAwaitingMac > 0 { return "已发批次等待 Mac" }
        if syncState.isSyncing && syncState.relayPendingUpload > 0 { return "正在发送" }
        return "待发送"
    }

    var familyReceiveStatusText: String {
        if isCollectingRelay { return "待读取" }
        if familyCheckedWithoutData { return "暂无新数据" }
        if familyReceivedComplete { return "已收妥" }
        return syncState.relayAwaitingMac > 0 ? "等待 Mac 收取" : "待确认"
    }

    var familySyncStatusTitle: String {
        if syncState.relayNeedsAttention > 0 || syncState.relayLocalIssue != nil { return "需处理" }
        if syncState.relayPendingUpload > 0 { return "待上传" }
        if syncState.relayAwaitingMac > 0 { return "已加密发送，等待家人 Mac" }
        if historicalBackfillPending { return "历史回补待继续" }
        if collectionPending || collectionInterrupted { return "还有数据待读取" }
        if familyCheckedWithoutData { return "本次没有可见的新数据" }
        return familyReceivedComplete ? "家人 Mac 已收妥" : "等待首次同步"
    }

    var shortcutSyncBlockMessage: String? {
        if !relayDataAvailable { return ProtectedAppHost.lockedSyncMessage }
        if !isAvailable { return "受保护的本机存储暂不可用，请稍后重试" }
        if !isFamilyRelay || !syncState.isPaired { return "请先在 HealthBridge 完成家庭配对" }
        if !hasRequestedAllSelectedGroups { return "请先在 HealthBridge 确认 Apple 健康读取权限" }
        if syncState.isPaused || pendingRemoval() { return "同步已暂停，请在 HealthBridge 恢复同步" }
        if isBusy { return "HealthBridge 正在执行其他操作，请稍后查看同步状态" }
        return nil
    }

    func runBackgroundRelayPass(entry: SyncLogEntry? = nil) async -> HealthCollectionResult? {
        await sync(trigger: .manual, allowMultiPassBackfill: false, maxPagesPerType: 1, backgroundEntry: entry)
    }

    func syncFromShortcut() async -> String {
        if let message = shortcutSyncBlockMessage { return message }
        return shortcutSyncMessage(collection: await runBackgroundRelayPass())
    }

    func shortcutSyncMessage(collection: HealthCollectionResult?) -> String {
        guard relayDataAvailable else { return ProtectedAppHost.lockedSyncMessage }
        if Task.isCancelled { return "同步已中断，请在 HealthBridge 查看进度" }
        if syncState.isPaused { return "同步已暂停，请在 HealthBridge 恢复同步" }
        if historicalBackfillPending {
            if syncState.errorCategory != nil || syncState.relayLocalIssue != nil {
                if syncState.localPendingCount >= 400 { return "历史回补还有剩余分页，请打开 HealthBridge 查看并重试失败项，等待 Mac 确认已有批次后继续读取。" }
                return "历史回补还有剩余分页，本次同步暂未完成，请在 HealthBridge 查看并重试。"
            }
            if syncState.localPendingCount >= 400 { return "历史回补还有剩余分页，请等待 Mac 确认已有批次后，在 HealthBridge 继续同步。" }
            return "历史回补还有剩余分页，请打开 HealthBridge 点击「立即同步」继续。已同步记录会自动跳过或按身份去重。"
        }
        if collectionPending { return "还有数据待读取，本次同步暂未完成，请打开 HealthBridge 查看并继续同步。" }
        if syncState.relayLocalIssue != nil { return "读取健康数据暂未完成，请在 HealthBridge 查看同步状态" }
        if syncState.errorCategory != nil || syncState.localPendingCount > 0 {
            return "还有待同步或等待 Mac 入库确认的批次，请在 HealthBridge 查看进度"
        }
        switch collection {
        case .queriedSelectedTypes(hasNewData: false):
            return "已完成同步检查，暂无可见新数据（若首次使用请确认已在系统设置开启健康读取权限）。"
        case .queriedSelectedTypes(hasNewData: true):
            return "已完成同步，Mac 已确认入库。"
        default:
            return "同步检查完成，当前没有待确认的批次"
        }
    }

    func syncOnForeground() async {
        scheduleResultCacheExpiry()
        if isFamilyRelay { await relayController?.discardActivatedMailboxSubmission() }
        // Paused/error recovery still shows local receipt facts without starting HealthKit or HTTP.
        if isRelayMode, relayDataAvailable { await refreshRelayState() }
        if isRelayMode, syncState.relayDataMode == .personal { scheduleHistoricalAccessRestrictionRefresh() }
        await sync(trigger: .foreground)
    }

    func retryFailed() async {
        guard isAvailable, !pendingRemoval(), !isBusy, !syncState.isPaused else { return }
        syncOperationActive = true
        syncState.isSyncing = true
        syncState.serverStatusIsCurrent = false
        do {
            if isRelayMode, let relayController { try await relayController.outbox.retryAttention() }
            else { try await retryFailedItems() }
            syncOperationActive = false
            syncState.isSyncing = false
            await sync(trigger: .manual)
        } catch {
            syncOperationActive = false
            syncState.isSyncing = false
            if isRelayMode {
                syncState.errorCategory = .unknown
                await refreshRelayState()
            } else {
                var next = await coordinator.currentState()
                next.errorCategory = .unknown
                next.serverStatusIsCurrent = false
                syncState = next
            }
        }
    }

    func setPaused(_ paused: Bool) {
        guard isAvailable, !removalActive, paused || !pendingRemoval() else { return }
        persistPause(paused)
        syncState.isPaused = paused
        if paused { cancelRelayWork() }
        syncState.serverStatusIsCurrent = false
        coordinator.setPaused(paused)
        syncBackgroundDeliveryRegistration()
    }

    func removeLocalData(_ action: BridgeRemovalAction) async {
        guard isAvailable, !removalActive else { return }
        hideProcessingResults()
        setPaused(true)
        guard !syncOperationActive, !pairingOperationActive, !authorizationOperationActive, !isClosingProtectedStores else {
            removalMessage = "已暂停新的同步，请等待当前操作结束后重试。"
            return
        }
        removalActive = true
        clearDailyCache()
        if action == .deleteLocal { clearHistoricalAccessRestriction() }
        resultExpiryTask?.cancel()
        resultExpiryTask = nil
        defer {
            removalActive = false
            syncBackgroundDeliveryRegistration()
        }
        do {
            #if DEBUG
            if action == .deleteLocal {
                try syntheticQueueObservation?.cleanup()
                try rm5USBCredential?.cleanup()
                invalidateRM5USBCredential()
            }
            #endif
            try await removeBridgeData(action)
            await coordinator.resetAfterRemoval(deleteLocal: action == .deleteLocal)
            let relayMode = syncState.relayDataMode
            let relayAuthorizationStates = syncState.authorizationStates
            syncState = await coordinator.currentState()
            syncState.relayDataMode = relayMode
            if isRelayMode && action == .disconnect { syncState.authorizationStates = relayAuthorizationStates }
            familyResponse = nil
            familyMailboxState = nil
            familyCollectionResult = nil
            resetRelaySyncSession()
            collectionInterrupted = false
            pairingConfiguration = nil
            if action == .deleteLocal {
                historicalSyncCutoff = nil
                historicalBackfillPending = false
                collectionPending = false
                historicalBackfillMessage = nil
                isCollectingBackfill = false
                isCollectingRelay = false
                selectedGroups = HealthDataGroup.coreGroups
                isRelayMode = false; relayEnrollment = nil; relayFingerprint = nil
                syncState.isRelay = false
                syncState.relayDataMode = .synthetic
                isFamilyOnboarding = false
                pairingValidationMessage = nil
                localDataResetVersion += 1
            }
            if isRelayMode { await refreshRelayState() }
            removalMessage = "本机操作已完成；云端数据仍保留，服务端凭据需另行撤销。"
        } catch {
            syncState.isPaused = true
            removalMessage = "本机清理未完成，同步保持暂停。请重试清理。"
        }
    }

    @discardableResult
    func sync(trigger: SyncTrigger, allowMultiPassBackfill: Bool = true,
              maxPagesPerType: Int? = nil, backgroundEntry: SyncLogEntry? = nil) async -> HealthCollectionResult? {
        #if DEBUG
        if trigger != .manual,
           queueObservation.map({ $0.blocksAutomaticUpload || $0.testsResults }) == true { return nil }
        #endif
        guard isAvailable, !pendingRemoval(), !isBusy, hasRequestedAllSelectedGroups else { return nil }
        if isRelayMode, trigger == .foreground, syncState.relayLocalIssue != nil {
            await pollRelayReceipts(source: .foreground)
            return nil
        }
        syncOperationActive = true
        syncState.isSyncing = !syncState.isPaused
        syncState.serverStatusIsCurrent = false
        defer {
            syncOperationActive = false
            syncState.isSyncing = false
        }
        if isRelayMode {
            if trigger == .networkRestored, syncState.relayLocalIssue != nil {
                await pollAndRecoverRelay(now: nil, source: .networkRestored)
                return nil
            }
            let source: SyncLogEntry.Source
            switch trigger {
            case .foreground: source = .foreground
            case .manual: source = allowMultiPassBackfill ? .manual : .shortcut
            case .networkRestored: source = .networkRestored
            }
            return await synchronizeRelay(allowBackfillRounds: trigger == .manual && allowMultiPassBackfill,
                                          balanceUploads: !allowMultiPassBackfill,
                                          foregroundDrain: allowMultiPassBackfill && trigger != .networkRestored,
                                          maxPagesPerType: maxPagesPerType, source: source, sharedEntry: backgroundEntry)
        }
        syncState = await coordinator.sync(trigger: trigger)
        return nil
    }

    func previewRelayPairing(offerText: String) {
        guard !isBusy else { return }
        #if DEBUG
        invalidateRM5USBCredential()
        #endif
        relayEnrollment = nil; relayFingerprint = nil
        guard !offerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            pairingValidationMessage = nil
            return
        }
        do { relayFingerprint = try RelayMacOffer(text: offerText).fingerprint; pairingValidationMessage = nil }
        catch { pairingValidationMessage = "配对文件无效。请从 Mac 取得规范 JSON 文件。" }
    }

    func prepareFamilyPairing(invitation: String, dailyScope: DailyScope? = nil) async {
        guard isAvailable, !isBusy, !pendingRemoval(), relayDataAvailable, isRelayMode,
              syncState.relayDataMode == .personal, let relayController else { return }
        pairingOperationActive = true
        defer { pairingOperationActive = false }
        do {
            guard await legacyCanSwitch?() == true else {
                pairingValidationMessage = "请先完成或清除原有直连队列，并断开原连接。"
                return
            }
            familyResponse = try await relayController.prepareFamily(invitation: invitation, dailyScope: dailyScope)
            familyMailboxState = nil
            relayEnrollment = nil
            relayFingerprint = nil
            pairingValidationMessage = nil
        } catch PhoneOutboxError.expiredFamilyInvite {
            pairingValidationMessage = "家庭邀请已过期，请在 Mac 生成新邀请码。"
        } catch PhoneOutboxError.familyRebindRequiresDisconnect {
            pairingValidationMessage = "请先在设置中点「断开同步」，再使用家庭邀请码。"
        } catch PhoneOutboxError.familyUpgradeAwaitingA2 {
            pairingValidationMessage = "旧个人配对仍有未获 Mac 入库确认的批次。请恢复原连接，等全部收到 A2 回执后再断开并切换。"
        } catch PhoneOutboxError.familyRebindOwnerMismatch {
            pairingValidationMessage = "此邀请的仓库、设备、成员或 Mac 公钥与原配对不符。请让机主在 Mac 为原设备选择「重新配对」。"
        } catch PhoneOutboxError.ownerMismatch {
            if relayController.hasRetainedPersonalOwner {
                pairingValidationMessage = "请让机主在 Mac 为原设备签发新代次邀请，再继续同步。"
            } else if relayController.hasIdentity {
                pairingValidationMessage = "本机已有个人配对草稿。请先完成原配对，或在本机数据管理中删除本机数据。"
            } else {
                pairingValidationMessage = "这个仓库不能用于当前连接方式，请在 Mac 核对邀请。"
            }
        } catch {
            familyResponse = try? relayController.pendingFamilyResponse()
            pairingValidationMessage = (error as? RelayModeError)?.errorDescription
                ?? "无法读取或保存家庭邀请。请核对 Mac 上的邀请码，或重新生成邀请。"
        }
    }

    /// The pairing view owns this task, so uploads and polling stop when the page leaves the foreground.
    func monitorFamilyMailbox(id: String, pollInterval: Duration = .milliseconds(1500)) async -> Bool {
        guard familyMailboxID == id, relayDataAvailable,
              let relayController, let response = familyResponse else { return false }
        familyMailboxState = .sending
        do {
            try await relayController.submitMailboxResponse(mailboxID: id, response: response)
            guard !Task.isCancelled, familyMailboxID == id else { return false }
            familyMailboxState = .waiting
        } catch {
            guard updateFamilyMailboxFailure(error, id: id) else { return false }
        }

        while !Task.isCancelled, familyMailboxID == id {
            do {
                try await Task.sleep(for: pollInterval)
                guard familyMailboxID == id else { return false }
                guard relayDataAvailable, !pairingOperationActive else { continue }
                let status = try await relayController.pollMailboxActivation(mailboxID: id, response: response)
                guard !Task.isCancelled, familyMailboxID == id else { return false }
                switch status {
                case .waitingDevice: familyMailboxState = .unavailable
                case .responded: familyMailboxState = .waiting
                case .completed:
                    guard !isBusy, hasRequestedAllSelectedGroups, relayDataAvailable else { continue }
                    // Pairing replaces this view. The first sync must survive cancellation of its task.
                    return await Task {
                        guard familyMailboxID == id else { return false }
                        return await activateFamilyPairing()
                    }.value
                }
            } catch {
                guard updateFamilyMailboxFailure(error, id: id) else { return false }
            }
        }
        return false
    }

    private func updateFamilyMailboxFailure(_ error: Error, id: String) -> Bool {
        guard !Task.isCancelled, familyMailboxID == id else { return false }
        let expired = (error as? PhoneOutboxError) == .expiredFamilyInvite
        familyMailboxState = expired ? .expired : .unavailable
        // A lost reply can follow a successful submit, so continue checking for confirmation.
        return !expired
    }

    func discardFamilyDraft() async -> Bool {
        guard isAvailable, !isBusy, !pendingRemoval(), relayDataAvailable,
              let relayController, relayController.hasPendingFamilyDraft else { return false }
        pairingOperationActive = true
        defer { pairingOperationActive = false }
        do {
            try await relayController.discardFamilyDraft()
            familyResponse = nil
            familyMailboxState = nil
            pairingValidationMessage = nil
            return true
        } catch {
            familyResponse = try? relayController.pendingFamilyResponse()
            pairingValidationMessage = "暂时无法放弃当前邀请。请解锁手机后重试。"
            return false
        }
    }

    @discardableResult
    func activateFamilyPairing() async -> Bool {
        guard isAvailable, !isBusy, !pendingRemoval(), relayDataAvailable, familyResponse != nil,
              let relayController, hasRequestedAllSelectedGroups else { return false }
        pairingOperationActive = true
        defer {
            pairingOperationActive = false
            syncBackgroundDeliveryRegistration()
        }
        do {
            try await relayController.activateFamily()
            familyResponse = nil
            familyMailboxState = nil
            pairingValidationMessage = nil
            setPaused(false)
            await refreshRelayState()
            pairingOperationActive = false
            await syncNow()
            return syncState.isPaired
        } catch PhoneOutboxError.familyUpgradeAwaitingA2 {
            pairingValidationMessage = "旧个人配对仍有未获 Mac 入库确认的批次。请恢复原连接，等全部收到 A2 回执后再断开并切换。"
            return false
        } catch {
            pairingValidationMessage = "无法开始家庭同步。请解锁手机，并在 Mac 确认连接已激活。"
            return false
        }
    }

    func prepareRelayPairing(offerText: String, fingerprintVerified: Bool) async {
        guard isAvailable, !isBusy, !pendingRemoval(), fingerprintVerified, let relayController else { return }
        guard syncState.relayDataMode == .synthetic || hasRequestedAllSelectedGroups else {
            pairingValidationMessage = "请先选择读取范围并前往系统授权，再准备个人中转配对。"
            return
        }
        pairingOperationActive = true
        #if DEBUG
        invalidateRM5USBCredential()
        #endif
        relayEnrollment = nil
        defer { pairingOperationActive = false }
        do {
            guard await legacyCanSwitch?() == true else {
                pairingValidationMessage = "请先完成或清除原有直连队列，并断开原连接。"
                return
            }
            let offer = try RelayMacOffer(text: offerText)
            guard relayFingerprint == offer.fingerprint else { throw PhoneOutboxError.invalidPairing }
            relayEnrollment = try await relayController.prepare(offer: offer)
            relayFingerprint = offer.fingerprint
            isRelayMode = true
            syncState.isRelay = true
            if syncState.relayDataMode == .synthetic {
                syncState.authorizationStates = Dictionary(uniqueKeysWithValues: selectedGroups.map { ($0, .requested) })
            }
            pairingValidationMessage = nil
        } catch {
            relayEnrollment = nil; relayFingerprint = nil
            isRelayMode = true
            syncState.isRelay = true
            pairingValidationMessage = (error as? RelayModeError)?.errorDescription
                ?? "无法准备中转配对。请核对 Mac 提供的规范配对文件；已有身份不得自动替换。"
        }
    }

    func renewRelayTransportRegistration() async {
        guard isAvailable, !isBusy, !pendingRemoval(), let relayController, relayEnrollment != nil else { return }
        pairingOperationActive = true
        defer { pairingOperationActive = false }
        #if DEBUG
        invalidateRM5USBCredential()
        #endif
        do {
            relayEnrollment = try await relayController.renewTransportRegistration()
            pairingValidationMessage = nil
        } catch { pairingValidationMessage = "请先断开同步，再更新上传凭据登记。原队列与签名身份继续保留。" }
    }

    @discardableResult
    func activateRelayPairing(uploadKey: String, locallyVerified: Bool) async -> Bool {
        guard isAvailable, !isBusy, !pendingRemoval(), locallyVerified, relayEnrollment != nil,
              let relayController else { return false }
        guard syncState.relayDataMode == .synthetic || hasRequestedAllSelectedGroups else {
            pairingValidationMessage = "请先前往系统授权，再激活个人中转配对。"
            return false
        }
        pairingOperationActive = true
        defer {
            pairingOperationActive = false
            syncBackgroundDeliveryRegistration()
        }
        do {
            try await relayController.activate(uploadKey: uploadKey.trimmingCharacters(in: .whitespacesAndNewlines))
            isRelayMode = true
            pairingValidationMessage = nil
            await refreshRelayState()
            return syncState.isPaired
        } catch {
            pairingValidationMessage = (error as? RelayModeError)?.errorDescription
                ?? "无法激活配对。请核对本机登记与上传凭据，保持原队列和公钥不变。"
            return false
        }
    }

    private func refreshRelayState(entry: SyncLogEntry? = nil) async {
        guard let relayController else { return }
        let wasEligible = isBackgroundRelayEligible
        refreshHistoricalBackfillState()
        syncState.isRelay = true
        do {
            syncState.isPaired = try await relayController.outbox.activePairing() != nil
            let snapshot = try await relayController.outbox.snapshot()
            entry?.pending = snapshot.pendingUpload
            entry?.awaiting = snapshot.awaitingMac
            entry?.attention = snapshot.needsAttention
            applyRelaySnapshot(snapshot)
        } catch { syncState.errorCategory = .unknown }
        if wasEligible != isBackgroundRelayEligible { syncBackgroundDeliveryRegistration() }
    }

    private func applyRelaySnapshot(_ snapshot: PhoneOutboxSnapshot) {
        retainDeterminateProgress()
        var state = syncState
        state.localPendingCount = snapshot.unconfirmedCount
        state.relayPendingUpload = snapshot.pendingUpload
        state.relayAwaitingMac = snapshot.awaitingMac
        state.relayNeedsAttention = snapshot.needsAttention
        state.relayCommittedCount = snapshot.committedCount
        state.relayLastSyncedAt = snapshot.lastSyncedAt
        state.lastSuccessAt = snapshot.lastCommittedAt
        syncState = state
        reconcileSettledBatchIDs(snapshot.settledBatchIDs)
        retainDeterminateProgress()
    }

    private func resetRelaySyncSession() {
        sessionProgress = RelaySyncSessionProgress()
        hasRelaySyncSession = false
        lastDeterminateProgress = nil
        sessionTrackedBatchIDs.removeAll()
        sessionConfirmedBatchIDs.removeAll()
    }

    private func beginRelaySyncSession(collect: Bool, outbox: PhoneOutbox) async throws {
        // Receipt-only wakeups never erase the completed session. A new complete collection
        // starts a new baseline only after the previous selected range and queue are finished.
        let previousFinished = !collectionInterrupted && !collectionPending && !historicalBackfillPending
            && syncState.relayLocalIssue == nil && syncState.localPendingCount == 0
        if !hasRelaySyncSession && !collect && syncState.localPendingCount == 0 { return }
        if !hasRelaySyncSession || (collect && previousFinished) {
            let ids = try await outbox.unconfirmedBatchIDs()
            resetRelaySyncSession()
            sessionTrackedBatchIDs = ids
            sessionProgress.sessionInitialUnconfirmed = ids.count
            hasRelaySyncSession = true
        }
    }

    private func reconcileSettledBatchIDs(_ ids: Set<String>) {
        sessionConfirmedBatchIDs.formUnion(ids.intersection(sessionTrackedBatchIDs))
        sessionProgress.sessionA2Confirmed = sessionConfirmedBatchIDs.count
    }

    private func refreshRelayTransportDeadlines(_ outbox: PhoneOutbox) async {
        sessionProgress.rateLimitedUntil = await outbox.rateLimitDeadline()
        sessionProgress.pacedUploadUntil = await outbox.pacingDeadline()
    }

    var relayBatchProgress: RelaySyncBatchProgress? {
        let progress = sessionProgress
        guard hasRelaySyncSession, !collectionInterrupted, !progress.isReading, !collectionPending, !historicalBackfillPending,
              syncState.relayLocalIssue == nil, syncState.errorCategory == nil,
              syncState.relayNeedsAttention == 0, progress.sessionDenominator > 0 else { return nil }
        let total = progress.sessionDenominator
        let confirmed = min(total, progress.sessionA2Confirmed)
        let reached = min(total, max(confirmed, total - syncState.relayPendingUpload - syncState.relayNeedsAttention))
        let candidate = RelaySyncBatchProgress(total: total, reachedA1: reached, confirmedA2: confirmed)
        // An expired envelope can return from A1 to pending, or a later read can add pages.
        // Keep showing live counts until the exact G2 formula catches up; never invent a numerator.
        if let previous = lastDeterminateProgress,
           candidate.a1Fraction < previous.a1Fraction || candidate.a2Fraction < previous.a2Fraction { return nil }
        return candidate
    }

    private func retainDeterminateProgress() {
        if let progress = relayBatchProgress { lastDeterminateProgress = progress }
    }

    var relayReadCompletionText: String? {
        guard hasRelaySyncSession, !collectionInterrupted, !sessionProgress.isReading, !collectionPending, !historicalBackfillPending,
              syncState.relayLocalIssue == nil, syncState.relayNeedsAttention == 0,
              syncState.localPendingCount == 0, syncState.errorCategory == nil,
              sessionProgress.lastQueriedTypeCount > 0, let cutoff = historicalSyncCutoff else { return nil }
        return "已扫描所选 \(sessionProgress.lastQueriedTypeCount) 类中的手机可见数据（请求起点：\(RelaySyncDateFormat.cutoff(cutoff))）"
    }

    func setRelayForegroundActive(_ active: Bool) {
        relayForegroundStopped.setPaused(!active)
        if !active { pendingPacedWake = false }
        if !active && relayRunsInForeground { cancelRelayWork() }
    }

    func setRelayProtectedDataAvailable(_ available: Bool) {
        relayProtectionStopped.setPaused(!available)
        clearDailyCache()
        if !available {
            clearHistoricalAccessRestriction()
            pendingPacedWake = false
            cancelRelayWork()
            hideProcessingResults()
        }
    }

    func useProtectedDataStopSignal(_ signal: SyncPauseState) {
        relayProtectionStopped = signal
        for store in protectedStores { store.useProtectedDataStopSignal(signal) }
        if signal.isPaused() {
            clearDailyCache()
            clearHistoricalAccessRestriction()
            cancelRelayWork()
            hideProcessingResults()
        }
    }

    func closeProtectedStores() async {
        closingProtectedStoresCount += 1
        defer { closingProtectedStoresCount -= 1 }
        for (index, store) in protectedStores.enumerated() {
            await store.close()
            #if DEBUG
            await afterClosingProtectedStore?(index)
            #endif
        }
    }

    var hasOpenProtectedStores: Bool {
        get async {
            for store in protectedStores { if await store.isOpen { return true } }
            return false
        }
    }

    func cancelActiveRelayWork() { cancelRelayWork() }

    private func cancelRelayWork() {
        relayCollectionTask?.cancel()
        relayTransportTask?.cancel()
    }

    private var foregroundDrainDeadline: Date? {
        guard syncState.isRelay, !syncState.isPaused,
              syncState.relayPendingUpload > 0 || (syncState.relayAwaitingMac > 0 && sessionProgress.pacedUploadUntil != nil) else { return nil }
        let deadlines = [sessionProgress.pacedUploadUntil, sessionProgress.rateLimitedUntil]
            .compactMap { $0 }
        return deadlines.max()
    }

    func nextForegroundPollInterval(defaultInterval: TimeInterval = 60, now: Date = Date()) -> TimeInterval {
        guard !pendingPacedWake, let deadline = foregroundDrainDeadline,
              deadline != consumedDrainDeadline else { return defaultInterval }
        if deadline <= now { consumedDrainDeadline = deadline; return 0 }
        return max(1, min(defaultInterval, ceil(deadline.timeIntervalSince(now))))
    }

    func foregroundPollWake(now: Date = Date()) async {
        guard isAvailable, syncState.isRelay, !syncState.isPaused, relayDataAvailable,
              !relayForegroundStopped.isPaused(), !pendingRemoval() else { return }
        if isBusy {
            if let deadline = foregroundDrainDeadline, deadline <= now { pendingPacedWake = true }
            return
        }
        pendingPacedWake = false
        await pollRelayReceipts(now: now)
    }

    private func resumePendingForegroundWake() {
        guard pendingPacedWake, !isBusy, !syncState.isPaused, relayDataAvailable,
              !relayForegroundStopped.isPaused(), !pendingRemoval() else { return }
        pendingPacedWake = false
        Task { [weak self] in await self?.foregroundPollWake() }
    }

    private func collectRelayWithProgress(_ controller: RelayPhoneController, groups: Set<HealthDataGroup>,
                                          healthStore: any HealthStoreReading, now: Date,
                                          maxPagesPerType: Int? = nil) async throws -> RelayCollectionOutcome {
        retainDeterminateProgress()
        collectionInterrupted = true
        sessionProgress.isReading = true
        sessionProgress.completedTypes = 0
        sessionProgress.totalTypes = 0
        sessionProgress.currentTypeLabel = nil
        let initialPending = syncState.relayPendingUpload
        let initialUnconfirmed = syncState.localPendingCount
        let (events, sink) = AsyncStream<RelayCollectionProgress>.makeStream()
        let updates = Task { @MainActor in
            for await progress in events {
                sessionProgress.completedTypes = progress.completedTypes
                sessionProgress.totalTypes = progress.totalTypes
                sessionProgress.currentTypeLabel = progress.currentTypeIdentifier.map(HealthDataCatalog.displayName(for:))
                sessionTrackedBatchIDs.formUnion(progress.enqueuedBatchIDs)
                sessionProgress.sessionEnqueuedBatches = sessionTrackedBatchIDs.count - sessionProgress.sessionInitialUnconfirmed
                // Collection and HTTP are serial; these deltas represent successful durable enqueues.
                syncState.relayPendingUpload = initialPending + progress.enqueuedBatches
                syncState.localPendingCount = initialUnconfirmed + progress.enqueuedBatches
            }
        }
        do {
            let inForeground = relayRunsInForeground
            let work = Task { [coordinator, protection = relayProtectionStopped, foreground = relayForegroundStopped] in
                try await controller.collectWithProgress(groups: groups, healthStore: healthStore, now: now,
                    maxPagesPerType: maxPagesPerType,
                    onProgress: { sink.yield($0) }, shouldContinue: {
                        !coordinator.isPaused() && !protection.isPaused() && (!inForeground || !foreground.isPaused())
                    })
            }
            relayCollectionTask = work
            defer { relayCollectionTask = nil }
            let outcome: RelayCollectionOutcome
            do {
                outcome = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: { work.cancel() }
            } catch {
                if work.isCancelled { withUnsafeCurrentTask { $0?.cancel() } }
                throw error
            }
            if work.isCancelled { withUnsafeCurrentTask { $0?.cancel() } }
            try Task.checkCancellation()
            sink.finish()
            await updates.value
            if case .queriedSelectedTypes = outcome.result {
                sessionProgress.lastQueriedTypeCount = sessionProgress.totalTypes
                collectionInterrupted = false
            }
            sessionProgress.isReading = false
            sessionProgress.currentTypeLabel = nil
            return outcome
        } catch {
            sink.finish()
            await updates.value
            sessionProgress.isReading = false
            sessionProgress.currentTypeLabel = nil
            throw error
        }
    }

    private enum RelayPassEvent: Sendable {
        case activity(PhoneOutboxActivity)
        case step(PhoneOutboxStep)
    }

    private func synchronizeRelayPass(_ outbox: PhoneOutbox, maxRequests: Int, balanceUploads: Bool,
                                       foregroundDrain: Bool, now: Date, entry: SyncLogEntry) async throws -> PhoneOutboxPassResult {
        let (events, sink) = AsyncStream<RelayPassEvent>.makeStream()
        let updates = Task { @MainActor in
            for await event in events {
                switch event {
                case .activity(.request(let upload)):
                    entry.requests += 1
                    if upload { entry.uploads += 1 }
                case .activity(.acceptedA1): entry.accepted += 1
                case .activity(.confirmedA2): entry.confirmed += 1
                case .step(let step):
                    if step.outcome == .confirmedA2 || step.outcome == .settledLocalReceipt {
                        reconcileSettledBatchIDs([step.batchID])
                    }
                    applyRelaySnapshot(step.snapshot)
                }
            }
        }
        do {
            let work = Task { [coordinator, relayForegroundStopped, relayProtectionStopped] in
                try await outbox.synchronizePass(maxRequests: maxRequests, balanceUploads: balanceUploads,
                shouldContinue: { [coordinator, relayForegroundStopped, relayProtectionStopped] in
                    !coordinator.isPaused() && !relayProtectionStopped.isPaused()
                        && (!foregroundDrain || !relayForegroundStopped.isPaused())
                }, now: now, onActivity: { sink.yield(.activity($0)) }, onStep: { sink.yield(.step($0)) })
            }
            relayTransportTask = work
            defer { relayTransportTask = nil }
            let pass: PhoneOutboxPassResult
            do {
                pass = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: { work.cancel() }
            } catch {
                if work.isCancelled { withUnsafeCurrentTask { $0?.cancel() } }
                throw error
            }
            if work.isCancelled { withUnsafeCurrentTask { $0?.cancel() } }
            try Task.checkCancellation()
            sink.finish()
            await updates.value
            reconcileSettledBatchIDs(await outbox.settledBatchIDs())
            applyRelaySnapshot(pass.snapshot)
            // a2ConfirmedCount is already represented by onStep; never add it again.
            return pass
        } catch {
            sink.finish()
            await updates.value
            reconcileSettledBatchIDs(await outbox.settledBatchIDs())
            throw error
        }
    }

    private func refreshHistoricalBackfillState() {
        let controller = isRelayMode && syncState.relayDataMode == .personal ? personalRelayController : nil
        historicalSyncCutoff = controller?.initialSyncCutoff
        historicalBackfillPending = controller?.explicitBackfillPending ?? false
        collectionPending = controller?.hasUnreadSelectedRange(selectedGroups) ?? false
        if let failure = controller?.collectionFailure { syncState.relayLocalIssue = failure.message }
    }

    func pollRelayReceipts(now: Date? = nil, source: SyncLogEntry.Source = .receiptPoll) async {
        #if DEBUG
        if queueObservation?.blocksAutomaticUpload == true { return }
        #endif
        guard isAvailable, isRelayMode, !isBusy, !pendingRemoval(), !syncState.isPaused,
              relayDataAvailable else { return }
        syncOperationActive = true
        defer { syncOperationActive = false }
        await pollAndRecoverRelay(now: now, source: source)
    }

    // A single wake may first free queue capacity and then retry a previous read failure.
    // Keep the original trigger and settle both phases into one record.
    private func pollAndRecoverRelay(now: Date?, source: SyncLogEntry.Source) async {
        let foregroundDrain = source != .networkRestored
        let entry = SyncLogEntry(source: source, startedInForeground: !relayForegroundStopped.isPaused())
        defer { appendRelayLog(entry) }
        await synchronizeRelay(collect: false, now: now, foregroundDrain: foregroundDrain, sharedEntry: entry)
        guard !Task.isCancelled else { return }
        // Network recovery already spent its single HTTP budget. A failed receipt request
        // also keeps its error while local collection can still proceed.
        await retryRelayCollectionIfDue(now: now, synchronizeRemote: foregroundDrain && syncState.errorCategory == nil,
                                        foregroundDrain: foregroundDrain, sharedEntry: entry)
    }

    func retryRelayCollectionIfNeeded(now: Date? = nil) async {
        guard !Task.isCancelled, isAvailable, isRelayMode, !isBusy, !pendingRemoval(), !syncState.isPaused,
              relayDataAvailable else { return }
        syncOperationActive = true
        defer { syncOperationActive = false }
        await retryRelayCollectionIfDue(now: now)
    }

    // Called only while holding syncOperationActive, shared by unlock and receipt polling.
    private func retryRelayCollectionIfDue(now: Date?, synchronizeRemote: Bool = true,
                                          foregroundDrain: Bool = true, sharedEntry: SyncLogEntry? = nil) async {
        #if DEBUG
        if queueObservation?.blocksAutomaticUpload == true { return }
        #endif
        let retryNow = now ?? Date()
        guard syncState.relayLocalIssue != nil, syncState.isPaired, !syncState.isPaused,
              hasRequestedAllSelectedGroups, !pendingRemoval(), relayDataAvailable else { return }
        if let lastRelayCollectionAttemptAt {
            let elapsed = retryNow.timeIntervalSince(lastRelayCollectionAttemptAt)
            // Reset the attempt time on an explicit wall-clock rollback rather than extending the wait.
            guard elapsed < 0 || elapsed >= Self.relayCollectionRetryInterval else { return }
        }
        await synchronizeRelay(now: now, synchronizeRemote: synchronizeRemote, foregroundDrain: foregroundDrain,
                               source: .retry, sharedEntry: sharedEntry)
    }

    private func appendRelayLog(_ entry: SyncLogEntry) {
        guard syncState.relayDataMode == .personal, entry.hasResidualWork != nil else { return }
        if entry.source == .receiptPoll, !entry.startedCollection, entry.requests == 0, entry.confirmed == 0 { return }
        syncJournal?.append(entry, available: relayDataAvailable)
        if entry.startedCollection, isBackgroundRelayEligible, hasBackgroundResidualWork {
            onRelayBacklog?()
        }
    }

    @discardableResult
    private func synchronizeRelay(collect: Bool = true, now: Date? = nil, synchronizeRemote: Bool = true,
                                  allowBackfillRounds: Bool = false, balanceUploads: Bool = false, foregroundDrain: Bool = false,
                                  maxPagesPerType: Int? = nil, source: SyncLogEntry.Source = .manual,
                                  sharedEntry: SyncLogEntry? = nil) async -> HealthCollectionResult? {
        guard let relayController, relayDataAvailable else { return nil }
        activeRelaySource = sharedEntry?.source ?? source
        defer { activeRelaySource = nil }
        if synchronizeRemote { syncState.errorCategory = nil }
        await refreshRelayState()
        guard !syncState.isPaused, syncState.isPaired, relayDataAvailable else { return nil }
        guard !foregroundDrain || !relayForegroundStopped.isPaused() else { return nil }
        let entry = sharedEntry ?? SyncLogEntry(source: source, startedInForeground: !relayForegroundStopped.isPaused())
        var collectedSelectedTypes = false
        if entry.status != .rateLimited && entry.status != .paced { entry.status = .completed }
        defer {
            if Task.isCancelled || !relayDataAvailable || (foregroundDrain && relayForegroundStopped.isPaused()) {
                entry.status = .interrupted
            } else if syncState.isPaused { entry.status = .paused }
            else if syncState.errorCategory != nil || (collect && syncState.relayLocalIssue != nil) { entry.status = .failed }
            else if collect && collectionInterrupted { entry.status = .interrupted }
            entry.hasResidualWork = hasBackgroundResidualWork
            // A2 requests can hit the shared quota after the last successful upload.
            // Require the final queue snapshot, not a successful receipt poll. Uploads
            // alone give no evidence that a locked read was completed.
            if collectedSelectedTypes || (!collect && entry.accepted > 0),
               entry.pending == 0, entry.hasResidualWork == false, entry.status != .interrupted,
               syncState.relayLocalIssue == nil, isBackgroundRelayEligible {
                onRelayDrained?(collectedSelectedTypes)
            }
            if sharedEntry == nil { appendRelayLog(entry) }
        }
        do { try await beginRelaySyncSession(collect: collect, outbox: relayController.outbox) }
        catch { syncState.errorCategory = .unknown; return nil }
        relayRunsInForeground = foregroundDrain
        defer {
            relayRunsInForeground = false
            isCollectingBackfill = false
            isCollectingRelay = false
            sessionProgress.isReading = false
            sessionProgress.currentTypeLabel = nil
        }
        var collection: HealthCollectionResult?
        var hasNewData = false
        // A previous local failure gets the existing single-pass retry before multi-round collection resumes.
        let backfillRounds = collect && allowBackfillRounds && historicalBackfillPending && syncState.relayLocalIssue == nil
        for _ in 0..<(backfillRounds ? 8 : 1) {
            guard !Task.isCancelled, !syncState.isPaused, !coordinator.isPaused(), relayDataAvailable,
                  !foregroundDrain || !relayForegroundStopped.isPaused() else { break }
            // This round may change the queue before cancellation. Only its final snapshot
            // can supply remaining counts, while attempts and acknowledgements accumulate.
            entry.pending = nil
            entry.awaiting = nil
            entry.attention = nil
            // A personal collection can enqueue hundreds of pages. Leave room below the 1000-batch cap.
            // Even at the watermark, run the existing upload/receipt pass to release queue capacity.
            let canCollectBackfill = syncState.errorCategory == nil && syncState.relayLocalIssue == nil
                && syncState.localPendingCount < 400
            let atBackfillWatermark = historicalBackfillPending && syncState.localPendingCount >= 400
            if collect && !atBackfillWatermark && (!backfillRounds || canCollectBackfill) {
                isCollectingBackfill = historicalBackfillPending
                guard !Task.isCancelled else { return nil }
                familyCollectionResult = nil
                let collectionNow = now ?? Date()
                lastRelayCollectionAttemptAt = collectionNow
                let wasResetPending = relayController.hasPendingHistoricalAnchorReset
                do {
                    #if DEBUG
                    let selected = queueObservation?.beginCollection(groups: selectedGroups) ?? selectedGroups
                    #else
                    let selected = selectedGroups
                    #endif
                    let store: any HealthStoreReading = syncState.relayDataMode == .personal
                        ? relayHealthStore : SyntheticRelayHealthStore()
                    isCollectingRelay = true
                    entry.startedCollection = true
                    let outcome = try await collectRelayWithProgress(relayController, groups: selected,
                        healthStore: store, now: collectionNow, maxPagesPerType: maxPagesPerType)
                    isCollectingRelay = false
                    refreshHistoricalBackfillState()
                    if case .queriedSelectedTypes = outcome.result { historicalBackfillMessage = nil }
                    else if wasResetPending && !relayController.hasPendingHistoricalAnchorReset { historicalBackfillMessage = nil }
                    try Task.checkCancellation()
                    collection = outcome.result
                    if case .queriedSelectedTypes(let newData) = outcome.result {
                        collectedSelectedTypes = true
                        hasNewData = hasNewData || newData
                        collection = .queriedSelectedTypes(hasNewData: hasNewData)
                        syncState.relayLocalIssue = nil
                    }
                    familyCollectionResult = collection
                    await refreshRelayState() // Publish durable queued batches before beginning HTTP.
                    #if DEBUG
                    if syncState.relayPendingUpload > 0 { try await queueObservation?.waitForUpload() }
                    #endif
                }
                catch is CancellationError {
                    isCollectingRelay = false
                    if wasResetPending && !relayController.hasPendingHistoricalAnchorReset { historicalBackfillMessage = nil }
                    return nil
                }
                catch {
                    isCollectingRelay = false
                    refreshHistoricalBackfillState()
                    if wasResetPending && !relayController.hasPendingHistoricalAnchorReset { historicalBackfillMessage = nil }
                    let failure = error as? RelayTypeCollectionFailure
                    let cause = failure?.underlying ?? error
                    if let summary = failure?.summary ?? relayController.collectionFailure {
                        syncState.relayLocalIssue = summary.message
                    } else {
                        switch cause as? PhoneOutboxError {
                        case .capacity: syncState.relayLocalIssue = "本机队列容量已满，采集暂停；旧批次保留，等待 Mac 回执后可继续。"
                        case .batchTooLarge: syncState.relayLocalIssue = "单条数据超过批次上限，该类型采集暂停，原读取位置保留。"
                        default: syncState.relayLocalIssue = "本机读取或受保护存储暂不可用，原读取位置与队列保留。"
                        }
                    }
                }
            }
            isCollectingBackfill = false
            #if DEBUG
            if queueObservation?.blocksAutomaticUpload == true { return collection }
            #endif
            guard synchronizeRemote else { await refreshRelayState(entry: entry); return collection }
            guard !syncState.isPaused, relayDataAvailable else { await refreshRelayState(entry: entry); return collection }
            // The UI prevents removal/pairing during a pass. Pausing stops the next request.
            let drainStarted = ContinuousClock.now
            let drainDate = now ?? Date()
            func drainTime() -> Date {
                let elapsed = drainStarted.duration(to: ContinuousClock.now).components
                return drainDate.addingTimeInterval(Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
            }
            do {
                repeat {
                    guard !Task.isCancelled, !syncState.isPaused, !coordinator.isPaused(), relayDataAvailable,
                          !foregroundDrain || !relayForegroundStopped.isPaused() else { break }
                    let pass = try await synchronizeRelayPass(relayController.outbox,
                        maxRequests: foregroundDrain ? 15 : 8, balanceUploads: balanceUploads,
                        foregroundDrain: foregroundDrain, now: drainTime(), entry: entry)
                    sessionProgress.rateLimitedUntil = pass.rateLimitedUntil
                    sessionProgress.pacedUploadUntil = pass.pacedUploadUntil
                    if pass.rateLimitedUntil != nil { entry.status = .rateLimited }
                    else if pass.pacedUploadUntil != nil { entry.status = .paced }
                    guard foregroundDrain, pass.hasMoreReadyWork,
                          pass.requestsSent > 0 || pass.a2ConfirmedCount > 0,
                          pass.rateLimitedUntil == nil, pass.pacedUploadUntil == nil else { break }
                } while true
            } catch {
                if error is CancellationError {
                    // Actual child-task cancellation has already propagated to the caller.
                } else if error as? PhoneOutboxError == .transportUnavailable,
                   let deadline = await relayController.outbox.rateLimitDeadline(now: drainTime()) {
                    sessionProgress.rateLimitedUntil = deadline
                    entry.status = .rateLimited
                } else {
                    syncState.errorCategory = .network
                }
                if await relayController.outbox.processingResultsAuthorizationDenied() { hideProcessingResults() }
            }
            await refreshRelayState(entry: entry)
            guard backfillRounds, canCollectBackfill, historicalBackfillPending,
                  syncState.errorCategory == nil, syncState.relayLocalIssue == nil,
                  case .queriedSelectedTypes = collection else { break }
        }
        return collection
    }

    var hasRequestedAllSelectedGroups: Bool {
        let core = selectedGroups.intersection(HealthDataGroup.coreGroups)
        return !core.isEmpty && core.allSatisfy { group in
            (syncState.authorizationStates[group] ?? .notRequested) != .notRequested
        }
    }
}

extension AppModel {
    static func preparing() -> AppModel { unavailable(preparing: true) }

    nonisolated static func prepareProductionStores(root: URL? = nil,
        stopSignal: SyncPauseState = SyncPauseState(), defaults: UserDefaults = .standard,
        secretStore: any SecretStoring = KeychainSecretStore(),
        keys: any PhoneKeyAccess = PhoneKeychain()) async throws -> PreparedProductionStores {
        guard !stopSignal.isPaused(), !Task.isCancelled else { throw HealthStateStoreError.protectedDataUnavailable }
        let applicationSupport = try productionRoot(root)
        try ProtectedFileStore.ensureDirectory(applicationSupport)
        let personalRoot = applicationSupport.appendingPathComponent("personal-relay", isDirectory: true)
        try ProtectedFileStore.ensureDirectory(personalRoot)
        let synthetic = try HealthStateStore(root: applicationSupport.appendingPathComponent("relay-checkpoints"), stopSignal: stopSignal)
        let personal = try HealthStateStore(root: personalRoot.appendingPathComponent("relay-checkpoints"), stopSignal: stopSignal)
        let direct = try HealthStateStore(root: applicationSupport, stopSignal: stopSignal)
        do {
            try await synthetic.prepare()
            try await personal.prepare()
            try await direct.prepare()
            guard !stopSignal.isPaused(), !Task.isCancelled else { throw HealthStateStoreError.protectedDataUnavailable }
            let outbox = try FileOutboxStore(root: applicationSupport)
            let syntheticOutbox = PhoneOutbox(root: applicationSupport.appendingPathComponent("relay-outbox"), keys: keys)
            let personalOutbox = PhoneOutbox(root: personalRoot.appendingPathComponent("relay-outbox"), keys: keys)
            let syntheticStartup = try RelayPhoneController.prepareStartup(root: applicationSupport, mode: .synthetic,
                outbox: syntheticOutbox, keys: keys)
            let personalStartup = try RelayPhoneController.prepareStartup(root: applicationSupport, mode: .personal,
                outbox: personalOutbox, keys: keys)
            let configuration = PairingStore(userDefaults: defaults).load()
            let hasSecret = try configuration.map { try secretStore.load(for: $0.deviceID) != nil } ?? false
            guard !stopSignal.isPaused(), !Task.isCancelled else { throw HealthStateStoreError.protectedDataUnavailable }
            return PreparedProductionStores(root: applicationSupport, syntheticState: synthetic, personalState: personal,
                directState: direct, outbox: outbox, syntheticOutbox: syntheticOutbox, personalOutbox: personalOutbox,
                syntheticStartup: syntheticStartup, personalStartup: personalStartup,
                directPairing: PreparedDirectPairing(configuration: configuration, hasSecret: hasSecret))
        } catch {
            await synthetic.close(); await personal.close(); await direct.close()
            throw error
        }
    }

    nonisolated static func productionRoot(_ root: URL?) throws -> URL {
        try root ?? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true).appendingPathComponent("HealthBridge", isDirectory: true)
    }

    static func production() -> AppModel {
        production(build: { try buildProduction() })
    }

    static func production(build: () throws -> AppModel) -> AppModel {
        do {
            return try build()
        } catch {
            return unavailable()
        }
    }

    static func buildProduction(root: URL? = nil, syntheticRelay: RelayPhoneController? = nil,
                                personalRelay: RelayPhoneController? = nil,
                                healthStore: any HealthStoreReading = HealthStoreAdapter(),
                                selectionStore: HealthSelectionStore = HealthSelectionStore(),
                                defaults: UserDefaults = .standard,
                                networkMonitor: NetworkMonitor = NetworkMonitor()) throws -> AppModel {
            let applicationSupport = try productionRoot(root)
            try ProtectedFileStore.ensureDirectory(applicationSupport)

            let syntheticRelay = try syntheticRelay ?? RelayPhoneController(root: applicationSupport, mode: .synthetic)
            let personalRelay = try personalRelay ?? RelayPhoneController(root: applicationSupport, mode: .personal)
            let outboxStore = try FileOutboxStore(root: applicationSupport)
            let stateStore = try HealthStateStore(root: applicationSupport)
            return try assembleProduction(syntheticRelay: syntheticRelay, personalRelay: personalRelay,
                outboxStore: outboxStore, stateStore: stateStore, healthStore: healthStore,
                selectionStore: selectionStore, defaults: defaults, journal: SyncJournal(root: { applicationSupport }),
                networkMonitor: networkMonitor)
    }

    static func assembleProduction(prepared: PreparedProductionStores, journal: SyncJournal? = nil,
        healthStore: any HealthStoreReading = HealthStoreAdapter(),
        selectionStore: HealthSelectionStore = HealthSelectionStore(), defaults: UserDefaults = .standard) throws -> AppModel {
        let synthetic = try RelayPhoneController(root: prepared.root, mode: .synthetic,
            outbox: prepared.syntheticOutbox, healthState: prepared.syntheticState, otherOutbox: prepared.personalOutbox,
            preparedStartup: prepared.syntheticStartup)
        let personal = try RelayPhoneController(root: prepared.root, mode: .personal,
            outbox: prepared.personalOutbox, healthState: prepared.personalState, otherOutbox: prepared.syntheticOutbox,
            preparedStartup: prepared.personalStartup)
        let root = prepared.root
        return try assembleProduction(syntheticRelay: synthetic, personalRelay: personal,
            outboxStore: prepared.outbox, stateStore: prepared.directState, healthStore: healthStore,
            selectionStore: selectionStore, defaults: defaults, journal: journal ?? SyncJournal(root: { root }),
            preparedPairing: prepared.directPairing)
    }

    private static func assembleProduction(syntheticRelay: RelayPhoneController, personalRelay: RelayPhoneController,
        outboxStore: FileOutboxStore, stateStore: HealthStateStore, healthStore: any HealthStoreReading,
        selectionStore: HealthSelectionStore, defaults: UserDefaults, journal: SyncJournal,
        preparedPairing: PreparedDirectPairing? = nil, networkMonitor: NetworkMonitor = NetworkMonitor()) throws -> AppModel {
            let pairingStore = PairingStore(userDefaults: defaults)
            let secretStore = KeychainSecretStore()
            let statusTimestamps = SyncStatusTimestampCoordinator()
            let removal = BridgeRemovalController(defaults: defaults, pairing: pairingStore, secrets: secretStore,
                disconnectAdditional: {
                    let relay = await MainActor.run { personalRelay.hasIdentity ? personalRelay : syntheticRelay }
                    try await relay.disconnect()
                }) {
                try await outboxStore.removeAll()
                try await stateStore.removeAll()
                try await syntheticRelay.clear()
                try await personalRelay.clear()
                try await journal.clear()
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
            let existingPairing: PairingConfiguration?
            let hasCompletePairing: Bool
            if let preparedPairing {
                existingPairing = preparedPairing.configuration
                hasCompletePairing = preparedPairing.hasSecret
            } else {
                existingPairing = pairingStore.load()
                hasCompletePairing = try existingPairing.map { try secretStore.load(for: $0.deviceID) != nil } ?? false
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
            let model = AppModel(
                coordinator: coordinator,
                initialState: initialState,
                selectedGroups: selectedGroups,
                pairingConfiguration: existingPairing,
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
                networkMonitor: networkMonitor,
                relayController: syntheticRelay,
                personalRelayController: personalRelay,
                relayHealthStore: healthStore,
                authorizationStateLoad: { selectionStore.authorizationStates() },
                savePendingRelayMode: { selectionStore.savePendingRelayMode($0) },
                saveFamilyOnboarding: { selectionStore.saveFamilyOnboarding($0) }
            )
            model.syncJournal = journal
            if personalRelay.hasIdentity {
                model.restoreRelaySetup(mode: .personal, isPaired: personalRelay.isActive, usePreparedResponse: preparedPairing != nil)
            } else if syntheticRelay.hasIdentity {
                model.restoreRelaySetup(mode: .synthetic, isPaired: syntheticRelay.isActive, usePreparedResponse: preparedPairing != nil)
            } else if existingPairing == nil, outboxStore.initialPendingCount == 0,
                      let pendingMode = selectionStore.pendingRelayMode() {
                model.restoreRelaySetup(mode: pendingMode)
            }
            model.legacyCanSwitch = {
                let pending = await outboxStore.localPendingCount()
                return pairingStore.load() == nil && pending == 0
            }
            model.isFamilyOnboarding = model.isRelayMode && selectionStore.isFamilyOnboarding
            model.protectedStores = [syntheticRelay.healthState, personalRelay.healthState, stateStore]
            return model
    }

    private func restoreRelaySetup(mode: RelayDataMode, isPaired: Bool = false, usePreparedResponse: Bool = false) {
        isRelayMode = true
        syncState.isRelay = true
        syncState.relayDataMode = mode
        syncState.isPaired = isPaired
        refreshHistoricalBackfillState()
        familyResponse = usePreparedResponse ? relayController?.preparedFamilyResponse : (try? relayController?.pendingFamilyResponse())
        if mode == .synthetic {
            syncState.authorizationStates = Dictionary(uniqueKeysWithValues: selectedGroups.map { ($0, .requested) })
        }
    }

    static func uiTest(stateName: String?) -> AppModel {
        if stateName == "unavailable" { return unavailable() }
        let requested = Dictionary(uniqueKeysWithValues: HealthDataGroup.coreGroups.map { ($0, AuthorizationGroupState.requested) })
        #if DEBUG
        if ["family-mailbox-offline", "family-one-scan"].contains(stateName ?? ""),
           let invitation = ProcessInfo.processInfo.environment["HEALTHBRIDGE_UI_TEST_FAMILY_INVITE"] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            guard let controller = try? RelayPhoneController(root: root, mode: .personal,
                                                             mailboxClient: OfflineFamilyMailboxFixture()) else { return unavailable() }
            let state = SyncViewState(authorizationStates: requested, isRelay: true, relayDataMode: .personal)
            let model = testFixture(state: state, scenario: stateName, familyController: controller)
            model.isFamilyOnboarding = true
            model.legacyCanSwitch = { true }
            if stateName == "family-mailbox-offline" { Task { await model.prepareFamilyPairing(invitation: invitation) } }
            return model
        }
        #endif
        var state = SyncViewState(isPaired: true, authorizationStates: requested,
                                  lastSuccessAt: Date(timeIntervalSince1970: 1_794_013_260),
                                  serverStatus: "ok", serverStatusIsCurrent: true)
        switch stateName {
        case "relay-queued", "relay-awaiting", "relay-committed", "relay-attention", "relay-results-ready", "relay-results-waiting", "relay-personal-ready", "relay-personal-restricted", "relay-backfill-pending", "relay-backfill-error", "relay-backfill-watermark", "relay-backfill-error-watermark":
            state.isRelay = true
            state.relayDataMode = stateName == "relay-personal-ready" || stateName == "relay-personal-restricted"
                || stateName?.hasPrefix("relay-backfill-") == true ? .personal : .synthetic
            state.serverStatusIsCurrent = false
            let committed = ["relay-committed", "relay-results-ready", "relay-results-waiting", "relay-personal-ready"].contains(stateName)
            state.lastSuccessAt = committed ? Date(timeIntervalSince1970: 1_794_013_260) : nil
            state.relayPendingUpload = stateName == "relay-queued" ? 1 : 0
            state.relayAwaitingMac = stateName == "relay-awaiting" ? 1 : 0
            state.relayNeedsAttention = stateName == "relay-attention" ? 1 : 0
            state.localPendingCount = committed ? 0 : 1
        case "status", "slow-sync", "removal-error", "daily-ready", "daily-waiting", "daily-family-route", "daily-today-only":
            state.authorizationStates[.activity] = .dataAvailable
            state.authorizationStates[.sleep] = .dataAvailable
            state.authorizationStates[.body] = .noVisibleDataOrCheckSettings
        case "processing": state.serverProcessingBacklogCount = 3
        case "error":
            state.localPendingCount = 3
            state.errorCategory = .network
            state.serverStatusIsCurrent = false
        case "paused", "paused-health-error":
            state.isPaused = true
            state.localPendingCount = 3
            state.serverStatusIsCurrent = false
            if stateName == "paused-health-error" { state.errorCategory = .healthData }
        case "contract", "conflict":
            state.errorCategory = stateName == "contract" ? .contract : .conflict
            state.localPendingCount = 3
            state.serverStatusIsCurrent = false
        case "paired-unrequested", "authorization-error": state = SyncViewState(isPaired: true)
        case "paired-partial-authorization":
            state = SyncViewState(isPaired: true, authorizationStates: [.sleep: .requested])
        case "pairing-error": state = SyncViewState(authorizationStates: requested)
        default: state = SyncViewState()
        }
        // Only this explicit restart fixture persists isolated preferences. It still uses fake
        // authorization and memory-only transport: no HealthKit, network or Keychain access.
        let onboardingSelection: HealthSelectionStore?
        if stateName == "onboarding-restart",
           let suite = ProcessInfo.processInfo.environment["HEALTHBRIDGE_UI_TEST_ONBOARDING_SUITE"],
           UUID(uuidString: suite) != nil, let defaults = UserDefaults(suiteName: "HealthBridge.UITests." + suite) {
            onboardingSelection = HealthSelectionStore(userDefaults: defaults)
            state.authorizationStates = onboardingSelection!.authorizationStates()
        } else { onboardingSelection = nil }
        let model = testFixture(state: state, scenario: stateName, selectionStore: onboardingSelection)
        if stateName?.hasPrefix("daily-") == true {
            model.dailyFixtureScenario = stateName
            UserDefaults.standard.set(false, forKey: "daily.hide-scores")
        }
        if stateName == "relay-personal-restricted" {
            model.historicalSyncCutoff = Date().addingTimeInterval(-120 * 86_400)
            let date = Date().addingTimeInterval(-30 * 86_400)
            let count = Set<HKObjectType>(model.effectivePersonalReadGroups.flatMap { HealthDataCatalog.readTypes(for: $0) }).count
            model.limitedHistoricalAccess = HistoricalAccessRestriction(earliestDate: date, latestDate: date,
                restrictedTypeCount: count, totalSelectedTypeCount: count)
        }
        if stateName?.hasPrefix("relay-backfill-") == true {
            model.historicalBackfillPending = true
            model.historicalSyncCutoff = Date().addingTimeInterval(-120 * 86_400)
            model.syncState.localPendingCount = stateName?.contains("watermark") == true ? 400 : 0
            model.syncState.relayCommittedCount = 3
            model.syncState.errorCategory = stateName?.contains("error") == true ? .network : nil
        }
        if let pendingMode = onboardingSelection?.pendingRelayMode() {
            model.restoreRelaySetup(mode: pendingMode)
            model.isFamilyOnboarding = onboardingSelection?.isFamilyOnboarding == true
        }
        #if DEBUG
        if stateName == "relay-results-ready" || stateName == "relay-personal-ready" {
            let binding = RelayResultBinding(warehouseID: "", deviceID: "", epoch: "", envelopeID: "",
                                             batchID: "", commitID: "", envelopeSHA256: "")
            let days = stateName == "relay-personal-ready" ? [
                RelayResultDay(date: "2026-11-07", stepsX100: 0, sleepCentiHours: nil),
                RelayResultDay(date: "2026-11-09", stepsX100: nil, sleepCentiHours: 0)
            ] : [
                RelayResultDay(date: "2026-11-07", stepsX100: 123_400, sleepCentiHours: nil),
                RelayResultDay(date: "2026-11-09", stepsX100: 0, sleepCentiHours: 100)
            ]
            let body = RelayResultBody(binding: binding, completedAt: 1_794_013_260, dailyMetrics: days)
            model.resultFixture = PhoneResultSnapshot(availability: .ready, latest: body, expiresAt: nil, waitingForMoreRecent: false)
        } else if stateName == "relay-results-waiting" {
            model.resultFixture = PhoneResultSnapshot(availability: .waiting, latest: nil, expiresAt: nil, waitingForMoreRecent: true)
        }
        #endif
        return model
    }

    static func unavailable(preparing: Bool = false) -> AppModel {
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
            selectedGroups: HealthDataGroup.coreGroups,
            authorizationRequest: { _ in throw CancellationError() },
            selectionSave: { _ in throw CancellationError() },
            pairingValidate: { _, _ in throw CancellationError() },
            pairingCommit: { _, _ in throw CancellationError() },
            retryFailedItems: { throw CancellationError() },
            isAvailable: false,
            isPreparingStorage: preparing,
            unavailableMessage: "无法打开受保护的本地存储。为保护健康数据，HealthBridge 已停止授权、配对与同步。",
            relayHealthStore: SyntheticRelayHealthStore()
        )
    }

    private static func testFixture(state: SyncViewState, scenario: String?,
                                    selectionStore: HealthSelectionStore? = nil,
                                    familyController: RelayPhoneController? = nil) -> AppModel {
        let healthStore: any HealthStoreReading = scenario == "relay-personal-restricted"
            ? RestrictedHistoricalAccessFixture() : SyntheticRelayHealthStore()
        let storage = SyntheticAppStorage(paired: state.isPaired, pending: state.localPendingCount,
                                          failRemoval: scenario == "removal-error",
                                          terminalFailure: scenario == "contract" ? .contract : (scenario == "conflict" ? .conflict : nil))
        let coordinator = SyncCoordinator(
            initialState: state,
            loadPairing: { storage.configuration },
            loadSecret: { _ in Data("synthetic-secret".utf8) },
            collect: { _, _ in try await Task.sleep(for: .milliseconds(350)) },
            synchronizeRemote: { _, _, _ in
                try await Task.sleep(for: .milliseconds(scenario == "slow-sync" ? 1_500 : 350))
                try storage.upload()
                return ServerSyncStatus(deviceID: "synthetic-iphone", lastBatchAt: nil,
                                        lastSuccessAt: "2026-11-07T09:41:00Z",
                                        serverProcessingBacklogCount: scenario == "processing" ? 3 : 0,
                                        serverStatus: "ok")
            },
            localPendingCount: { storage.pendingCount },
            pauseState: SyncPauseState(paused: state.isPaused)
        )
        return AppModel(
            coordinator: coordinator, initialState: state,
            selectedGroups: selectionStore?.selectedGroups() ?? HealthDataGroup.coreGroups,
            pairingConfiguration: storage.configuration,
            authorizationRequest: { groups in
                try await Task.sleep(for: .milliseconds(350))
                if scenario == "authorization-error" { throw CancellationError() }
                selectionStore?.markAuthorizationRequested(groups)
                return Dictionary(uniqueKeysWithValues: groups.map { ($0, .requested) })
            },
            selectionSave: { try selectionStore?.saveSelectedGroups($0) },
            pairingValidate: { _, _ in
                try await Task.sleep(for: .milliseconds(700))
                if scenario == "pairing-error" { throw PairingInputError.invalid }
            },
            pairingCommit: { configuration, _ in storage.pair(configuration) },
            retryFailedItems: { storage.retryFailed() },
            removeBridgeData: { action in
                try storage.remove(action)
                if action == .deleteLocal { selectionStore?.clear() }
            },
            pendingRemoval: { storage.removalPending },
            personalRelayController: familyController,
            relayHealthStore: healthStore,
            authorizationStateLoad: { selectionStore?.authorizationStates() ?? [:] },
            savePendingRelayMode: { selectionStore?.savePendingRelayMode($0) },
            saveFamilyOnboarding: { selectionStore?.saveFamilyOnboarding($0) }
        )
    }
}

/// Read-only UI fixture; neither permission metadata nor samples reach HKHealthStore.
private struct RestrictedHistoricalAccessFixture: HealthStoreReading {
    let isHealthDataAvailable = true
    func requestReadAuthorization(readTypes: Set<HKObjectType>) async throws {}
    func earliestAuthorizedSampleDates(for types: Set<HKObjectType>) async -> [HKObjectType: Date] {
        Dictionary(uniqueKeysWithValues: types.map { ($0, Date().addingTimeInterval(-30 * 86_400)) })
    }
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?) async throws -> AnchoredChanges {
        AnchoredChanges(records: [], deletedUUIDs: [], newAnchor: anchor)
    }
}

#if DEBUG
private struct OfflineFamilyMailboxFixture: RelayFamilyMailboxClient {
    func submitMailboxResponse(pairing: PhonePairing, response: PhoneFamilyResponse, now: Date) async throws {
        throw PhoneOutboxError.transportUnavailable
    }

    func pollMailboxActivation(pairing: PhonePairing, response: PhoneFamilyResponse, now: Date) async throws -> PhoneFamilyMailboxStatus {
        throw PhoneOutboxError.transportUnavailable
    }

    func discardMailboxSubmission(for pairing: PhonePairing) async throws {}
}
#endif

/// Explicit synthetic launches use memory only: no HealthKit, network, Keychain or persistent stores.
private final class SyntheticAppStorage: @unchecked Sendable {
    private let lock = NSLock()
    private var pairing: PairingConfiguration?
    private var pending: Int
    private var failRemoval: Bool
    private var pendingRemoval = false
    private var terminalFailure: ClientFailureCategory?

    init(paired: Bool, pending: Int, failRemoval: Bool, terminalFailure: ClientFailureCategory?) {
        pairing = paired ? PairingConfiguration(serverURL: URL(string: "http://localhost:8000")!, deviceID: "synthetic-iphone") : nil
        self.pending = pending
        self.failRemoval = failRemoval
        self.terminalFailure = terminalFailure
    }
    var configuration: PairingConfiguration? { lock.withLock { pairing } }
    var pendingCount: Int { lock.withLock { pending } }
    var removalPending: Bool { lock.withLock { pendingRemoval } }
    func pair(_ configuration: PairingConfiguration) { lock.withLock { pairing = configuration } }
    func retryFailed() { lock.withLock { terminalFailure = nil } }
    func upload() throws {
        try lock.withLock {
            if let terminalFailure {
                throw HealthServerClientError(category: terminalFailure, isRetryable: false)
            }
            pending = 0
        }
    }
    func remove(_ action: BridgeRemovalAction) throws {
        try lock.withLock {
            if failRemoval {
                failRemoval = false
                pendingRemoval = true
                throw CancellationError()
            }
            pairing = nil
            if action == .deleteLocal { pending = 0 }
            pendingRemoval = false
        }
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
        let groups = selectionStore.selectedGroups().intersection(HealthDataGroup.coreGroups)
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

#if DEBUG
// Timing control for the isolated acceptance app only. No payload, key or fixture state is injected.
@MainActor
final class RM5QueueObservation {
    static let bundle = "local.openhealthagent.rm4synthetic.HealthBridge"
    let session: String
    let testsResults: Bool
    private let directory: URL
    private var upload = "upload"
    private var completedUploads = 0
    var commandURL: URL { directory.appendingPathComponent("rm5-\(session)-\(upload).json") }
    private(set) var blocksAutomaticUpload = true
    private var failed = false
    private let timeout: Duration

    static func buildObservation(bundle: Bundle = .main,
                                 environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard bundle.bundleIdentifier == Self.bundle,
              let build = bundle.object(forInfoDictionaryKey: "RM5AcceptanceBuildID") as? String,
              UUID(uuidString: build)?.uuidString.lowercased() == build,
              let session = environment["RM5_BUILD_OBSERVATION"],
              UUID(uuidString: session)?.uuidString.lowercased() == session else { return nil }
        return "\(build):\(session)"
    }

    static func fromEnvironment(bundle: String? = Bundle.main.bundleIdentifier,
                                environment: [String: String] = ProcessInfo.processInfo.environment,
                                resultSession: String? = nil) -> RM5QueueObservation? {
        guard bundle == Self.bundle, let session = environment["RM5_QUEUE_OBSERVATION"],
              UUID(uuidString: session)?.uuidString.lowercased() == session else { return nil }
        let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return RM5QueueObservation(session: session, directory: directory, testsResults: resultSession == session)
    }

    init(session: String, directory: URL, timeout: Duration = .seconds(300), testsResults: Bool = false) {
        self.session = session
        self.directory = directory
        self.timeout = timeout
        self.testsResults = testsResults
    }

    // The existing synthetic source, reader and queue still run unchanged.
    // Stage the existing synthetic input types as two normal manual syncs.
    func beginCollection(groups: Set<HealthDataGroup>) -> Set<HealthDataGroup> {
        guard testsResults else { return groups }
        switch completedUploads {
        case 0: return [.activity]
        case 1:
            upload = "upload_second"
            blocksAutomaticUpload = true
            return [.sleep]
        default: return []
        }
    }

    func waitForUpload() async throws {
        guard blocksAutomaticUpload else { return }
        guard !failed else { throw CancellationError() }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        do {
            while clock.now < deadline {
                try Task.checkCancellation()
                if let data = try? Data(contentsOf: commandURL) {
                    guard data.count <= 1024 else { throw CancellationError() }
                    // devicectl can expose the destination before copying finishes.
                    // An incomplete JSON/read never releases the gate; wait within the same deadline.
                    if let object = try? JSONSerialization.jsonObject(with: data) {
                        guard let command = object as? [String: String],
                              command == ["session": session, "command": upload] else { throw CancellationError() }
                        // Keep the public signal until cleanup so copy cannot race its unlink.
                        blocksAutomaticUpload = false
                        completedUploads += 1
                        return
                    }
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw CancellationError()
        } catch { failed = true; throw error }
    }

    func cleanup() throws {
        for name in (testsResults ? ["upload", "upload_second"] : ["upload"]) {
            let url = directory.appendingPathComponent("rm5-\(session)-\(name).json")
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
    }
}

/// Only the opt-in signed synthetic App can import a credential scoped to this run.
@MainActor
final class RM5USBCredential {
    private static let protocolName = "oha-rm5-usb-credential-v1"
    private static let domain = Data("OHA-RM5-USB-CREDENTIAL-HPKE-v1\n".utf8)
    static let maxBytes = 1024

    let offline: Bool
    private let session: String
    private let build: String
    private let url: URL
    private let expectedOfferFingerprint: String?
    private var key: Curve25519.KeyAgreement.PrivateKey?
    private var enrollmentAtPreparation: String?
    private var issued = false

    static func fromEnvironment(bundle: Bundle = .main,
                                environment: [String: String] = ProcessInfo.processInfo.environment) -> RM5USBCredential? {
        guard let mode = environment["RM5_USB_CREDENTIAL"], ["online", "offline", "railway"].contains(mode),
              let observation = RM5QueueObservation.buildObservation(bundle: bundle, environment: environment) else { return nil }
        let parts = observation.split(separator: ":").map(String.init)
        guard parts.count == 2,
              mode == "offline" || environment["RM5_RESULT_OBSERVATION"] == parts[1] else { return nil }
        let expectedOfferFingerprint = environment["RM5_USB_EXPECTED_OFFER_SHA256"]
        if mode == "railway" {
            guard expectedOfferFingerprint?.range(of: #"\A[0-9a-f]{64}\z"#, options: .regularExpression) != nil
            else { return nil }
        }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return RM5USBCredential(session: parts[1], build: parts[0], directory: documents, offline: mode == "offline",
                                expectedOfferFingerprint: mode == "railway" ? expectedOfferFingerprint : nil)
    }

    init(session: String, build: String, directory: URL, offline: Bool = false, expectedOfferFingerprint: String? = nil) {
        self.session = session
        self.build = build
        self.offline = offline
        self.expectedOfferFingerprint = expectedOfferFingerprint
        url = directory.appendingPathComponent("rm5-\(session)-credential.json")
    }

    func prepare(enrollment: String, offerFingerprint: String? = nil,
                 key: Curve25519.KeyAgreement.PrivateKey = .init()) -> String? {
        guard !issued, expectedOfferFingerprint == nil || expectedOfferFingerprint == offerFingerprint else { return nil }
        issued = true
        self.key = key
        enrollmentAtPreparation = enrollment
        return RelayEnvelope.base64(key.publicKey.rawRepresentation)
    }

    func invalidate() {
        if issued { key = nil; enrollmentAtPreparation = nil }
    }

    func cleanup() throws {
        invalidate()
        do { try FileManager.default.removeItem(at: url) }
        catch CocoaError.fileNoSuchFile {} // A successfully consumed handoff already removed its file.
    }

    func consume(enrollment: String, offerFingerprint: String? = nil, now: Date = Date()) throws -> Data {
        let once = key
        let prepared = enrollmentAtPreparation
        invalidate()
        guard let once, prepared == enrollment,
              expectedOfferFingerprint == nil || expectedOfferFingerprint == offerFingerprint else {
            try cleanup()
            throw RelayError.invalidProtocol
        }
        let file: FileHandle
        do {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink == false else { throw RelayError.invalidProtocol }
            file = try FileHandle(forReadingFrom: url)
        } catch {
            try cleanup()
            throw error
        }
        defer { try? file.close() }
        // Unlink before decrypting, and never leave an activation retry with this private key.
        try cleanup()
        guard let raw = try file.read(upToCount: Self.maxBytes + 1) else { throw RelayError.invalidProtocol }
        return try Self.open(raw, key: once, session: session, build: build, enrollment: enrollment, now: now)
    }

    private static func open(_ raw: Data, key: Curve25519.KeyAgreement.PrivateKey, session: String,
                             build: String, enrollment: String, now: Date) throws -> Data {
        let envelope = try CanonicalJSON.object(raw, limit: Self.maxBytes)
        let hash = SHA256.hash(data: Data(enrollment.utf8)).map { String(format: "%02x", $0) }.joined()
        guard Set(envelope.keys) == ["header", "enc", "ciphertext"],
              let header = envelope["header"] as? [String: Any],
              Set(header.keys) == ["protocol", "session", "build_id", "enrollment_sha256", "expires_at"],
              header["protocol"] as? String == Self.protocolName,
              header["session"] as? String == session,
              header["build_id"] as? String == build,
              header["enrollment_sha256"] as? String == hash,
              let expiry = header["expires_at"] as? NSNumber, CFGetTypeID(expiry) != CFBooleanGetTypeID(),
              expiry.doubleValue.rounded(.towardZero) == expiry.doubleValue,
              now.timeIntervalSince1970 < expiry.doubleValue,
              expiry.doubleValue <= now.timeIntervalSince1970 + 120 else {
            throw RelayError.invalidProtocol
        }
        let aad = try CanonicalJSON.encode(header)
        let enc = try RelayEnvelope.unbase64(envelope["enc"], length: 32)
        let ciphertext = try RelayEnvelope.unbase64(envelope["ciphertext"], length: 48)
        var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                                           info: Self.domain + aad, encapsulatedKey: enc)
        return try recipient.open(ciphertext, authenticating: aad)
    }
}
#endif

extension AppModel {
    var supportsDailyPage: Bool { isFamilyRelay || dailyFixtureScenario != nil }
    var dailyCanRead: Bool { isAvailable && !removalActive && !pendingRemoval() && relayDataAvailable }
    var dailyCanDownload: Bool { dailyCanRead && syncState.isPaired && !syncState.isPaused && !isBusy }

    func clearDailyCache() {
        dailyCache = DailyReadCache()
        dailyCacheGeneration = UUID()
    }

    func cachedDailyLocal(date: Date) -> DailyLocalRecords? {
        guard dailyCanRead else { return nil }
        return dailyCache.records(for: date, groups: selectedGroups, calendar: .current)
    }

    func readDailyLocal(date: Date, calendar: Calendar = .current, groups requestedGroups: Set<HealthDataGroup>? = nil,
                        refresh: Bool = false) async throws -> DailyLocalRecords {
        guard !Task.isCancelled, dailyCanRead else { throw CancellationError() }
        let selected = selectedGroups
        let groups = requestedGroups?.intersection(selected) ?? selected
        if !refresh, let hit = dailyCache.records(for: date, groups: groups, calendar: calendar) { return hit }
        let generation = dailyCacheGeneration
        let reader: any DailyHealthReading
        if let dailyReader { reader = dailyReader }
        else if dailyFixtureScenario != nil || (isRelayMode && syncState.relayDataMode == .synthetic) {
            reader = SyntheticDailyHealthReader()
        } else { reader = DailyHealthKitReader() }
        let result = try await reader.read(date: date, groups: groups, calendar: calendar)
        guard !Task.isCancelled, dailyCanRead, selectedGroups == selected,
              generation == dailyCacheGeneration else { throw CancellationError() }
        dailyCache.store(result, groups: groups, calendar: calendar)
        return result
    }

    func needsDailyRefresh(_ cached: DailyRemoteRecords) -> Bool {
        dailyCanDownload && dailyCache.needsAnalysisRefresh(cached, committed: syncState.relayCommittedCount)
    }

    func readDailyRemote(date: String, hideScores: Bool, refresh: Bool) async -> DailyRemoteRecords {
        guard dailyCanRead else { return .init(state: "unavailable") }
        #if DEBUG
        if let dailyFixtureScenario {
            if dailyFixtureScenario == "daily-waiting" { return .init(state: "waiting") }
            if dailyFixtureScenario == "daily-today-only", date != DailyHealthDates.key(Date()) { return .init(state: "empty") }
            return Self.dailyFixture(date: date, groups: selectedGroups, hideScores: hideScores)
        }
        #endif
        guard isFamilyRelay, syncState.isPaired, let outbox = relayController?.outbox else { return .init() }
        let groups = Set(selectedGroups.map(\.rawValue))
        do {
            try await relayController?.resumeFamilyDailyAccess()
            let value: DailySnapshot
            if refresh && dailyCanDownload {
                let committed = syncState.relayCommittedCount
                let generation = dailyCacheGeneration
                value = try await outbox.refreshDaily(date: date, groups: groups, hideScores: hideScores)
                if !Task.isCancelled, generation == dailyCacheGeneration, value.state == "ready" {
                    dailyCache.lastAnalysisCheck = (Date(), committed)
                }
            } else { value = try await outbox.dailyCached(date: date, groups: groups, hideScores: hideScores) }
            try Task.checkCancellation()
            guard dailyCanRead, groups == Set(selectedGroups.map(\.rawValue)) else { return .init() }
            let projection = try value.projection.map { try JSONDecoder().decode(DailyProjection.self, from: $0) }
            guard projection?.days.allSatisfy({ $0.local_date == date }) ?? true else { return .init(state: "updating") }
            return .init(state: value.state, expiresAt: value.expiresAt, projection: projection)
        } catch is CancellationError { return .init() }
        catch { return .init(state: "offline") }
    }

    func inspectDailyOffer(_ invitation: String) async throws -> DailyScope {
        guard dailyCanDownload, let outbox = relayController?.outbox else { throw CancellationError() }
        return try await outbox.dailyOffer(invitation)
    }
    func acceptDailyOffer(_ invitation: String, scope: DailyScope) async throws -> DailyConfirmation {
        guard dailyCanDownload, let outbox = relayController?.outbox else { throw CancellationError() }
        return try await outbox.acceptDailyOffer(invitation, scope: scope)
    }
    var dailyAccessSetupIssue: String? { relayController?.dailySetupIssue }

    func dailyEnrollment() async throws -> DailyEnrollment? {
        guard dailyCanRead, let outbox = relayController?.outbox else { return nil }
        try await relayController?.resumeFamilyDailyAccess()
        return try await outbox.dailyEnrollment()
    }
    func removeDailyAccess() async throws {
        guard dailyCanRead, let relayController else { throw CancellationError() }
        try await relayController.removeDailyAccess()
    }

    #if DEBUG
    private static func dailyFixture(date: String, groups: Set<HealthDataGroup>, hideScores: Bool) -> DailyRemoteRecords {
        let full = groups.isSuperset(of: HealthDataGroup.coreGroups)
        let ready = groups.contains(.heart) && groups.contains(.sleep)
        let numbers = !hideScores
        let null = NSNull()
        let now = Date().timeIntervalSince1970
        let scope: [String: Any] = ["groups": groups.map(\.rawValue).sorted(), "days": 60, "briefs": false, "hide_scores": hideScores]
        let factors: [[String: Any]] = numbers ? [
            ["key": "sleep", "label": "睡眠表现", "value": 7.4, "unit": "h", "days": 28, "baseline": 7.1, "band": "typical"],
            ["key": "resting_hr", "label": "静息心率", "value": 56, "unit": "bpm", "days": 28, "baseline": 57, "band": "typical"],
            ["key": "night_hrv", "label": "夜间 HRV", "value": 49, "unit": "ms", "days": 26, "baseline": 48, "band": "typical"]
        ] : []
        let readiness: Any = ready ? ["status": "ready", "action_label": "状态平稳", "action_tier": "steady", "overall_baseline_tier": "established", "score": numbers ? 7.1 as Any : null, "factors": factors, "series": numbers ? [["date": date, "score": 7.1]] : []] as [String: Any] : null
        func trend(_ key: String, _ label: String, _ direction: String?, _ recent: Double,
                   _ previous: Double, _ unit: String) -> [String: Any] {
            let level: String
            switch direction {
            case "accelerating", "improving": level = "稳步提升"
            case "steady": level = "保持良好"
            case "softening", "declining": level = "有提升空间"
            default: level = "仅观察体重变化"
            }
            return ["key": key, "label": label, "level": level,
             "direction": direction as Any? ?? null, "recent": numbers ? recent as Any : null,
             "previous": numbers ? previous as Any : null, "unit": unit, "recent_days": 28, "previous_days": 81]
        }
        let trends = full ? [
            trend("sleep_rhythm", "睡眠节律", "softening", 6.8, 7.2, "h"),
            trend("daily_activity", "日常活动", "improving", 8120, 7200, "count/day"),
            trend("aerobic_fitness", "有氧心肺", "improving", 42.8, 41.9, "ml/kg/min"),
            trend("strength_maintenance", "力量维持", "accelerating", 65, 40, "min/week"),
            trend("resting_cardiovascular", "静息心血管", "steady", 63, 64, "bpm"),
            trend("body_composition", "身体成分", nil, 71.2, 71.8, "kg")
        ] : []
        let sleep: Any = groups.contains(.sleep) ? [
            "efficiency": numbers ? 92 as Any : null, "debt_hours": numbers ? 2.4 as Any : null,
            "bedtime": "00:00–00:30"
        ] as [String: Any] : null
        let totals: [String: Any] = ["sleep_nights": groups.contains(.sleep) ? 3 as Any : null, "step_days": groups.contains(.activity) ? 4 as Any : null, "zone_minutes": groups.contains(.activity) && groups.contains(.heart) ? 137 as Any : null, "strength_count": groups.contains(.activity) ? 1 as Any : null]
        let day: [String: Any] = ["local_date": date, "generated_at": now, "input_as_of": now - 900, "readiness": readiness, "sleep": sleep, "trends": trends, "workouts": [], "week": ["current": totals, "previous": totals, "sleep_target_minutes": groups.contains(.sleep) ? 450 as Any : null, "steps_target": groups.contains(.activity) ? 8000 as Any : null], "briefs": []]
        let object: [String: Any] = ["schema": "daily_projection_v1", "member_id": "synthetic", "as_of_date": date, "timezone": TimeZone.current.identifier, "algorithm_version": "synthetic", "hide_scores_mode": hideScores, "scope": scope, "history_status": "available", "days": [day], "week_rows": []]
        do {
            let data = try JSONSerialization.data(withJSONObject: object)
            let projection = try JSONDecoder().decode(DailyProjection.self, from: data)
            return .init(state: "ready", expiresAt: Date().addingTimeInterval(48 * 3600), projection: projection)
        } catch { return .init(state: "unavailable") }
    }
    #endif
}
