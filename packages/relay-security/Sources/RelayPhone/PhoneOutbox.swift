import CryptoKit
import Foundation
import RelaySecurity
import Security

public struct PhoneOutboxSnapshot: Equatable, Sendable {
    public let pendingUpload: Int
    public let awaitingMac: Int
    public let needsAttention: Int
    public let lastCommittedAt: Date?
    public let committedCount: UInt64
    public let lastSyncedAt: Date?
    /// Completed A2 facts observed by this actor, including cleanup across a paused/error boundary.
    public let settledBatchIDs: Set<String>

    public var unconfirmedCount: Int { pendingUpload + awaitingMac + needsAttention }
}

/// Attempted requests and durable acknowledgements, independent of cancellable UI snapshots.
public enum PhoneOutboxActivity: Sendable {
    case request(uploading: Bool), acceptedA1, confirmedA2
}

public enum PhoneOutboxStepOutcome: Equatable, Sendable {
    case uploadedA1, confirmedA2, polledAwaitingMac, quarantined, renewed, settledLocalReceipt
    case renewalLimitReached, deferredMissing
}

public struct PhoneOutboxStep: Equatable, Sendable {
    public let snapshot: PhoneOutboxSnapshot
    public let outcome: PhoneOutboxStepOutcome
    public let batchID: String
}

public struct PhoneOutboxPassResult: Equatable, Sendable {
    public let snapshot: PhoneOutboxSnapshot
    public let requestsSent: Int
    public let uploadsSent: Int
    /// A2 confirmations completed in this pass, including recovered local receipts.
    public let a2ConfirmedCount: Int
    public let rateLimitedUntil: Date?
    public let pacedUploadUntil: Date?
    /// Ready local work or HTTP work that neither cooldown currently blocks.
    public let hasMoreReadyWork: Bool
}

public actor PhoneOutbox {
    public static let uploadLimitPerMinute = 60
    public static let uploadRateWindow: TimeInterval = 60

    private enum Phase: String, Codable {
        case activating, active, disconnecting, inactive, deleting
    }

    private struct Control: Codable {
        var pairing: PhonePairing
        var phase: Phase
        var lastCommittedAt: Date?
        var nextSequence: UInt64?
        var familyReceipts: FamilyReceipts?
        var lastSyncedAt: Date?
    }

    private struct FamilyReceipts: Codable {
        let count: UInt64
        let lastBatchID: String
    }

    private enum Attention: String, Codable {
        case quarantined, invalidReply, rejected, renewalLimit
    }

    private struct Entry: Codable {
        let id: String
        let batch: Data
        var checkpoint: Data?
        var envelopeID: String
        var envelope: Data
        var createdEnvelopes = 1
        var retryWindowBase = 0
        var accepted = false
        var attention: Attention?
        var missingSince: Date?
        var transientFailures = 0
        var nextAttemptAt: Date
        var verifiedReceipt: Data?
        var committedAt: Date?
        var sequence: UInt64?
    }

    /// Startup display hints only. Read the actor methods for current pairing and access.
    public nonisolated let initialOwner: PhonePairing?
    public nonisolated let initialIsActive: Bool
    public nonisolated let initialRemovalPending: Bool
    public nonisolated let initialDisconnectPending: Bool

    private static let controlName = "owner.plist"
    private static let controlLimit = 16 * 1024
    private static let plaintextLimit = 512 * 1024
    private static let envelopeLimit = 1024 * 1024
    private static let checkpointLimit = 1024 * 1024
    private static let entryLimit = 3 * 1024 * 1024
    private static let receiptGrowthReserve = 10 * 1024
    private static let pollInterval: TimeInterval = 60
    private static let missingInterval: TimeInterval = 15 * 60
    private let files: PhoneFiles
    private let keys: any PhoneKeyAccess
    private let allowLoopbackHTTP: Bool
    private let send: @Sendable (URLRequest) async throws -> PhoneHTTPResult
    private let sendResult: @Sendable (URLRequest) async throws -> PhoneHTTPResult
    private let daily: PhoneDailyStore
    private let sendDaily: @Sendable (URLRequest, Int) async throws -> PhoneHTTPResult
    private var dailyRequest: UUID?
    private var dailyDate: String?
    private let results: PhoneResultStore
    private let countLimit: Int
    private let bytesLimit: Int
    private let monotonicNow: @Sendable () -> ContinuousClock.Instant
    private var syncing = false
    private var erasing = false
    private var checkingResults = false
    private var resultGeneration = UUID()
    private var resultAuthorizationDenied = false
    private var recentRequestTimes: [ContinuousClock.Instant] = []
    private var globalRateLimitUntil: ContinuousClock.Instant?
    private var completedBatchIDs: Set<String> = []
    private var quotaDeviceID: String?

    /// The injected clock must advance monotonically; wall dates only sign and schedule entries.
    public init(
        root: URL, keys: any PhoneKeyAccess = PhoneKeychain(), allowLoopbackHTTP: Bool = false,
        monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        let http = PhoneRelayHTTP()
        let resultHTTP = PhoneRelayHTTP(resourceTimeout: 6)
        self.init(root: root, keys: keys, allowLoopbackHTTP: allowLoopbackHTTP, monotonicNow: monotonicNow,
                  sendDaily: { try await resultHTTP.send($0, limit: $1) },
                  sendResult: { try await resultHTTP.send($0, limit: RelayResultEnvelope.maxBytes) },
                  send: { try await http.send($0) })
    }

    init(
        root: URL, keys: any PhoneKeyAccess, allowLoopbackHTTP: Bool = false,
        countLimit: Int = 1000, bytesLimit: Int = 200 * 1024 * 1024,
        fileHooks: PhoneFiles.Hooks = PhoneFiles.Hooks(),
        resultHooks: PhoneFiles.Hooks = PhoneFiles.Hooks(),
        monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        sendDaily: (@Sendable (URLRequest, Int) async throws -> PhoneHTTPResult)? = nil,
        sendResult: (@Sendable (URLRequest) async throws -> PhoneHTTPResult)? = nil,
        send: @escaping @Sendable (URLRequest) async throws -> PhoneHTTPResult
    ) {
        let files = PhoneFiles(root: root, hooks: fileHooks)
        self.files = files
        self.keys = keys
        self.allowLoopbackHTTP = allowLoopbackHTTP
        self.countLimit = countLimit
        self.bytesLimit = bytesLimit
        self.monotonicNow = monotonicNow
        self.send = send
        self.sendResult = sendResult ?? send
        if let sendDaily { self.sendDaily = sendDaily }
        else { self.sendDaily = { request, _ in try await send(request) } }
        daily = PhoneDailyStore(files:PhoneFiles(root:root.appendingPathExtension("daily"),hooks:resultHooks),keys:keys)
        results = PhoneResultStore(root: root.appendingPathExtension("results"), hooks: resultHooks)
        let saved = try? Self.readControl(files, allowLoopbackHTTP: allowLoopbackHTTP)
        initialOwner = saved?.pairing
        initialIsActive = saved?.phase == .active
        initialRemovalPending = saved?.phase == .deleting
        initialDisconnectPending = saved?.phase == .disconnecting
        quotaDeviceID = saved?.pairing.deviceID
    }

    public func owner() throws -> PhonePairing? {
        try control()?.pairing
    }

    public func canRenewTransportRegistration() throws -> Bool {
        try requireIdle()
        guard let saved = try control() else { return true }
        return saved.phase == .inactive
    }

    public func activePairing() throws -> PhonePairing? {
        guard let saved = try control(), saved.phase == .active else { return nil }
        return saved.pairing
    }

    public func removalPending() throws -> Bool { try control()?.phase == .deleting }

    public func disconnectPending() throws -> Bool { try control()?.phase == .disconnecting }

    public func processingResultsAuthorizationDenied() -> Bool { resultAuthorizationDenied }

    public func activate(_ pairing: PhonePairing, uploadKey: Data, now: Date = Date()) async throws {
        try requireIdle()
        guard !checkingResults else { throw PhoneOutboxError.busy }
        try pairing.validate(allowLoopbackHTTP: allowLoopbackHTTP)
        guard pairing.family == nil else { throw PhoneOutboxError.invalidPairing }
        guard uploadKey.count == 32 else { throw PhoneOutboxError.credentialUnavailable }

        let saved = try control()
        if let saved {
            guard saved.phase != .deleting else { throw PhoneOutboxError.removalPending }
            guard pairing.hasSameOwner(as: saved.pairing) else { throw PhoneOutboxError.ownerMismatch }
            if saved.phase == .disconnecting { throw PhoneOutboxError.removalPending }
            if [.active, .activating].contains(saved.phase), saved.pairing != pairing {
                throw PhoneOutboxError.ownerMismatch
            }
        }
        let deviceKey = try signingKey(for: pairing)
        guard deviceKey.rawRepresentation != uploadKey else { throw PhoneOutboxError.credentialUnavailable }
        if let resultKeys = pairing.resultKeys {
            let local = try resultRecipientKey(for: pairing, resultKeys: resultKeys)
            guard local.rawRepresentation != uploadKey, local.rawRepresentation != deviceKey.rawRepresentation else {
                throw PhoneOutboxError.credentialUnavailable
            }
        }
        if saved?.phase == .active {
            guard try loadUploadKey(for: pairing) == uploadKey else { throw PhoneOutboxError.credentialUnavailable }
            return
        }

        // Confirm the scoped HMAC credential with a status lookup for a fresh
        // random ID. This sends no batch and accepts no pairing material from relay.
        syncing = true
        defer { syncing = false }
        useRequestQuota(for: pairing)
        let challenge = try PhoneRelayHTTP.request(pairing: pairing, uploadKey: uploadKey,
                                                   envelopeID: UUID().uuidString.lowercased(), envelope: nil, now: now)
        guard rateLimitDeadline(at: monotonicNow()) == nil, requestDeadline(at: monotonicNow()) == nil else {
            throw PhoneOutboxError.transportUnavailable
        }
        recentRequestTimes.append(monotonicNow())
        let response = try await send(challenge)
        if response.status == 429 {
            registerRateLimit(response.retryAfter, failures: 0)
            throw PhoneOutboxError.transportUnavailable
        }
        try Task.checkCancellation()
        guard response.status == 404, PhoneRelayStatus.isRelayRejection(response.body) else {
            throw PhoneOutboxError.relayRejected
        }

        try files.discardInterruptedWrites()
        var candidate = Control(pairing: pairing, phase: .activating, lastCommittedAt: saved?.lastCommittedAt,
                                nextSequence: saved?.nextSequence)
        try writeControl(candidate)
        do {
            do {
                let existing = try keys.load(warehouseID: pairing.warehouseID, purpose: .upload, keyID: pairing.uploadKeyID)
                guard existing == uploadKey else { throw PhoneOutboxError.credentialUnavailable }
            } catch RelayError.unavailableKeychain(errSecItemNotFound) {
                try keys.saveNew(uploadKey, warehouseID: pairing.warehouseID, purpose: .upload, keyID: pairing.uploadKeyID)
            }
        } catch {
            throw PhoneOutboxError.credentialUnavailable
        }
        if pairing.resultKeys != nil, try resultsDenied(for: pairing) {
            try results.clearCache(for: pairing, now: now)
            try results.clearDenial(for: pairing)
        }
        candidate.phase = .active
        try writeControl(candidate)
        resultAuthorizationDenied = false
    }

    /// Check a new invitation against any inactive identity before saving draft credentials.
    public func requireFamilyDraft(_ pairing: PhonePairing) throws {
        try requireIdle()
        _ = try familyActivationSource(for: pairing, allowsActive: false)
    }

    private func familyActivationSource(for pairing: PhonePairing, allowsActive: Bool) throws -> Control? {
        try pairing.validate(allowLoopbackHTTP: allowLoopbackHTTP)
        guard let family = pairing.family else { throw PhoneOutboxError.invalidPairing }
        guard let saved = try control() else { return nil }
        if allowsActive, saved.phase == .active, saved.pairing == pairing { return saved }
        guard saved.phase != .deleting, saved.phase != .disconnecting else { throw PhoneOutboxError.removalPending }
        guard saved.phase == .inactive else { throw PhoneOutboxError.familyRebindRequiresDisconnect }
        let previous = saved.pairing
        guard pairing.warehouseID == previous.warehouseID, pairing.deviceID == previous.deviceID else {
            throw PhoneOutboxError.familyRebindOwnerMismatch
        }
        if let previousFamily = previous.family {
            guard family.memberID == previousFamily.memberID else { throw PhoneOutboxError.familyRebindOwnerMismatch }
        } else {
            guard pairing.recipientKeyID == previous.recipientKeyID, pairing.recipientPublic == previous.recipientPublic,
                  pairing.receiptKeyID == previous.receiptKeyID, pairing.receiptPublic == previous.receiptPublic else {
                throw PhoneOutboxError.familyRebindOwnerMismatch
            }
            for id in try entryIDs() where try entry(id).verifiedReceipt == nil {
                throw PhoneOutboxError.familyUpgradeAwaitingA2
            }
        }
        guard pairing.epoch != previous.epoch, pairing.deviceSigningKeyID != previous.deviceSigningKeyID,
              pairing.devicePublic != previous.devicePublic, pairing.uploadKeyID != previous.uploadKeyID,
              pairing.uploadPrincipalID != previous.uploadPrincipalID else {
            throw PhoneOutboxError.ownerMismatch
        }
        return saved
    }

    /// Called only after the owner confirms Mac has activated the invitation.
    public func activateFamily(_ pairing: PhonePairing, dailyDraftDirectory: URL? = nil, now: Date = Date()) throws {
        try activateFamilyIdentity(pairing, now: now)
        if let dailyDraftDirectory { try restoreFamilyDailyDraft(pairing, directory: dailyDraftDirectory) }
    }

    public func prepareFamilyDailyDraft(_ pairing: PhonePairing, scope: DailyScope,
                                       directory: URL, now: Date = Date()) throws -> DailyConfirmation {
        try requireFamilyDraft(pairing)
        return try PhoneFamilyDailyDraft(directory: directory, keys: keys, hooks: daily.files.hooks)
            .prepare(pairing: pairing, scope: scope, now: now)
    }

    public func discardFamilyDailyDraft(_ pairing: PhonePairing, directory: URL) throws {
        try PhoneFamilyDailyDraft(directory: directory, keys: keys, hooks: daily.files.hooks).discard(pairing: pairing)
    }

    public func resumeFamilyDailyDraft(directory: URL) throws {
        guard let pairing = try activePairing(), pairing.family?.protocolVersion != nil else { return }
        try requireIdle()
        try restoreFamilyDailyDraft(pairing, directory: directory)
    }

    private func restoreFamilyDailyDraft(_ pairing: PhonePairing, directory: URL) throws {
        let draft = PhoneFamilyDailyDraft(directory: directory, keys: keys, hooks: daily.files.hooks)
        guard let state = try draft.store.load(pairing) else { return }
        let digest = Data(PhoneRelayHTTP.digest(Data(state.confirmation.json.utf8)).utf8)
        if try daily.files.read("family-consumed", limit: 64) == digest {
            try draft.finishTransfer()
            return
        }
        try draft.validateKey(pairing: pairing, confirmation: state.confirmation)
        if let current = try daily.load(pairing) {
            guard current.confirmation == state.confirmation else { throw PhoneOutboxError.invalidPairing }
        } else { try daily.save(state) }
        try daily.files.write(digest, to: "family-consumed")
        try draft.finishTransfer()
    }

    private func activateFamilyIdentity(_ pairing: PhonePairing, now: Date) throws {
        try requireIdle()
        let saved = try familyActivationSource(for: pairing, allowsActive: true)
        let signingKey = try signingKey(for: pairing)
        guard try loadUploadKey(for: pairing) != signingKey.rawRepresentation else {
            throw PhoneOutboxError.credentialUnavailable
        }
        if saved?.phase == .active { return }
        try files.discardInterruptedWrites()
        guard var previous = saved else {
            try writeControl(Control(pairing: pairing, phase: .active))
            return
        }

        // Keep the durable owner inactive until every atomic entry rewrite succeeds.
        // The new signature identifies entries already rewritten by an interrupted attempt.
        let oldPairing = previous.pairing
        let crypto = try pairing.cryptoPairing()
        var ids = try entryIDs()
        if let last = previous.familyReceipts?.lastBatchID, let index = ids.firstIndex(of: last) {
            ids.remove(at: index)
            ids.insert(last, at: 0)
        }
        for id in ids {
            try Task.checkCancellation()
            var pending = try entry(id)
            if pending.verifiedReceipt != nil {
                guard pending.checkpoint == nil else { throw PhoneOutboxError.storageUnavailable }
                try finishAcknowledged(pending, control: &previous, now: now)
            } else if (try? verifyEnvelopeBinding(pending, pairing: crypto)) == nil {
                let (_, body, batchID) = try Self.canonicalBatch(pending.batch, pairing: pairing)
                guard batchID == id, pending.createdEnvelopes < Int.max else {
                    throw PhoneOutboxError.storageUnavailable
                }
                pending.retryWindowBase = pending.createdEnvelopes
                try replaceEnvelope(&pending, body: body, pairing: pairing, now: now)
                try writeEntry(pending)
            }
        }
        try Task.checkCancellation()
        if let resultKeys = oldPairing.resultKeys {
            try results.delete(for: oldPairing)
            try deleteKey(.resultRecipient, pairing: oldPairing, keyID: resultKeys.recipientKeyID)
        }
        // The old private key has no remaining entries to sign. A retry uses
        // the new draft's key and the old public identity until this commit.
        try deleteKey(.deviceSignature, pairing: oldPairing, keyID: oldPairing.deviceSigningKeyID)
        previous.pairing = pairing
        previous.phase = .active
        previous.lastSyncedAt = nil
        try writeControl(previous)
        resultAuthorizationDenied = false
    }

    public func disconnect() throws {
        try requireIdle()
        guard var saved = try control(), saved.phase != .inactive else { return }
        guard saved.phase != .deleting else { throw PhoneOutboxError.removalPending }
        try files.discardInterruptedWrites()
        saved.phase = .disconnecting
        try writeControl(saved)
        completedBatchIDs.removeAll()
        resultGeneration = UUID()
        dailyRequest = nil
        try daily.remove(saved.pairing)
        if saved.pairing.resultKeys != nil { try results.clearCache(for: saved.pairing, now: Date()) }
        try deleteKey(.upload, pairing: saved.pairing, keyID: saved.pairing.uploadKeyID)
        saved.phase = .inactive
        try writeControl(saved)
    }

    /// Called only after the user confirms local deletion. Checkpoint cleanup must be
    /// idempotent because an interrupted erasure is completed with the same operation.
    public func deleteLocalData(clearCheckpoint: @Sendable () async throws -> Void) async throws {
        try requireIdle()
        erasing = true
        defer { erasing = false }

        let ids = try entryIDs()
        let saved = try control()
        try files.discardInterruptedWrites()
        if var saved {
            saved.phase = .deleting
            try writeControl(saved)
        }
        completedBatchIDs.removeAll()
        resultGeneration = UUID()
        for id in ids { try files.remove(Self.fileName(id)) }
        do {
            try await clearCheckpoint()
        } catch {
            throw PhoneOutboxError.storageUnavailable
        }
        if let pairing = saved?.pairing {
            dailyRequest = nil
            try daily.remove(pairing)
            if let resultKeys = pairing.resultKeys {
                try results.delete(for: pairing)
                try deleteKey(.resultRecipient, pairing: pairing, keyID: resultKeys.recipientKeyID)
            }
            try deleteKey(.upload, pairing: pairing, keyID: pairing.uploadKeyID)
            try deleteKey(.deviceSignature, pairing: pairing, keyID: pairing.deviceSigningKeyID)
            try files.remove(Self.controlName)
        }
    }

    @discardableResult
    public func enqueue(batch: Data, checkpoint: Data?, now: Date = Date()) throws -> String {
        guard !erasing else { throw PhoneOutboxError.removalPending }
        var saved = try requireActive()
        try files.discardInterruptedWrites()
        let ids = try entryIDs()
        guard checkpoint.map({ $0.count <= Self.checkpointLimit }) ?? true else {
            throw PhoneOutboxError.capacity
        }
        let (raw, body, id) = try Self.canonicalBatch(batch, pairing: saved.pairing)
        if ids.contains(id) {
            let existing = try entry(id)
            guard existing.batch == raw, existing.checkpoint == checkpoint else {
                throw PhoneOutboxError.invalidBatch
            }
            return id
        }
        if ids.count >= countLimit {
            let unconfirmed = try ids.reduce(into: 0) { count, id in
                if try entry(id).verifiedReceipt == nil { count += 1 }
            }
            guard unconfirmed < countLimit else { throw PhoneOutboxError.capacity }
        }
        let maxExistingSequence = try ids.reduce(UInt64(0)) { maximum, id in
            max(maximum, try entry(id).sequence ?? 0)
        }
        guard maxExistingSequence < UInt64.max else { throw PhoneOutboxError.storageUnavailable }
        let sequence = max(saved.nextSequence ?? 1, maxExistingSequence + 1)
        guard sequence < UInt64.max else { throw PhoneOutboxError.storageUnavailable }
        saved.nextSequence = sequence + 1
        let (envelopeID, envelope) = try makeEnvelope(body, pairing: saved.pairing)
        let pending = Entry(id: id, batch: raw, checkpoint: checkpoint, envelopeID: envelopeID,
                            envelope: envelope, nextAttemptAt: now, sequence: sequence)
        let data = try encode(pending, limit: Self.entryLimit)
        // Leave room for the largest replacement and the eventual receipt markers
        // even when the queue is full. The staging file counts towards the byte limit.
        let reserve = Self.entryLimit + Self.controlLimit + (ids.count + 1) * Self.receiptGrowthReserve
        try ensureSpace(for: data.count, reserve: reserve)
        try writeControl(saved)
        try files.write(data, to: Self.fileName(id))
        return id
    }

    public func checkpointedIDs() throws -> [String] {
        guard !erasing else { throw PhoneOutboxError.removalPending }
        _ = try requireActive()
        return try entryIDs().filter { try entry($0).checkpoint != nil }
    }

    public func checkpoint(for id: String) throws -> Data? {
        guard !erasing else { throw PhoneOutboxError.removalPending }
        _ = try requireActive()
        guard try entryIDs().contains(id) else { return nil }
        return try entry(id).checkpoint
    }

    public func markCheckpointCommitted(_ id: String) throws {
        guard !erasing else { throw PhoneOutboxError.removalPending }
        var saved = try requireActive()
        guard try entryIDs().contains(id) else { return }
        var pending = try entry(id)
        if pending.checkpoint != nil {
            pending.checkpoint = nil
            try writeEntry(pending)
        }
        if pending.verifiedReceipt != nil {
            // Avoid changing the family count while synchronize holds its control snapshot.
            if saved.pairing.family != nil && syncing { return }
            try finishAcknowledged(pending, control: &saved, now: Date())
        }
    }

    public func snapshot() throws -> PhoneOutboxSnapshot {
        try queueState().snapshot
    }

    public func unconfirmedBatchIDs() throws -> Set<String> {
        guard !erasing else { throw PhoneOutboxError.removalPending }
        _ = try requireActive()
        return try Set(entryIDs().filter { try entry($0).committedAt == nil })
    }

    /// A read-only in-memory ledger; callers deduplicate and filter by their session's batch IDs.
    public func settledBatchIDs() -> Set<String> { completedBatchIDs }

    /// Snapshot and optional scheduling hints share one protected queue traversal.
    private func queueState(now: Date? = nil) throws -> (
        snapshot: PhoneOutboxSnapshot, rateLimitedUntil: Date?, pacedUploadUntil: Date?, hasMoreReadyWork: Bool
    ) {
        let saved = try control()
        let instant = monotonicNow()
        let rateLimitedUntil = now.flatMap { wallDeadline(rateLimitDeadline(at: instant), at: instant, now: $0) }
        let requestUntil = now.flatMap { wallDeadline(requestDeadline(at: instant), at: instant, now: $0) }
        var pacedUploadUntil: Date?
        var hasMoreReadyWork = false
        var pendingUpload = 0
        var awaitingMac = 0
        var needsAttention = 0
        var lastCommittedAt = saved?.lastCommittedAt
        for id in try entryIDs() {
            let pending = try entry(id)
            if let committedAt = pending.committedAt {
                lastCommittedAt = max(lastCommittedAt ?? committedAt, committedAt)
            } else if pending.attention != nil {
                needsAttention += 1
            } else if pending.accepted {
                awaitingMac += 1
            } else {
                pendingUpload += 1
            }
            guard let now, pending.checkpoint == nil else { continue }
            if pending.verifiedReceipt != nil {
                hasMoreReadyWork = true
                continue
            }
            guard pending.nextAttemptAt <= now,
                  pending.attention == nil || pending.attention == .quarantined else { continue }
            if let requestUntil {
                pacedUploadUntil = requestUntil
            } else if rateLimitedUntil == nil {
                hasMoreReadyWork = true
            }
        }
        let snapshot = PhoneOutboxSnapshot(pendingUpload: pendingUpload, awaitingMac: awaitingMac,
                                           needsAttention: needsAttention, lastCommittedAt: lastCommittedAt,
                                           committedCount: saved?.familyReceipts?.count ?? 0, lastSyncedAt: saved?.lastSyncedAt,
                                           settledBatchIDs: completedBatchIDs)
        return (snapshot, rateLimitedUntil, pacedUploadUntil, hasMoreReadyWork)
    }

    /// The explicit user action starts a new renewal allowance for exhausted batches.
    /// The total number of envelopes ever created remains persisted.
    public func retryAttention() throws {
        try requireIdle()
        _ = try requireActive()
        try files.discardInterruptedWrites()
        for id in try entryIDs() {
            var pending = try entry(id)
            guard let reason = pending.attention else { continue }
            if reason == .renewalLimit { pending.retryWindowBase = pending.createdEnvelopes }
            pending.attention = nil
            pending.nextAttemptAt = .distantPast
            try writeEntry(pending)
        }
    }

    public func synchronize(
        shouldContinue: @Sendable () -> Bool = { true }, now: Date = Date()
    ) async throws -> PhoneOutboxSnapshot {
        try await synchronizePass(shouldContinue: shouldContinue, now: now).snapshot
    }

    /// A bounded, serial pass. A received 429 still throws transportUnavailable;
    /// subsequent passes return its global deadline without making HTTP requests.
    /// onStep runs synchronously after durable state changes, without actor suspension.
    public func synchronizePass(
        maxRequests: Int = 8, balanceUploads: Bool = false,
        shouldContinue: @Sendable () -> Bool = { true }, now: Date = Date(),
        onActivity: (@Sendable (PhoneOutboxActivity) -> Void)? = nil,
        onStep: (@Sendable (PhoneOutboxStep) -> Void)? = nil
    ) async throws -> PhoneOutboxPassResult {
        try requireIdle()
        guard !checkingResults else { throw PhoneOutboxError.busy }
        var saved = try requireActive()
        useRequestQuota(for: saved.pairing)
        syncing = true
        defer { syncing = false }
        guard shouldContinue() else {
            return try passResult(requestsSent: 0, uploadsSent: 0, a2ConfirmedCount: 0, now: now)
        }
        try files.discardInterruptedWrites()
        let start = monotonicNow()
        func currentTime() -> Date {
            now.addingTimeInterval(Self.seconds(start.duration(to: monotonicNow())))
        }
        var requestCount = 0
        var uploadCount = 0
        var confirmedCount = 0
        var ready = try entryIDs().compactMap { id -> (id: String, local: Int, next: Date, sequence: UInt64, upload: Bool)? in
            let pending = try entry(id)
            guard pending.checkpoint == nil else { return nil }
            if pending.verifiedReceipt != nil {
                let order = id == saved.familyReceipts?.lastBatchID ? 0 : pending.sequence ?? 0
                return (id, 0, .distantPast, order, false)
            }
            return pending.attention == nil || pending.attention == .quarantined
                ? (id, 1, pending.nextAttemptAt, pending.sequence ?? 0, !pending.accepted) : nil
        }.sorted { ($0.local, $0.next, $0.sequence, $0.id) < ($1.local, $1.next, $1.sequence, $1.id) }
        if balanceUploads {
            // Only interleave due HTTP work. Keep verified local receipts first and future retries last.
            let cutoff = currentTime()
            let due = ready.drop(while: { $0.local == 0 }).prefix(while: { $0.next <= cutoff })
            var uploads = due.lazy.filter { $0.upload }.makeIterator()
            var polls = due.lazy.filter { !$0.upload }.makeIterator()
            var index = due.startIndex
            while index < due.endIndex {
                if let upload = uploads.next() { ready[index] = upload; index += 1 }
                if let poll = polls.next() { ready[index] = poll; index += 1 }
            }
        }
        for item in ready {
            try Task.checkCancellation()
            guard shouldContinue() else { break }
            var pending = try entry(item.id)
            if pending.verifiedReceipt != nil {
                if try finishAcknowledged(pending, control: &saved, now: now, shouldContinue: shouldContinue) {
                    confirmedCount += 1
                    onActivity?(.confirmedA2)
                    try notifyStep(.settledLocalReceipt, batchID: item.id, onStep: onStep, shouldContinue: shouldContinue)
                }
                continue
            }
            let requestTime = currentTime()
            guard pending.nextAttemptAt <= requestTime, requestCount < max(1, maxRequests) else { break }
            // Local verified receipts sort first and settle even during a global wait.
            guard rateLimitDeadline(at: monotonicNow()) == nil else { break }
            guard requestDeadline(at: monotonicNow()) == nil else { break }
            let uploading = !pending.accepted

            let request = try makeRequest(for: pending, pairing: saved.pairing, now: requestTime)
            guard shouldContinue() else { break }
            requestCount += 1
            recentRequestTimes.append(monotonicNow())
            if uploading {
                uploadCount += 1
            }
            onActivity?(.request(uploading: uploading))
            let response: PhoneHTTPResult
            do {
                response = try await send(request)
            } catch {
                try Task.checkCancellation()
                guard shouldContinue() else { break }
                if (error as? PhoneOutboxError) == .invalidRelayResponse {
                    pending.attention = .invalidReply
                    try writeEntry(pending)
                    throw PhoneOutboxError.invalidRelayResponse
                }
                try postpone(&pending, now: requestTime)
                throw PhoneOutboxError.transportUnavailable
            }
            if response.status == 429 {
                // Keep the global wait even if cancellation won the response race.
                let delay = rateLimitDelay(retryAfter: response.retryAfter, failures: pending.transientFailures)
                registerRateLimit(response.retryAfter, failures: pending.transientFailures)
                try Task.checkCancellation()
                try postpone(&pending, now: currentTime(), delay: delay)
                throw PhoneOutboxError.transportUnavailable
            }
            try Task.checkCancellation()
            guard shouldContinue() else { break }
            let outcome = try apply(response, to: &pending, control: &saved, now: requestTime,
                                    shouldContinue: shouldContinue)
            if let outcome {
                if outcome == .uploadedA1 { onActivity?(.acceptedA1) }
                if outcome == .confirmedA2 {
                    confirmedCount += 1
                    onActivity?(.confirmedA2)
                }
                try notifyStep(outcome, batchID: pending.id, onStep: onStep, shouldContinue: shouldContinue)
            }
            if saved.pairing.family != nil, [200, 202].contains(response.status), shouldContinue() {
                saved.lastSyncedAt = requestTime
                try writeControl(saved)
            }
        }
        return try passResult(requestsSent: requestCount, uploadsSent: uploadCount,
                              a2ConfirmedCount: confirmedCount, now: currentTime())
    }

    public func rateLimitDeadline(now: Date = Date()) -> Date? {
        let instant = monotonicNow()
        return wallDeadline(rateLimitDeadline(at: instant), at: instant, now: now)
    }

    public func pacingDeadline(now: Date = Date()) -> Date? {
        let instant = monotonicNow()
        return wallDeadline(requestDeadline(at: instant), at: instant, now: now)
    }

    private func registerRateLimit(_ retryAfter: TimeInterval?, failures: Int) {
        let until = monotonicNow().advanced(by: .seconds(rateLimitDelay(retryAfter: retryAfter, failures: failures)))
        globalRateLimitUntil = max(globalRateLimitUntil ?? until, until)
    }

    private func rateLimitDeadline(at instant: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        if let until = globalRateLimitUntil, instant >= until { globalRateLimitUntil = nil }
        return globalRateLimitUntil
    }

    private func wallDeadline(
        _ deadline: ContinuousClock.Instant?, at instant: ContinuousClock.Instant, now: Date
    ) -> Date? {
        deadline.map { now.addingTimeInterval(Self.seconds(instant.duration(to: $0))) }
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        let value = duration.components
        return Double(value.seconds) + Double(value.attoseconds) / 1e18
    }

    private func rateLimitDelay(retryAfter: TimeInterval?, failures: Int) -> TimeInterval {
        if let retryAfter, retryAfter.isFinite, retryAfter > 0 {
            // Cap server delays at one day to bound duration/date arithmetic.
            return min(86_400, retryAfter)
        }
        return min(300, TimeInterval(5 * (1 << failures)))
    }

    private func useRequestQuota(for pairing: PhonePairing) {
        if let quotaDeviceID, quotaDeviceID != pairing.deviceID {
            recentRequestTimes.removeAll()
            globalRateLimitUntil = nil
        }
        quotaDeviceID = pairing.deviceID
    }

    private func requestDeadline(at instant: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        recentRequestTimes.removeAll { $0.duration(to: instant) >= .seconds(Self.uploadRateWindow) }
        guard recentRequestTimes.count >= Self.uploadLimitPerMinute, let oldest = recentRequestTimes.first else { return nil }
        return oldest.advanced(by: .seconds(Self.uploadRateWindow))
    }

    private func passResult(
        requestsSent: Int, uploadsSent: Int, a2ConfirmedCount: Int, now: Date
    ) throws -> PhoneOutboxPassResult {
        let state = try queueState(now: now)
        return PhoneOutboxPassResult(snapshot: state.snapshot, requestsSent: requestsSent, uploadsSent: uploadsSent,
                                     a2ConfirmedCount: a2ConfirmedCount, rateLimitedUntil: state.rateLimitedUntil,
                                     pacedUploadUntil: state.pacedUploadUntil, hasMoreReadyWork: state.hasMoreReadyWork)
    }

    private func notifyStep(
        _ outcome: PhoneOutboxStepOutcome, batchID: String,
        onStep: (@Sendable (PhoneOutboxStep) -> Void)?, shouldContinue: @Sendable () -> Bool
    ) throws {
        let completedA2 = outcome == .confirmedA2 || outcome == .settledLocalReceipt
        guard let onStep, completedA2 || shouldContinue() else { return }
        let step = PhoneOutboxStep(snapshot: try snapshot(), outcome: outcome, batchID: batchID)
        if completedA2 || shouldContinue() { onStep(step) }
    }

    private func apply(
        _ response: PhoneHTTPResult, to pending: inout Entry, control saved: inout Control,
        now: Date, shouldContinue: @Sendable () -> Bool
    ) throws -> PhoneOutboxStepOutcome? {
        let uploading = !pending.accepted
        if response.status == 200 || response.status == 202 {
            let status: PhoneRelayStatus
            do {
                status = try PhoneRelayStatus.decode(response, envelopeID: pending.envelopeID,
                                                     envelope: pending.envelope, polling: pending.accepted,
                                                     resultEnabled: saved.pairing.resultsEnabled)
                if case .committed(let receipt) = status {
                    try verifyReceipt(receipt, entry: pending, pairing: saved.pairing)
                }
            } catch {
                guard shouldContinue() else { return nil }
                pending.attention = .invalidReply
                try writeEntry(pending)
                throw PhoneOutboxError.invalidRelayResponse
            }
            guard shouldContinue() else { return nil }
            pending.accepted = true
            pending.missingSince = nil
            pending.transientFailures = 0
            pending.nextAttemptAt = now.addingTimeInterval(Self.pollInterval)
            switch status {
            case .accepted:
                pending.attention = nil
                try writeEntry(pending)
                return uploading ? .uploadedA1 : .polledAwaitingMac
            case .quarantined:
                pending.attention = .quarantined
                try writeEntry(pending)
                return .quarantined
            case .committed(let receipt):
                pending.verifiedReceipt = receipt
                pending.committedAt = now
                try writeEntry(pending)
                let finished = try finishAcknowledged(pending, control: &saved, now: now, shouldContinue: shouldContinue)
                return finished ? .confirmedA2 : nil
            }
        }

        if [404, 410].contains(response.status), PhoneRelayStatus.isRelayRejection(response.body) {
            let elapsedMissing = pending.missingSince.map { now.timeIntervalSince($0) } ?? 0
            if response.status == 410 || elapsedMissing >= Self.missingInterval {
                return try renew(&pending, pairing: saved.pairing, now: now, shouldContinue: shouldContinue)
            } else {
                pending.missingSince = pending.missingSince ?? now
                pending.nextAttemptAt = now.addingTimeInterval(Self.pollInterval)
                try writeEntry(pending)
                return .deferredMissing
            }
        }

        if [408, 507].contains(response.status) || (500...599).contains(response.status) {
            try postpone(&pending, now: now, retryAfter: response.retryAfter)
            throw PhoneOutboxError.transportUnavailable
        }
        if response.status == 401, saved.pairing.family != nil, saved.lastSyncedAt == nil {
            // The owner may have started the phone before Mac's registration settled.
            // Keep the batch eligible for a backed-off retry until the first receipt.
            try postpone(&pending, now: now, retryAfter: response.retryAfter)
            throw PhoneOutboxError.relayRejected
        }
        let denied = response.status == 401 && saved.pairing.resultKeys != nil
        if denied {
            // Hide results as soon as revocation/authorization denial is known.
            try denyResults(for: saved.pairing, now: now)
        }
        pending.attention = .rejected
        try writeEntry(pending)
        throw PhoneOutboxError.relayRejected
    }

    private func renew(
        _ pending: inout Entry, pairing: PhonePairing, now: Date, shouldContinue: @Sendable () -> Bool
    ) throws -> PhoneOutboxStepOutcome? {
        guard pending.createdEnvelopes - pending.retryWindowBase < 3, pending.createdEnvelopes < Int.max else {
            pending.attention = .renewalLimit
            try writeEntry(pending)
            return .renewalLimitReached
        }
        let body = try CanonicalJSON.object(pending.batch, limit: Self.plaintextLimit)
        try replaceEnvelope(&pending, body: body, pairing: pairing, now: now)
        guard shouldContinue() else { return nil }
        try writeEntry(pending)
        return .renewed
    }

    private func replaceEnvelope(_ pending: inout Entry, body: [String: Any], pairing: PhonePairing, now: Date) throws {
        let (id, envelope) = try makeEnvelope(body, pairing: pairing)
        pending.envelopeID = id
        pending.envelope = envelope
        pending.createdEnvelopes += 1
        pending.accepted = false
        pending.attention = nil
        pending.missingSince = nil
        pending.transientFailures = 0
        pending.nextAttemptAt = now
    }

    private func postpone(
        _ pending: inout Entry, now: Date, retryAfter: TimeInterval? = nil, delay: TimeInterval? = nil
    ) throws {
        pending.transientFailures = min(8, pending.transientFailures + 1)
        let backoff = min(300, TimeInterval(5 * (1 << (pending.transientFailures - 1))))
        let serverDelay = retryAfter.flatMap { $0.isFinite ? min(300, $0) : nil } ?? 0
        pending.nextAttemptAt = now.addingTimeInterval(delay ?? max(backoff, serverDelay))
        try writeEntry(pending)
    }

    @discardableResult
    private func finishAcknowledged(
        _ pending: Entry, control saved: inout Control, now: Date,
        shouldContinue: @Sendable () -> Bool = { true }
    ) throws -> Bool {
        guard shouldContinue(), pending.checkpoint == nil,
              let receipt = pending.verifiedReceipt, let at = pending.committedAt else { return false }
        let fields = try verifyReceipt(receipt, entry: pending, pairing: saved.pairing)
        if saved.pairing.resultKeys != nil {
            guard let commitID = fields["commit_id"], let hash = fields["envelope_sha256"] else {
                throw PhoneOutboxError.invalidRelayResponse
            }
            try results.record(RelayResultBinding(warehouseID: saved.pairing.warehouseID,
                                                  deviceID: saved.pairing.deviceID, epoch: saved.pairing.epoch,
                                                  envelopeID: pending.envelopeID, batchID: pending.id,
                                                  commitID: commitID, envelopeSHA256: hash),
                               confirmedAt: at, for: saved.pairing, now: max(now, at))
        }
        guard shouldContinue() else { return false }
        if saved.pairing.family != nil {
            try countFamilyReceipt(pending, at: at, control: &saved)
        } else if saved.lastCommittedAt.map({ $0 < at }) ?? true {
            saved.lastCommittedAt = at
            try writeControl(saved)
        }
        guard shouldContinue() else { return false }
        completedBatchIDs.insert(pending.id)
        try files.remove(Self.fileName(pending.id))
        return true
    }

    private func countFamilyReceipt(_ pending: Entry, at: Date, control saved: inout Control) throws {
        if let previous = saved.familyReceipts {
            guard previous.lastBatchID != pending.id else { return }
            guard RelayEnvelope.validUUID(previous.lastBatchID) else { throw PhoneOutboxError.storageUnavailable }
            // A prior pass may have persisted the count but stopped before deleting
            // that entry. Finish it before replacing the idempotency marker.
            if try entryIDs().contains(previous.lastBatchID) {
                let counted = try entry(previous.lastBatchID)
                guard let receipt = counted.verifiedReceipt, counted.checkpoint == nil else {
                    throw PhoneOutboxError.storageUnavailable
                }
                try verifyReceipt(receipt, entry: counted, pairing: saved.pairing)
                completedBatchIDs.insert(counted.id)
                try files.remove(Self.fileName(counted.id))
            }
        }
        let count = saved.familyReceipts?.count ?? 0
        guard count < UInt64.max else { throw PhoneOutboxError.storageUnavailable }
        saved.familyReceipts = FamilyReceipts(count: count + 1, lastBatchID: pending.id)
        saved.lastCommittedAt = max(saved.lastCommittedAt ?? at, at)
        try writeControl(saved)
    }

    @discardableResult
    private func verifyReceipt(_ receipt: Data, entry: Entry, pairing: PhonePairing) throws -> [String: String] {
        let crypto = try pairing.cryptoPairing()
        try verifyEnvelopeBinding(entry, pairing: crypto)
        return try RelayEnvelope.verifyReceipt(receipt, envelope: entry.envelope, pairing: crypto)
    }

    private func verifyEnvelopeBinding(_ entry: Entry, pairing: RelayPairing) throws {
        let object = try RelayEnvelope.verify(entry.envelope, pairing: pairing)
        guard let header = object["header"] as? [String: String],
              header["envelope_id"] == entry.envelopeID, header["batch_id"] == entry.id else {
            throw PhoneOutboxError.storageUnavailable
        }
    }

    /// Checks the exact payload and identity wrapper used by enqueue without touching keys or disk.
    public static func validateBatchPayload(_ data: Data, pairing: PhonePairing) throws {
        _ = try canonicalBatch(data, pairing: pairing)
    }

    private static func canonicalBatch(_ data: Data, pairing: PhonePairing) throws -> (Data, [String: Any], String) {
        guard data.count <= Self.envelopeLimit else { throw PhoneOutboxError.batchTooLarge }
        let raw: Data
        do {
            raw = try CanonicalJSON.normalize(data)
        } catch {
            throw PhoneOutboxError.invalidBatch
        }
        guard raw.count <= Self.plaintextLimit else { throw PhoneOutboxError.batchTooLarge }
        guard let body = try? CanonicalJSON.object(raw, limit: Self.plaintextLimit),
              body["device_id"] as? String == pairing.deviceID,
              let id = body["batch_id"] as? String, RelayEnvelope.validUUID(id) else {
            throw PhoneOutboxError.invalidBatch
        }
        let plaintext = try CanonicalJSON.encode([
            "warehouse_id": pairing.warehouseID, "device_id": pairing.deviceID, "pairing_epoch": pairing.epoch,
            "batch_id": id, "batch": body
        ])
        guard plaintext.count <= Self.plaintextLimit else { throw PhoneOutboxError.batchTooLarge }
        return (raw, body, id)
    }

    private func makeEnvelope(_ batch: [String: Any], pairing: PhonePairing) throws -> (String, Data) {
        let key = try signingKey(for: pairing)
        let envelopeID = UUID().uuidString.lowercased()
        let envelope: Data
        do {
            envelope = try RelayEnvelope.seal(batch: batch, pairing: pairing.cryptoPairing(),
                                              signingKey: key, envelopeID: envelopeID)
        } catch {
            throw PhoneOutboxError.invalidBatch
        }
        guard envelope.count <= Self.envelopeLimit else { throw PhoneOutboxError.batchTooLarge }
        return (envelopeID, envelope)
    }

    private func makeRequest(for pending: Entry, pairing: PhonePairing, now: Date) throws -> URLRequest {
        _ = try signingKey(for: pairing)
        if !pending.accepted { try verifyEnvelopeBinding(pending, pairing: pairing.cryptoPairing()) }
        return try PhoneRelayHTTP.request(pairing: pairing, uploadKey: loadUploadKey(for: pairing),
                                          envelopeID: pending.envelopeID,
                                          envelope: pending.accepted ? nil : pending.envelope, now: now)
    }

    private func signingKey(for pairing: PhonePairing) throws -> Curve25519.Signing.PrivateKey {
        do {
            let raw = try keys.load(warehouseID: pairing.warehouseID, purpose: .deviceSignature,
                                    keyID: pairing.deviceSigningKeyID)
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: raw)
            guard key.publicKey.rawRepresentation == pairing.devicePublic else {
                throw PhoneOutboxError.credentialUnavailable
            }
            return key
        } catch {
            throw PhoneOutboxError.credentialUnavailable
        }
    }

    private func loadUploadKey(for pairing: PhonePairing) throws -> Data {
        do {
            let key = try keys.load(warehouseID: pairing.warehouseID, purpose: .upload, keyID: pairing.uploadKeyID)
            guard key.count == 32 else { throw PhoneOutboxError.credentialUnavailable }
            return key
        } catch {
            throw PhoneOutboxError.credentialUnavailable
        }
    }

    private func resultRecipientKey(
        for pairing: PhonePairing, resultKeys: PhoneResultKeys
    ) throws -> Curve25519.KeyAgreement.PrivateKey {
        do {
            let raw = try keys.load(warehouseID: pairing.warehouseID, purpose: .resultRecipient,
                                    keyID: resultKeys.recipientKeyID)
            let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw)
            guard key.publicKey.rawRepresentation == resultKeys.recipientPublic else {
                throw PhoneOutboxError.credentialUnavailable
            }
            return key
        } catch {
            throw PhoneOutboxError.credentialUnavailable
        }
    }

    private func denyResults(for pairing: PhonePairing, now: Date) throws {
        resultAuthorizationDenied = true
        resultGeneration = UUID()
        try results.markDenied(for: pairing)
        try results.clearCache(for: pairing, now: now)
    }

    /// Reap expired protected ciphertext and report the next local cache deadline.
    public func pruneResultCache(for owner: PhonePairing, now: Date = Date()) throws -> Date? {
        try Task.checkCancellation()
        guard !erasing, owner.resultKeys != nil,
              try activePairing()?.hasSameOwner(as: owner) == true else { return nil }
        let cache = try results.load(for: owner, now: now).cache
        return cache.map { min($0.expiresAt, $0.anchor.validUntil) }
    }

    /// Without an explicit refresh this only reads the current protected local state.
    public func processingResults(
        refresh: Bool = false, now: @Sendable () -> Date = { Date() },
        shouldContinue: @Sendable () -> Bool = { true }
    ) async throws -> PhoneResultSnapshot? {
        try Task.checkCancellation()
        guard let pairing = try activePairing(), let keys = pairing.resultKeys else { return nil }
        if try resultsDenied(for: pairing) {
            return PhoneResultSnapshot(availability: .authorizationDenied, latest: nil,
                                       expiresAt: nil, waitingForMoreRecent: false)
        }
        let state = try results.load(for: pairing, now: now())
        guard refresh else { return try resultSnapshot(state, pairing: pairing, keys: keys, now: now()) }
        guard !checkingResults, !syncing, !erasing else { throw PhoneOutboxError.busy }
        checkingResults = true
        defer { checkingResults = false }
        useRequestQuota(for: pairing)

        let generation = resultGeneration
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(30)
        var unavailable = false
        _ = try resultRecipientKey(for: pairing, resultKeys: keys)
        for anchor in state.anchors where anchor.order >= state.displayedOrder && anchor.isCurrent(at: now()) {
            try Task.checkCancellation()
            guard shouldContinue(), rateLimitDeadline(at: monotonicNow()) == nil,
                  requestDeadline(at: monotonicNow()) == nil else { unavailable = true; break }
            guard clock.now < deadline else {
                unavailable = true
                break
            }
            guard resultGeneration == generation, try activePairing() == pairing else { return nil }
            let request = try PhoneRelayHTTP.request(pairing: pairing, uploadKey: loadUploadKey(for: pairing),
                                                    envelopeID: anchor.binding.envelopeID, envelope: nil,
                                                    now: now(), readResult: true)
            let response: PhoneHTTPResult
            do {
                guard shouldContinue() else { unavailable = true; break }
                recentRequestTimes.append(monotonicNow())
                response = try await sendResult(request)
            } catch {
                try Task.checkCancellation()
                unavailable = true
                break
            }
            if response.status == 429 {
                registerRateLimit(response.retryAfter, failures: 0)
                unavailable = true
                break
            }
            try Task.checkCancellation()
            guard shouldContinue() else { unavailable = true; break }
            guard resultGeneration == generation, try activePairing() == pairing else { return nil }
            if response.status == 401 {
                try denyResults(for: pairing, now: now())
                return PhoneResultSnapshot(availability: .authorizationDenied, latest: nil,
                                           expiresAt: nil, waitingForMoreRecent: false)
            }
            if response.status == 404, PhoneRelayStatus.isRelayRejection(response.body) { continue }
            guard response.status == 200 else {
                unavailable = true
                break
            }

            let instant = now()
            var current = try results.load(for: pairing, now: instant)
            guard anchor.isCurrent(at: instant), current.anchors.contains(anchor),
                  anchor.order >= current.displayedOrder else { continue }
            do {
                let verified = try RelayResultEnvelope.open(response.body, pairing: pairing.resultPairing(keys),
                                                            key: resultRecipientKey(for: pairing, resultKeys: keys),
                                                            binding: anchor.binding, now: instant)
                if let cache = current.cache, anchor.order == current.displayedOrder {
                    guard cache.anchor == anchor, cache.bytes == response.body else {
                        unavailable = true
                        break
                    }
                    break
                }
                current.displayedOrder = anchor.order
                current.displayedCommitID = anchor.binding.commitID
                current.cache = PhoneResultStore.Cache(anchor: anchor, bytes: response.body, expiresAt: verified.expiresAt)
                try results.save(current, for: pairing)
                break
            } catch {
                // A malformed response never replaces a verified result or advances its order.
                unavailable = true
                break
            }
        }
        try Task.checkCancellation()
        guard resultGeneration == generation, try activePairing() == pairing else { return nil }
        let current = try results.load(for: pairing, now: now())
        return try resultSnapshot(current, pairing: pairing, keys: keys, now: now(), unavailable: unavailable)
    }

    private func resultsDenied(for pairing: PhonePairing) throws -> Bool {
        if resultAuthorizationDenied { return true }
        return try results.isDenied(for: pairing)
    }

    private func resultSnapshot(
        _ state: PhoneResultStore.State, pairing: PhonePairing, keys: PhoneResultKeys,
        now: Date, unavailable: Bool = false
    ) throws -> PhoneResultSnapshot {
        if try resultsDenied(for: pairing) {
            return PhoneResultSnapshot(availability: .authorizationDenied, latest: nil,
                                       expiresAt: nil, waitingForMoreRecent: false)
        }
        var verified: VerifiedRelayResult?
        if let cache = state.cache, cache.anchor.confirmedAt <= now, now < cache.expiresAt {
            let candidate = try RelayResultEnvelope.open(cache.bytes, pairing: pairing.resultPairing(keys),
                                                         key: resultRecipientKey(for: pairing, resultKeys: keys),
                                                         binding: cache.anchor.binding, now: now)
            guard candidate.expiresAt == cache.expiresAt else { throw PhoneOutboxError.storageUnavailable }
            verified = candidate
        }
        let waiting = state.anchors.contains { $0.order > state.displayedOrder && $0.isCurrent(at: now) }
        let availability: PhoneResultSnapshot.Availability
        if unavailable { availability = .unavailable }
        else if verified != nil { availability = .ready }
        else { availability = waiting ? .waiting : .noResult }
        let displayUntil = verified.flatMap { result in state.cache.map { min(result.expiresAt, $0.anchor.validUntil) } }
        return PhoneResultSnapshot(availability: availability, latest: verified?.body, expiresAt: displayUntil,
                                   waitingForMoreRecent: waiting)
    }

    #if DEBUG
    /// Evidence for the isolated XCTest runner. The selected plaintext is
    /// re-opened from the real cache before its binding or digest is reported.
    public func resultAcceptanceEvidence(for body: RelayResultBody?, now: Date = Date()) throws -> Data? {
        guard let pairing = try activePairing(), let resultKeys = pairing.resultKeys,
              try !resultsDenied(for: pairing) else { return nil }
        let state = try results.load(for: pairing, now: now)
        func link(_ anchor: PhoneResultStore.Anchor) -> [String: Any] {
            [
                "commit_sha256": PhoneRelayHTTP.digest(Data(anchor.binding.commitID.utf8)),
                "envelope_id_sha256": PhoneRelayHTTP.digest(Data(anchor.binding.envelopeID.utf8)),
                "envelope_sha256": anchor.binding.envelopeSHA256,
                "order": anchor.order
            ]
        }
        let anchors = state.anchors.filter { $0.isCurrent(at: now) }.sorted { $0.order < $1.order }
        var evidence: [String: Any] = ["anchors": anchors.map(link)]
        if let body {
            let cached = try resultSnapshot(state, pairing: pairing, keys: resultKeys, now: now).latest
            guard cached == body, let cache = state.cache, anchors.contains(cache.anchor) else { return nil }
            var proof = link(cache.anchor)
            proof["ciphertext_sha256"] = PhoneRelayHTTP.digest(cache.bytes)
            proof["completed_at"] = body.completedAt
            proof["daily_metrics"] = body.dailyMetrics.map { day -> [String: Any] in
                ["date": day.date, "steps_x100": day.stepsX100 as Any? ?? NSNull(),
                 "sleep_centi_hours": day.sleepCentiHours as Any? ?? NSNull()]
            }
            evidence["proof"] = proof
        } else if state.cache != nil {
            return nil
        }
        return try CanonicalJSON.encode(evidence)
    }
    #endif

    private func deleteKey(_ purpose: RelayKeyPurpose, pairing: PhonePairing, keyID: String) throws {
        do {
            try keys.delete(warehouseID: pairing.warehouseID, purpose: purpose, keyID: keyID)
        } catch {
            throw PhoneOutboxError.credentialUnavailable
        }
    }

    private func requireIdle() throws {
        guard !syncing, !erasing else { throw PhoneOutboxError.busy }
    }

    private func requireActive() throws -> Control {
        guard let saved = try control() else { throw PhoneOutboxError.pairingRequired }
        guard saved.phase != .deleting && saved.phase != .disconnecting else { throw PhoneOutboxError.removalPending }
        guard saved.phase == .active else { throw PhoneOutboxError.pairingRequired }
        return saved
    }

    private static func readControl(_ files: PhoneFiles, allowLoopbackHTTP: Bool) throws -> Control? {
        guard let data = try files.read(controlName, limit: controlLimit) else { return nil }
        do {
            let saved = try PropertyListDecoder().decode(Control.self, from: data)
            try saved.pairing.validate(allowLoopbackHTTP: allowLoopbackHTTP)
            return saved
        } catch {
            throw PhoneOutboxError.storageUnavailable
        }
    }

    private func control() throws -> Control? {
        let saved = try Self.readControl(files, allowLoopbackHTTP: allowLoopbackHTTP)
        if saved == nil, try !entryIDs().isEmpty { throw PhoneOutboxError.storageUnavailable }
        return saved
    }

    private func writeControl(_ saved: Control) throws {
        var saved = saved
        // Enqueue can advance this counter while a sync awaits its response.
        if let current = try Self.readControl(files, allowLoopbackHTTP: allowLoopbackHTTP)?.nextSequence {
            saved.nextSequence = max(saved.nextSequence ?? 1, current)
        }
        let data = try encode(saved, limit: Self.controlLimit)
        try ensureSpace(for: data.count)
        try files.write(data, to: Self.controlName)
    }

    private static func fileName(_ id: String) -> String { id + ".plist" }

    private func entryIDs() throws -> [String] {
        try files.names().compactMap { name in
            if name == Self.controlName || PhoneFiles.isStage(name) { return nil }
            guard name.hasSuffix(".plist"), RelayEnvelope.validUUID(String(name.dropLast(6))) else {
                throw PhoneOutboxError.storageUnavailable
            }
            return String(name.dropLast(6))
        }.sorted()
    }

    private func entry(_ id: String) throws -> Entry {
        guard RelayEnvelope.validUUID(id),
              let data = try files.read(Self.fileName(id), limit: Self.entryLimit),
              let pending = try? PropertyListDecoder().decode(Entry.self, from: data), pending.id == id,
              RelayEnvelope.validUUID(pending.envelopeID),
              pending.createdEnvelopes > 0, (0...pending.createdEnvelopes).contains(pending.retryWindowBase),
              (0...8).contains(pending.transientFailures),
              (pending.verifiedReceipt == nil) == (pending.committedAt == nil) else {
            throw PhoneOutboxError.storageUnavailable
        }
        return pending
    }

    private func writeEntry(_ pending: Entry) throws {
        let data = try encode(pending, limit: Self.entryLimit)
        try ensureSpace(for: data.count)
        try files.write(data, to: Self.fileName(pending.id))
    }

    private func encode<T: Encodable>(_ value: T, limit: Int) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(value), data.count <= limit else {
            throw PhoneOutboxError.storageUnavailable
        }
        return data
    }

    private func ensureSpace(for extra: Int, reserve: Int = 0) throws {
        let used = try files.names().reduce(0) { sum, name in try sum + files.size(of: name) }
        guard used <= bytesLimit - extra - reserve else { throw PhoneOutboxError.capacity }
    }
}

extension PhoneOutbox {
    public func dailyOffer(_ text: String) throws -> DailyScope {
        try DailyOffer(text,pairing:requireActive().pairing,now:Date()).scope
    }

    public func acceptDailyOffer(_ text: String, scope: DailyScope) throws -> DailyConfirmation {
        let p = try requireActive().pairing
        let now = Date()
        return try daily.accept(DailyOffer(text,pairing:p,now:now),scope:scope,pairing:p,device:signingKey(for:p),now:now)
    }

    public func dailyEnrollment() throws -> DailyEnrollment? {
        guard let p = try activePairing(), p.family != nil, let state = try daily.load(p) else { return nil }
        if state.status == "denied" { return .denied }
        if state.policy != 0 { return .received(state.scope) }
        if p.family?.protocolVersion != nil,
           try daily.files.read("family-consumed", limit: 64) == Data(PhoneRelayHTTP.digest(Data(state.confirmation.json.utf8)).utf8) {
            return .pendingFamily(state.scope)
        }
        return .pending(state.confirmation)
    }

    public func removeDailyAccess() throws {
        dailyRequest = nil
        try daily.remove(requireActive().pairing)
    }

    public func dailyCached(date: String, groups: Set<String>, hideScores: Bool) throws -> DailySnapshot {
        guard let p = try activePairing(), p.family != nil else { return DailySnapshot("unavailable") }
        return try daily.snapshot(p,date:date,groups:groups,hide:hideScores,now:Date()).0
    }

    public func refreshDaily(date: String, groups: Set<String>, hideScores: Bool) async throws -> DailySnapshot {
        guard let p = try activePairing(), p.family != nil, var state = try daily.load(p) else {
            return DailySnapshot("unavailable")
        }
        func cached() throws -> DailySnapshot { try dailyCached(date:date,groups:groups,hideScores:hideScores) }
        guard !syncing, !erasing else { return try cached() }
        if dailyRequest != nil && dailyDate == date { return try cached() }
        let token = UUID()
        dailyRequest = token
        dailyDate = date
        defer { if dailyRequest == token { dailyRequest = nil } }
        useRequestQuota(for:p)
        var slot = "current"
        // One bounded retry of current if a publication landed between the two reads.
        for _ in 0..<4 {
            try Task.checkCancellation()
            guard !syncing, rateLimitDeadline(at:monotonicNow()) == nil,
                  requestDeadline(at:monotonicNow()) == nil else { return try cached() }
            let request = try PhoneRelayHTTP.request(pairing:p,uploadKey:loadUploadKey(for:p),
                envelopeID:p.deviceID,envelope:nil,now:Date(),dailySlot:slot)
            recentRequestTimes.append(monotonicNow())
            let response: PhoneHTTPResult
            do {
                response = try await sendDaily(request,slot == "current" ? DailyEnvelope.currentLimit : DailyEnvelope.historyLimit)
            } catch PhoneOutboxError.transportUnavailable {
                let value = try cached()
                return DailySnapshot("offline",value.projection,until:value.expiresAt)
            }
            try Task.checkCancellation()
            guard token == dailyRequest, try activePairing() == p, let latest = try daily.load(p),
                  latest.grant == state.grant else { return DailySnapshot("unavailable") }
            state = latest
            switch response.status {
            case 200:
                do { try daily.update(response.body,slot:slot,state:&state,p:p,now:Date()) }
                catch RelayError.invalidProtocol where slot == "history" {
                    slot = "current"
                    continue
                }
            case 204:
                if slot == "current" { state.clear("waiting") } else { state.history.blob = nil }
                try daily.save(state)
                return DailySnapshot(slot == "current" ? "waiting" : "empty")
            case 401, 403:
                state.clear(state.policy == 0 && response.status == 403 ? "waiting" : "denied")
                try daily.save(state)
                return DailySnapshot(state.status)
            case 404, 405:
                state.clear("unavailable")
                try daily.save(state)
                return DailySnapshot(state.status)
            case 429:
                registerRateLimit(response.retryAfter,failures:0)
                return try cached()
            case 500...599:
                let value = try cached()
                return DailySnapshot("offline",value.projection,until:value.expiresAt)
            default: throw PhoneOutboxError.invalidRelayResponse
            }
            let result = try daily.snapshot(p,date:date,groups:groups,hide:hideScores,now:Date())
            if !result.needsHistory { return result.0 }
            slot = "history"
        }
        return DailySnapshot("updating")
    }
}
