import Foundation
import Darwin
import CryptoKit
import HealthKit
import Security
import RelaySecurity
import RelayPhone

enum RelayDataMode: String, Codable, Equatable, Sendable {
    case synthetic, personal
}

enum HistoricalBackfillWindow: Int, CaseIterable, Identifiable, Sendable {
    case days30 = 30
    case days90 = 90
    case days120 = 120

    var id: Int { rawValue }
    var title: String { "近 \(rawValue) 天" + (self == .days120 ? "（推荐）" : "") }
    var subtitle: String {
        switch self {
        case .days30: "补齐近期健康记录"
        case .days90: "扩展到近三个月"
        case .days120: "完整覆盖长寿双窗"
        }
    }
}

enum HistoricalBackfillStartResult: Equatable, Sendable {
    case started(cutoff: Date)
    case resumedExisting(cutoff: Date)
    case alreadyCovered(cutoff: Date)

    var cutoff: Date {
        switch self {
        case .started(let cutoff), .resumedExisting(let cutoff), .alreadyCovered(let cutoff): cutoff
        }
    }
}

enum RelayModeError: LocalizedError {
    case otherModeHasData

    var errorDescription: String? {
        "另一中转模式仍有本机身份或未确认数据。请先在本机数据管理中清除原模式数据，再切换模式并使用独立 warehouse。"
    }
}

// Public, locally verified enrollment material. Neither relay nor an HTTP response supplies trust.
struct RelayMacOffer: Equatable {
    let origin: URL
    let warehouseID: String
    let epoch: String
    let recipientKeyID: String
    let receiptKeyID: String
    let recipientPublic: Data
    let receiptPublic: Data
    let resultSigningKeyID: String?
    let resultSigningPublic: Data?
    let fingerprint: String

    init(text: String) throws {
        let raw = Data(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        guard raw.count <= 8192 else { throw PhoneOutboxError.invalidBatch }
        let object = try CanonicalJSON.object(raw, limit: 8192)
        let common = Set(["protocol", "origin", "warehouse_id", "pairing_epoch", "recipient_key_id",
                          "receipt_key_id", "recipient_public", "receipt_public"])
        switch object["protocol"] as? String {
        case "oha-relay-pairing-v1" where Set(object.keys) == common:
            resultSigningKeyID = nil
            resultSigningPublic = nil
        case "oha-relay-pairing-v2" where Set(object.keys) == common.union(["result_signing_key_id", "result_signing_public"]):
            guard let id = object["result_signing_key_id"] as? String, RelayEnvelope.validUUID(id) else {
                throw PhoneOutboxError.invalidPairing
            }
            resultSigningKeyID = id
            resultSigningPublic = try RelayEnvelope.unbase64(object["result_signing_public"], length: 32)
        default:
            throw PhoneOutboxError.invalidPairing
        }
        guard
              let originText = object["origin"] as? String, let origin = URL(string: originText),
              let warehouse = object["warehouse_id"] as? String, let epoch = object["pairing_epoch"] as? String,
              let recipient = object["recipient_key_id"] as? String, let receipt = object["receipt_key_id"] as? String,
              [warehouse, epoch, recipient, receipt].allSatisfy(RelayEnvelope.validUUID) else {
            throw PhoneOutboxError.ownerMismatch
        }
        self.origin = try PhonePairing.normalizedOrigin(origin, allowLoopbackHTTP: false); warehouseID = warehouse; self.epoch = epoch
        recipientKeyID = recipient; receiptKeyID = receipt
        recipientPublic = try RelayEnvelope.unbase64(object["recipient_public"], length: 32)
        receiptPublic = try RelayEnvelope.unbase64(object["receipt_public"], length: 32)
        fingerprint = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
    }
    func matches(_ pairing: PhonePairing) -> Bool {
        origin == pairing.origin && warehouseID == pairing.warehouseID && epoch == pairing.epoch &&
        recipientKeyID == pairing.recipientKeyID && receiptKeyID == pairing.receiptKeyID &&
        recipientPublic == pairing.recipientPublic && receiptPublic == pairing.receiptPublic &&
        resultSigningKeyID == pairing.resultKeys?.signingKeyID && resultSigningPublic == pairing.resultKeys?.signingPublic
    }
}

actor RelayHealthOutbox: HealthBatchEnqueuing {
    let store: PhoneOutbox
    init(_ store: PhoneOutbox) { self.store = store }
    func enqueue(batch: IngestBatch, checkpoint: HealthStateCheckpoint, now: Date) async throws -> UUID {
        let id = try await store.enqueue(batch: JSONEncoder().encode(batch), checkpoint: JSONEncoder().encode(checkpoint), now: now)
        guard let uuid = UUID(uuidString: id) else { throw PhoneOutboxError.invalidBatch }
        return uuid
    }
    func checkpointedItemIDs() async throws -> [UUID] {
        try await store.checkpointedIDs().map {
            guard let id = UUID(uuidString: $0) else { throw PhoneOutboxError.invalidBatch }; return id
        }
    }
    func checkpoint(for id: UUID) async throws -> HealthStateCheckpoint? {
        guard let bytes = try await store.checkpoint(for: id.uuidString.lowercased()) else { return nil }
        return try JSONDecoder().decode(HealthStateCheckpoint.self, from: bytes)
    }
    func markCheckpointCommitted(_ id: UUID) async throws {
        try await store.markCheckpointCommitted(id.uuidString.lowercased())
    }
}

protocol RelayFamilyMailboxClient: Sendable {
    func submitMailboxResponse(pairing: PhonePairing, response: PhoneFamilyResponse, now: Date) async throws
    func pollMailboxActivation(pairing: PhonePairing, response: PhoneFamilyResponse, now: Date) async throws -> PhoneFamilyMailboxStatus
    func discardMailboxSubmission(for pairing: PhonePairing) async throws
}

extension PhoneFamilyMailboxClient: RelayFamilyMailboxClient {}

fileprivate struct RelayPersonalSyncMetadata: Codable, Sendable {
    let initialSyncCutoff: Date
    let backfillRemaining: Bool?
    let anchorResetPending: Bool?
    let explicitBackfillPending: Bool?
    let queriedGroups: [String]?
    let collectionFailure: RelayCollectionFailureSummary?
}

struct RelayPreparedStartup: Sendable {
    let operationID: String
    let draft: PhonePairing?
    let familyResponse: PhoneFamilyResponse?
    fileprivate let metadata: RelayPersonalSyncMetadata?
}

@MainActor
final class RelayPhoneController {
    nonisolated static let defaultPersonalLookbackDays = 14
    private static var modeOperations: Set<String> = []
    private let modeOperationID: String
    let mode: RelayDataMode
    let outbox: PhoneOutbox
    let healthState: HealthStateStore
    private let keys: any PhoneKeyAccess
    private let draftURL: URL
    private let familyResponseURL: URL
    private let familyDailyDirectory: URL
    private let familyMailboxClient: any RelayFamilyMailboxClient
    private let otherDraftURL: URL
    private let otherOutbox: PhoneOutbox
    private let metadataURL: URL
    private let warehouseModesURL: URL
    private let personalLookbackDays: Int
    private let now: () -> Date
    private typealias PersonalSyncMetadata = RelayPersonalSyncMetadata
    let preparedFamilyResponse: PhoneFamilyResponse?
    private(set) var initialSyncCutoff: Date?
    private(set) var backfillRemaining = false
    private(set) var explicitBackfillPending = false
    private var queriedGroups: [String]?
    private(set) var collectionFailure: RelayCollectionFailureSummary?
    private(set) var collectionMetadataNeedsPersistence = false
    private var anchorResetPending = false
    private(set) var draft: PhonePairing?
    private(set) var isActive: Bool
    private(set) var dailySetupIssue: String?
    private static let dailySetupRetryMessage = "本人分析接收尚未就绪，请解锁后在「Mac 分析授权」重试。健康同步可继续。"
    private var persistedOwner: PhonePairing?
    private let files: ProtectedFileStore
    var hasIdentity: Bool { draft != nil }
    var hasRetainedPersonalOwner: Bool { mode == .personal && persistedOwner != nil && !isActive }
    var hasPendingFamilyDraft: Bool { !isActive && draft?.family != nil && draft != persistedOwner }
    var hasPendingHistoricalAnchorReset: Bool { anchorResetPending }

    init(root: URL, mode: RelayDataMode = .synthetic, keys: any PhoneKeyAccess = PhoneKeychain(),
         outbox: PhoneOutbox? = nil, healthState: HealthStateStore? = nil, otherOutbox: PhoneOutbox? = nil,
         personalLookbackDays: Int = defaultPersonalLookbackDays,
         now: @escaping () -> Date = Date.init, mailboxClient: (any RelayFamilyMailboxClient)? = nil,
         protectedFileStore: ProtectedFileStore = ProtectedFileStore(), preparedStartup: RelayPreparedStartup? = nil) throws {
        self.mode = mode
        modeOperationID = preparedStartup?.operationID ?? root.standardizedFileURL.resolvingSymlinksInPath().path
        self.keys = keys
        files = protectedFileStore
        warehouseModesURL = root.appendingPathComponent("relay-mode-warehouses.json")
        self.personalLookbackDays = max(1, personalLookbackDays)
        self.now = now
        let personalRoot = root.appendingPathComponent("personal-relay", isDirectory: true)
        let modeRoot = mode == .personal ? personalRoot : root
        if mode == .personal && preparedStartup == nil { try ProtectedFileStore.ensureDirectory(modeRoot) }
        let otherRoot = mode == .personal ? root : personalRoot
        otherDraftURL = otherRoot.appendingPathComponent("relay-setup.json")
        self.otherOutbox = otherOutbox ?? PhoneOutbox(root: otherRoot.appendingPathComponent("relay-outbox"), keys: keys)
        draftURL = modeRoot.appendingPathComponent("relay-setup.json")
        familyResponseURL = modeRoot.appendingPathComponent("family-response.json")
        familyDailyDirectory = modeRoot.appendingPathComponent("family-daily")
        familyMailboxClient = mailboxClient ?? PhoneFamilyMailboxClient(draftDirectory: modeRoot, resourceTimeout: 3)
        metadataURL = modeRoot.appendingPathComponent("personal-sync-metadata.json")
        self.healthState = try healthState ?? HealthStateStore(root: modeRoot.appendingPathComponent("relay-checkpoints"))
        self.outbox = outbox ?? PhoneOutbox(root: modeRoot.appendingPathComponent("relay-outbox"), keys: keys)
        isActive = self.outbox.initialIsActive
        persistedOwner = self.outbox.initialOwner
        let startup = try preparedStartup ?? Self.prepareStartup(root: root, mode: mode, outbox: self.outbox,
            keys: keys, files: protectedFileStore)
        preparedFamilyResponse = startup.familyResponse
        if let metadata = startup.metadata {
            initialSyncCutoff = metadata.initialSyncCutoff
            backfillRemaining = metadata.backfillRemaining ?? false
            anchorResetPending = metadata.anchorResetPending ?? false
            // Legacy metadata predates ordinary-page continuation and described explicit backfill only.
            explicitBackfillPending = metadata.explicitBackfillPending ?? backfillRemaining
            queriedGroups = metadata.queriedGroups
            collectionFailure = metadata.collectionFailure
        }
        draft = startup.draft
    }

    nonisolated static func prepareStartup(root: URL, mode: RelayDataMode, outbox: PhoneOutbox,
        keys: any PhoneKeyAccess = PhoneKeychain(), files: ProtectedFileStore = ProtectedFileStore()) throws -> RelayPreparedStartup {
        let modeRoot = mode == .personal ? root.appendingPathComponent("personal-relay") : root
        let metadataURL = modeRoot.appendingPathComponent("personal-sync-metadata.json")
        let draftURL = modeRoot.appendingPathComponent("relay-setup.json")
        let metadata = try mode == .personal && FileManager.default.fileExists(atPath: metadataURL.path)
            ? JSONDecoder().decode(PersonalSyncMetadata.self, from: Data(contentsOf: metadataURL)) : nil
        let draft = try FileManager.default.fileExists(atPath: draftURL.path)
            ? JSONDecoder().decode(PhonePairing.self, from: Data(contentsOf: draftURL)) : outbox.initialOwner
        try draft?.validate()
        if let draft {
            try bindWarehouse(draft.warehouseID, mode: mode, url: root.appendingPathComponent("relay-mode-warehouses.json"), files: files)
        }
        let response = try? pendingFamilyResponse(draft: draft, owner: outbox.initialOwner,
            isActive: outbox.initialIsActive, keys: keys, url: modeRoot.appendingPathComponent("family-response.json"))
        return RelayPreparedStartup(operationID: root.standardizedFileURL.resolvingSymlinksInPath().path,
            draft: draft, familyResponse: response, metadata: metadata)
    }

    private func beginModeOperation() throws {
        guard Self.modeOperations.insert(modeOperationID).inserted else { throw PhoneOutboxError.busy }
    }

    private func endModeOperation() { Self.modeOperations.remove(modeOperationID) }

    private func warehouseModes() throws -> [String: RelayDataMode] {
        try Self.warehouseModes(at: warehouseModesURL)
    }

    nonisolated private static func warehouseModes(at warehouseModesURL: URL) throws -> [String: RelayDataMode] {
        // Nonblocking open also prevents special files from blocking before fstat rejects them.
        let descriptor = Darwin.open(warehouseModesURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if descriptor < 0 {
            let openError = errno
            var pathState = stat()
            guard openError == ENOENT, Darwin.lstat(warehouseModesURL.path, &pathState) < 0,
                  errno == ENOENT else { throw PhoneOutboxError.ownerMismatch }
            return [:]
        }
        defer { Darwin.close(descriptor) }
        var state = stat()
        guard Darwin.fstat(descriptor, &state) == 0, (state.st_mode & S_IFMT) == S_IFREG,
              state.st_size > 0, state.st_size <= 65_536 else { throw PhoneOutboxError.ownerMismatch }
        do {
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
            let raw = try handle.read(upToCount: 65_537) ?? Data()
            guard raw.count == Int(state.st_size) else { throw PhoneOutboxError.ownerMismatch }
            let object = try CanonicalJSON.object(raw, limit: 65_536)
            guard !object.isEmpty else { throw PhoneOutboxError.ownerMismatch }
            var modes: [String: RelayDataMode] = [:]
            for (key, value) in object {
                guard RelayEnvelope.validUUID(key), let name = value as? String,
                      let dataMode = RelayDataMode(rawValue: name) else { throw PhoneOutboxError.ownerMismatch }
                modes[key] = dataMode
            }
            return modes
        } catch { throw PhoneOutboxError.ownerMismatch }
    }

    private func checkWarehouseMode(_ warehouseID: String) throws {
        if let previous = try warehouseModes()[warehouseID], previous != mode { throw PhoneOutboxError.ownerMismatch }
    }

    private func bindWarehouse(_ warehouseID: String) throws {
        try Self.bindWarehouse(warehouseID, mode: mode, url: warehouseModesURL, files: files)
    }

    nonisolated private static func bindWarehouse(_ warehouseID: String, mode: RelayDataMode, url: URL,
        files: ProtectedFileStore) throws {
        var modes = try warehouseModes(at: url)
        if let previous = modes[warehouseID] {
            guard previous == mode else { throw PhoneOutboxError.ownerMismatch }
            return
        }
        modes[warehouseID] = mode
        let raw = try CanonicalJSON.encode(modes.mapValues(\.rawValue))
        guard raw.count <= 65_536 else { throw PhoneOutboxError.ownerMismatch }
        try files.write(raw, to: url)
    }

    func requireModeIsolation() async throws {
        // Read durable state on every transition, including identities prepared after this controller opened.
        if FileManager.default.fileExists(atPath: otherDraftURL.path) { throw RelayModeError.otherModeHasData }
        if try await otherOutbox.owner() != nil { throw RelayModeError.otherModeHasData }
        if try await otherOutbox.snapshot().unconfirmedCount > 0 { throw RelayModeError.otherModeHasData }
    }

    private func ensurePersonalCutoff(now: Date) throws -> Date? {
        guard mode == .personal else { return nil }
        if let initialSyncCutoff { return initialSyncCutoff }
        let cutoff = now.addingTimeInterval(-Double(personalLookbackDays) * 24 * 60 * 60)
        try persistPersonalMetadata(cutoff: cutoff, backfillRemaining: false)
        return cutoff
    }

    private func persistPersonalMetadata(cutoff: Date, backfillRemaining: Bool, anchorResetPending: Bool = false,
                                         explicitBackfillPending: Bool? = nil) throws {
        let explicit = explicitBackfillPending ?? self.explicitBackfillPending
        let metadata = PersonalSyncMetadata(initialSyncCutoff: cutoff, backfillRemaining: backfillRemaining,
            anchorResetPending: anchorResetPending, explicitBackfillPending: explicit,
            queriedGroups: queriedGroups, collectionFailure: collectionFailure)
        try files.write(JSONEncoder().encode(metadata), to: metadataURL)
        initialSyncCutoff = cutoff
        self.backfillRemaining = backfillRemaining
        self.anchorResetPending = anchorResetPending
        self.explicitBackfillPending = explicit
        collectionMetadataNeedsPersistence = false
    }

    func hasUnreadSelectedRange(_ groups: Set<HealthDataGroup>) -> Bool {
        backfillRemaining || collectionFailure != nil
            || queriedGroups != groups.map(\.rawValue).sorted()
    }

    private func persistHintMetadataIfNeeded() {
        guard collectionMetadataNeedsPersistence, let initialSyncCutoff else { return }
        try? persistPersonalMetadata(cutoff: initialSyncCutoff, backfillRemaining: backfillRemaining,
            anchorResetPending: anchorResetPending)
    }

    private func finishHistoricalAnchorReset() async throws {
        guard anchorResetPending, let initialSyncCutoff else { return }
        // Journaled before clearing, so a crash between the two files cannot skip the earlier window.
        try await healthState.clearAnchors()
        try persistPersonalMetadata(cutoff: initialSyncCutoff, backfillRemaining: true)
    }

    func startHistoricalBackfill(days: Int, now: Date? = nil) async throws -> HistoricalBackfillStartResult {
        try beginModeOperation()
        defer { endModeOperation() }
        guard mode == .personal else { throw PhoneOutboxError.invalidPairing }
        try await requireModeIsolation()
        guard let pairing = try await outbox.activePairing() else { throw PhoneOutboxError.pairingRequired }
        _ = try keys.load(warehouseID: pairing.warehouseID, purpose: .deviceSignature, keyID: pairing.deviceSigningKeyID)
        _ = try keys.load(warehouseID: pairing.warehouseID, purpose: .upload, keyID: pairing.uploadKeyID)

        let requestedCutoff = (now ?? self.now()).addingTimeInterval(-Double(max(1, days)) * 24 * 60 * 60)
        if let initialSyncCutoff, initialSyncCutoff <= requestedCutoff {
            return explicitBackfillPending ? .resumedExisting(cutoff: initialSyncCutoff) : .alreadyCovered(cutoff: initialSyncCutoff)
        }

        let effectiveCutoff = initialSyncCutoff.map { min($0, requestedCutoff) } ?? requestedCutoff
        return try await resetHistoricalWindow(cutoff: effectiveCutoff)
    }

    func rescanCurrentHistoricalWindow(now: Date? = nil) async throws -> HistoricalBackfillStartResult {
        try beginModeOperation()
        defer { endModeOperation() }
        guard mode == .personal else { throw PhoneOutboxError.invalidPairing }
        try await requireModeIsolation()
        guard let pairing = try await outbox.activePairing() else { throw PhoneOutboxError.pairingRequired }
        _ = try keys.load(warehouseID: pairing.warehouseID, purpose: .deviceSignature, keyID: pairing.deviceSigningKeyID)
        _ = try keys.load(warehouseID: pairing.warehouseID, purpose: .upload, keyID: pairing.uploadKeyID)
        let effectiveCutoff = initialSyncCutoff
            ?? (now ?? self.now()).addingTimeInterval(-Double(personalLookbackDays) * 86_400)
        return try await resetHistoricalWindow(cutoff: effectiveCutoff)
    }

    private func resetHistoricalWindow(cutoff effectiveCutoff: Date) async throws -> HistoricalBackfillStartResult {
        // Old outbox checkpoints must never restore a pre-reset anchor on the next collection.
        let healthOutbox = RelayHealthOutbox(outbox)
        for id in try await healthOutbox.checkpointedItemIDs() {
            if let checkpoint = try await healthOutbox.checkpoint(for: id) {
                try await healthState.commit(checkpoint: checkpoint)
                try await healthOutbox.markCheckpointCommitted(id)
            }
        }
        try persistPersonalMetadata(cutoff: effectiveCutoff, backfillRemaining: true, anchorResetPending: true,
            explicitBackfillPending: true)
        try await finishHistoricalAnchorReset()
        return .started(cutoff: effectiveCutoff)
    }

    func prepare(offer: RelayMacOffer) async throws -> String {
        try beginModeOperation()
        defer { endModeOperation() }
        guard mode == .synthetic || (offer.resultSigningKeyID != nil && offer.resultSigningPublic != nil) else {
            throw PhoneOutboxError.invalidPairing
        }
        try checkWarehouseMode(offer.warehouseID)
        try await requireModeIsolation()
        let persistedOwner = try await outbox.owner()
        guard (draft ?? persistedOwner)?.family == nil else { throw PhoneOutboxError.ownerMismatch }
        let pairing: PhonePairing
        let key: Curve25519.Signing.PrivateKey?
        let resultKey: Curve25519.KeyAgreement.PrivateKey?
        if let existing = draft ?? persistedOwner {
            try existing.validate()
            guard offer.matches(existing) else { throw PhoneOutboxError.ownerMismatch }
            let secret = try keys.load(warehouseID: existing.warehouseID, purpose: .deviceSignature, keyID: existing.deviceSigningKeyID)
            guard try Curve25519.Signing.PrivateKey(rawRepresentation: secret).publicKey.rawRepresentation == existing.devicePublic else {
                throw PhoneOutboxError.credentialUnavailable
            }
            if let resultKeys = existing.resultKeys {
                let raw = try keys.load(warehouseID: existing.warehouseID, purpose: .resultRecipient,
                                        keyID: resultKeys.recipientKeyID)
                guard try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw).publicKey.rawRepresentation == resultKeys.recipientPublic else {
                    throw PhoneOutboxError.credentialUnavailable
                }
            }
            pairing = existing
            key = nil
            resultKey = nil
        } else {
            let newKey = Curve25519.Signing.PrivateKey()
            key = newKey
            resultKey = offer.resultSigningKeyID.map { _ in Curve25519.KeyAgreement.PrivateKey() }
            let resultKeys: PhoneResultKeys?
            if let resultKey, let signingID = offer.resultSigningKeyID, let signingPublic = offer.resultSigningPublic {
                resultKeys = PhoneResultKeys(recipientKeyID: UUID().uuidString.lowercased(),
                                             recipientPublic: resultKey.publicKey.rawRepresentation,
                                             signingKeyID: signingID, signingPublic: signingPublic)
            } else { resultKeys = nil }
            pairing = try PhonePairing(origin: offer.origin, warehouseID: offer.warehouseID,
                deviceID: UUID().uuidString.lowercased(), epoch: offer.epoch, recipientKeyID: offer.recipientKeyID,
                deviceSigningKeyID: UUID().uuidString.lowercased(), receiptKeyID: offer.receiptKeyID,
                uploadPrincipalID: UUID().uuidString.lowercased(), uploadKeyID: UUID().uuidString.lowercased(),
                recipientPublic: offer.recipientPublic, devicePublic: newKey.publicKey.rawRepresentation,
                receiptPublic: offer.receiptPublic, resultKeys: resultKeys)
        }
        // Complete pairing/key validation before reserving a warehouse or starting the lookback window.
        let draftData = key == nil ? nil : try JSONEncoder().encode(pairing)
        try bindWarehouse(pairing.warehouseID)
        _ = try ensurePersonalCutoff(now: now())
        if let draftData {
            // Journal the key identity before creating it. Interrupted enrollment remains explicitly clearable.
            try files.write(draftData, to: draftURL)
        }
        draft = pairing
        if let key {
            try keys.saveNew(key.rawRepresentation, warehouseID: pairing.warehouseID, purpose: .deviceSignature, keyID: pairing.deviceSigningKeyID)
            if let resultKey, let resultKeys = pairing.resultKeys {
                try keys.saveNew(resultKey.rawRepresentation, warehouseID: pairing.warehouseID, purpose: .resultRecipient,
                                 keyID: resultKeys.recipientKeyID)
            }
        }
        return try enrollment()
    }

    func prepareFamily(invitation text: String, dailyScope: DailyScope? = nil) async throws -> PhoneFamilyResponse {
        try beginModeOperation()
        defer { endModeOperation() }
        guard mode == .personal else { throw PhoneOutboxError.invalidPairing }
        let invite = try PhoneFamilyInvite(text: text, now: now())
        try await requireModeIsolation()
        let owner = try await outbox.owner()
        let previousDraft = draft == owner ? nil : draft
        guard previousDraft == nil || previousDraft?.family != nil else { throw PhoneOutboxError.ownerMismatch }

        var savedSigningKey: Data?
        if let previousDraft,
           try invite.pairing(signingKeyID: previousDraft.deviceSigningKeyID, signingPublic: previousDraft.devicePublic) == previousDraft {
            try await outbox.requireFamilyDraft(previousDraft)
            do {
                savedSigningKey = try keys.load(warehouseID: previousDraft.warehouseID, purpose: .deviceSignature,
                                               keyID: previousDraft.deviceSigningKeyID)
            } catch RelayError.unavailableKeychain(errSecItemNotFound) {
                // A draft can survive an interruption before the key is created.
            }
        }

        let pairing: PhonePairing
        let signingKey: Data
        if let previousDraft, let savedSigningKey {
            guard try Curve25519.Signing.PrivateKey(rawRepresentation: savedSigningKey).publicKey.rawRepresentation
                == previousDraft.devicePublic else {
                throw PhoneOutboxError.credentialUnavailable
            }
            pairing = previousDraft
            signingKey = savedSigningKey
            try checkWarehouseMode(pairing.warehouseID)
        } else {
            let generated = Curve25519.Signing.PrivateKey()
            signingKey = generated.rawRepresentation
            pairing = try invite.pairing(signingKeyID: UUID().uuidString.lowercased(),
                                         signingPublic: generated.publicKey.rawRepresentation)
            try await outbox.requireFamilyDraft(pairing)
            try checkWarehouseMode(pairing.warehouseID)
            if let previousDraft {
                try await removeFamilyDraft(previousDraft, retaining: owner)
            } else if let owner, owner.family != nil {
                // A disconnect can persist before its candidate cleanup. Validate
                // the new binding first, then clear only that inactive owner's
                // interrupted analysis handoff before publishing a new draft.
                try await outbox.discardFamilyDailyDraft(owner, directory: familyDailyDirectory)
            }
            try bindWarehouse(pairing.warehouseID)
            // Journal the identities first so interrupted setup can be cleared safely.
            try files.write(JSONEncoder().encode(pairing), to: draftURL)
            draft = pairing
            try keys.saveNew(signingKey, warehouseID: pairing.warehouseID, purpose: .deviceSignature,
                             keyID: pairing.deviceSigningKeyID)
        }
        guard signingKey != invite.uploadSecret else { throw PhoneOutboxError.credentialUnavailable }
        do {
            let saved = try keys.load(warehouseID: pairing.warehouseID, purpose: .upload, keyID: pairing.uploadKeyID)
            guard saved == invite.uploadSecret else { throw PhoneOutboxError.credentialUnavailable }
        } catch RelayError.unavailableKeychain(errSecItemNotFound) {
            try keys.saveNew(invite.uploadSecret, warehouseID: pairing.warehouseID, purpose: .upload,
                             keyID: pairing.uploadKeyID)
        }
        if let response = try storedFamilyResponse(for: pairing) { return response }
        // CryptoKit can randomize the proof. Publish the exact response before
        // showing it so a restart keeps the same code and Mac enrollment digest.
        let dailyResponse: DailyConfirmation?
        if let dailyScope {
            dailyResponse = try await outbox.prepareFamilyDailyDraft(pairing, scope: dailyScope,
                directory: familyDailyDirectory, now: now())
        } else {
            try await outbox.discardFamilyDailyDraft(pairing, directory: familyDailyDirectory)
            dailyResponse = nil
        }
        let response = try PhoneFamilyResponse(pairing: pairing, privateKey: signingKey, dailyResponse: dailyResponse)
        try files.write(Data(response.json.utf8), to: familyResponseURL)
        return response
    }

    func discardFamilyDraft() async throws {
        try beginModeOperation()
        defer { endModeOperation() }
        let owner = try await outbox.owner()
        guard let draft, draft.family != nil, owner != draft else { return }
        try await outbox.requireFamilyDraft(draft)
        try await removeFamilyDraft(draft, retaining: owner)
    }

    private func removeFamilyDraft(_ pairing: PhonePairing, retaining owner: PhonePairing?) async throws {
        // Only the candidate credentials and response belong to this operation.
        guard pairing.deviceSigningKeyID != owner?.deviceSigningKeyID,
              pairing.uploadKeyID != owner?.uploadKeyID else { throw PhoneOutboxError.ownerMismatch }
        try await familyMailboxClient.discardMailboxSubmission(for: pairing)
        try await outbox.discardFamilyDailyDraft(pairing, directory: familyDailyDirectory)
        try keys.delete(warehouseID: pairing.warehouseID, purpose: .upload, keyID: pairing.uploadKeyID)
        try keys.delete(warehouseID: pairing.warehouseID, purpose: .deviceSignature, keyID: pairing.deviceSigningKeyID)
        if FileManager.default.fileExists(atPath: familyResponseURL.path) {
            try FileManager.default.removeItem(at: familyResponseURL)
        }
        try FileManager.default.removeItem(at: draftURL)
        draft = owner
    }

    func pendingFamilyResponse() throws -> PhoneFamilyResponse? {
        try Self.pendingFamilyResponse(draft: draft, owner: persistedOwner, isActive: isActive, keys: keys, url: familyResponseURL)
    }

    nonisolated private static func pendingFamilyResponse(draft: PhonePairing?, owner: PhonePairing?, isActive: Bool,
        keys: any PhoneKeyAccess, url: URL) throws -> PhoneFamilyResponse? {
        guard !isActive, let draft, draft.family != nil, draft != owner else { return nil }
        let upload = try keys.load(warehouseID: draft.warehouseID, purpose: .upload, keyID: draft.uploadKeyID)
        let signing = try keys.load(warehouseID: draft.warehouseID, purpose: .deviceSignature, keyID: draft.deviceSigningKeyID)
        guard upload.count == 32, upload != signing else { throw PhoneOutboxError.credentialUnavailable }
        guard try Curve25519.Signing.PrivateKey(rawRepresentation: signing).publicKey.rawRepresentation == draft.devicePublic else {
            throw PhoneOutboxError.credentialUnavailable
        }
        return try storedFamilyResponse(for: draft, url: url, keys: keys)
    }

    private func storedFamilyResponse(for pairing: PhonePairing) throws -> PhoneFamilyResponse? {
        try Self.storedFamilyResponse(for: pairing, url: familyResponseURL, keys: keys)
    }

    nonisolated private static func storedFamilyResponse(for pairing: PhonePairing, url: URL, keys: any PhoneKeyAccess) throws -> PhoneFamilyResponse? {
        do {
            let data = try Data(contentsOf: url)
            let response = try PhoneFamilyResponse(pairing: pairing, persistedJSON: data)
            if pairing.family?.protocolVersion != nil,
               let encoded = try CanonicalJSON.object(data)["daily_response"] as? String, !encoded.isEmpty {
                let daily = PhoneFamilyDailyDraft(directory: url.deletingLastPathComponent().appendingPathComponent("family-daily"), keys: keys)
                guard let saved = try daily.confirmation(pairing: pairing),
                      Data(saved.json.utf8) == (try RelayEnvelope.unbase64(encoded)) else { throw PhoneOutboxError.credentialUnavailable }
            }
            return response
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return nil
        }
    }

    func submitMailboxResponse(mailboxID: String, response: PhoneFamilyResponse) async throws {
        let pairing = try pendingMailboxPairing(mailboxID)
        try Task.checkCancellation()
        try await familyMailboxClient.submitMailboxResponse(pairing: pairing, response: response, now: now())
    }

    func pollMailboxActivation(mailboxID: String, response: PhoneFamilyResponse) async throws -> PhoneFamilyMailboxStatus {
        let pairing = try pendingMailboxPairing(mailboxID)
        let instant = now()
        guard let family = pairing.family, let mailbox = family.mailbox, family.expiresAt > instant else {
            throw PhoneOutboxError.expiredFamilyInvite
        }
        let status = try await familyMailboxClient.pollMailboxActivation(pairing: pairing, response: response, now: instant)
        if case .completed(let activation) = status {
            try mailbox.verifyActivation(activation, pairing: pairing, response: response)
        }
        return status
    }

    private func pendingMailboxPairing(_ mailboxID: String) throws -> PhonePairing {
        guard hasPendingFamilyDraft, let draft, draft.family?.mailbox?.mailboxID == mailboxID else {
            throw PhoneOutboxError.pairingRequired
        }
        return draft
    }

    func activateFamily() async throws {
        try beginModeOperation()
        defer { endModeOperation() }
        try await requireModeIsolation()
        guard let draft, draft.family != nil else { throw PhoneOutboxError.pairingRequired }
        _ = try ensurePersonalCutoff(now: now())
        try await outbox.activateFamily(draft, now: now())
        persistedOwner = draft
        isActive = true
        do { try await resumeFamilyDailyAccess() }
        catch {
            // The pairing is durable. Surface analysis recovery independently and
            // retain the candidate for the next foreground daily-page attempt.
            dailySetupIssue = Self.dailySetupRetryMessage
        }
        // Activation is already durable. A failed file deletion can be retried on reopen or reset.
        try? await familyMailboxClient.discardMailboxSubmission(for: draft)
        try? FileManager.default.removeItem(at: familyResponseURL)
    }

    func resumeFamilyDailyAccess() async throws {
        guard isActive else { return }
        do {
            try await outbox.resumeFamilyDailyDraft(directory: familyDailyDirectory)
            dailySetupIssue = nil
        } catch PhoneOutboxError.busy {
            // Uploads and an in-flight daily request keep priority. Defer this
            // local handoff; callers can still read the authenticated cache.
            return
        } catch {
            dailySetupIssue = Self.dailySetupRetryMessage
            throw error
        }
    }

    func removeDailyAccess() async throws {
        try await outbox.removeDailyAccess()
        if let draft { try await outbox.discardFamilyDailyDraft(draft, directory: familyDailyDirectory) }
        dailySetupIssue = nil
    }

    func discardActivatedMailboxSubmission() async {
        if let persistedOwner {
            try? await familyMailboxClient.discardMailboxSubmission(for: persistedOwner)
        }
    }

    func renewTransportRegistration() async throws -> String {
        try beginModeOperation()
        defer { endModeOperation() }
        try await requireModeIsolation()
        guard try await outbox.canRenewTransportRegistration(), let old = draft, old.family == nil else {
            throw PhoneOutboxError.busy
        }
        let updated = try PhonePairing(origin: old.origin, warehouseID: old.warehouseID, deviceID: old.deviceID,
            epoch: old.epoch, recipientKeyID: old.recipientKeyID, deviceSigningKeyID: old.deviceSigningKeyID,
            receiptKeyID: old.receiptKeyID, uploadPrincipalID: UUID().uuidString.lowercased(),
            uploadKeyID: UUID().uuidString.lowercased(), recipientPublic: old.recipientPublic,
            devicePublic: old.devicePublic, receiptPublic: old.receiptPublic, resultKeys: old.resultKeys)
        try files.write(JSONEncoder().encode(updated), to: draftURL)
        draft = updated
        return try enrollment()
    }

    private func enrollment() throws -> String {
        guard let draft else { throw PhoneOutboxError.pairingRequired }
        var fields = [
            "protocol": "oha-relay-device-enrollment-v1", "warehouse_id": draft.warehouseID,
            "pairing_epoch": draft.epoch, "device_id": draft.deviceID,
            "device_signing_key_id": draft.deviceSigningKeyID,
            "device_public": RelayEnvelope.base64(draft.devicePublic),
            "upload_principal_id": draft.uploadPrincipalID, "upload_key_id": draft.uploadKeyID
        ]
        if let resultKeys = draft.resultKeys {
            fields["protocol"] = "oha-relay-device-enrollment-v2"
            fields["result_recipient_key_id"] = resultKeys.recipientKeyID
            fields["result_recipient_public"] = RelayEnvelope.base64(resultKeys.recipientPublic)
        }
        return String(decoding: try CanonicalJSON.encode(fields), as: UTF8.self)
    }

    func activate(uploadKey: String) async throws {
        try beginModeOperation()
        defer { endModeOperation() }
        try await requireModeIsolation()
        guard let draft else { throw PhoneOutboxError.pairingRequired }
        let secret = try RelayEnvelope.unbase64(uploadKey, length: 32)
        try await outbox.activate(draft, uploadKey: secret)
        persistedOwner = draft
        isActive = true
    }

    func disconnect() async throws {
        try beginModeOperation()
        defer { endModeOperation() }
        try await outbox.disconnect()
        if let draft { try await outbox.discardFamilyDailyDraft(draft, directory: familyDailyDirectory) }
        isActive = false
        dailySetupIssue = nil
    }

    func clear() async throws {
        try beginModeOperation()
        defer { endModeOperation() }
        if let draft { try await familyMailboxClient.discardMailboxSubmission(for: draft) }
        if let persistedOwner, persistedOwner != draft {
            try await familyMailboxClient.discardMailboxSubmission(for: persistedOwner)
        }
        if let draft { try await outbox.discardFamilyDailyDraft(draft, directory: familyDailyDirectory) }
        try await outbox.deleteLocalData { [healthState] in try await healthState.removeAll() }
        if let draft {
            try keys.delete(warehouseID: draft.warehouseID, purpose: .upload, keyID: draft.uploadKeyID)
            try keys.delete(warehouseID: draft.warehouseID, purpose: .deviceSignature, keyID: draft.deviceSigningKeyID)
            if let resultKeys = draft.resultKeys {
                try keys.delete(warehouseID: draft.warehouseID, purpose: .resultRecipient, keyID: resultKeys.recipientKeyID)
                do {
                    _ = try keys.load(warehouseID: draft.warehouseID, purpose: .resultRecipient, keyID: resultKeys.recipientKeyID)
                    throw PhoneOutboxError.credentialUnavailable
                } catch RelayError.unavailableKeychain(errSecItemNotFound) {}
            }
        }
        if FileManager.default.fileExists(atPath: familyResponseURL.path) {
            try FileManager.default.removeItem(at: familyResponseURL)
        }
        if FileManager.default.fileExists(atPath: draftURL.path) { try FileManager.default.removeItem(at: draftURL) }
        if mode == .personal, FileManager.default.fileExists(atPath: metadataURL.path) {
            try FileManager.default.removeItem(at: metadataURL)
        }
        if mode == .personal {
            let directory = metadataURL.deletingLastPathComponent()
            for staged in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where staged.lastPathComponent.hasPrefix(".relay-stage-") ||
                (staged.pathExtension == "tmp" &&
                (staged.lastPathComponent.hasPrefix(".personal-sync-metadata.json.") ||
                 staged.lastPathComponent.hasPrefix(".relay-setup.json.") ||
                 staged.lastPathComponent.hasPrefix(".family-response.json."))) {
                try FileManager.default.removeItem(at: staged)
            }
        }
        // The warehouse-to-mode ledger intentionally survives all local health-data cleanup.
        initialSyncCutoff = nil
        backfillRemaining = false
        explicitBackfillPending = false
        queriedGroups = nil
        collectionFailure = nil
        collectionMetadataNeedsPersistence = false
        anchorResetPending = false
        draft = nil
        persistedOwner = nil
        isActive = false
        dailySetupIssue = nil
    }

    @discardableResult
    func collect(groups: Set<HealthDataGroup>, healthStore: any HealthStoreReading, now: Date) async throws -> HealthCollectionResult {
        try await collectWithProgress(groups: groups, healthStore: healthStore, now: now).result
    }

    func collectWithProgress(groups: Set<HealthDataGroup>, healthStore: any HealthStoreReading, now: Date,
                             maxPagesPerType: Int? = nil,
                             onProgress: (@Sendable (RelayCollectionProgress) -> Void)? = nil,
                             shouldContinue: @Sendable () -> Bool = { true }) async throws -> RelayCollectionOutcome {
        try beginModeOperation()
        defer { endModeOperation() }
        try await requireModeIsolation()
        guard let pairing = try await outbox.activePairing() else { throw PhoneOutboxError.pairingRequired }
        // Check protected identity before reading HealthKit; never collect with an unavailable key.
        _ = try keys.load(warehouseID: pairing.warehouseID, purpose: .deviceSignature, keyID: pairing.deviceSigningKeyID)
        _ = try keys.load(warehouseID: pairing.warehouseID, purpose: .upload, keyID: pairing.uploadKeyID)
        try await finishHistoricalAnchorReset()
        let readGroups = mode == .personal && pairing.family != nil
            ? groups : groups.intersection(HealthDataGroup.coreGroups)
        let reader = HealthKitReader(healthStore: healthStore, outboxStore: RelayHealthOutbox(outbox),
            stateStore: healthState, groups: readGroups, relayBatchPreflight: { batch in
                try PhoneOutbox.validateBatchPayload(JSONEncoder().encode(batch), pairing: pairing)
            }, sampleStartDate: try ensurePersonalCutoff(now: now),
            maxRelayPagesPerType: mode == .personal ? max(1, maxPagesPerType ?? 10) : 1)
        let outcome: RelayCollectionOutcome
        do {
            outcome = try await reader.collectRelayIncremental(deviceID: pairing.deviceID, now: now,
                onProgress: onProgress, shouldContinue: shouldContinue)
        } catch let failure as RelayTypeCollectionFailure {
            // A failed type must not hide another type's exhausted page budget.
            if mode == .personal {
                backfillRemaining = backfillRemaining || failure.hasMorePages
                collectionFailure = failure.summary
                collectionMetadataNeedsPersistence = true
                // Keep the original type diagnosis even if protected metadata becomes unavailable here.
                // Keep hints in memory and retry at the next natural metadata write point.
                persistHintMetadataIfNeeded()
            }
            throw failure
        }
        if mode == .personal, case .queriedSelectedTypes = outcome.result {
            let selected = groups.map(\.rawValue).sorted()
            let explicitFinished = explicitBackfillPending && !outcome.hasMorePages
            let changed = backfillRemaining != outcome.hasMorePages
                || explicitFinished
                || queriedGroups != selected || collectionFailure != nil
            backfillRemaining = outcome.hasMorePages
            queriedGroups = selected
            collectionFailure = nil
            collectionMetadataNeedsPersistence = collectionMetadataNeedsPersistence || changed
            if explicitFinished, let initialSyncCutoff {
                try persistPersonalMetadata(cutoff: initialSyncCutoff, backfillRemaining: false,
                    anchorResetPending: anchorResetPending, explicitBackfillPending: false)
            } else {
                persistHintMetadataIfNeeded()
            }
        }
        return outcome
    }
}


// The approved RM4 profile has no connection to the user's HealthKit library.
// This data source is also used by the production app's explicitly synthetic relay mode.
final class SyntheticRelayHealthStore: HealthStorePageReading {
    var isHealthDataAvailable: Bool { true }
    func requestReadAuthorization(readTypes: Set<HKObjectType>) async throws { throw CancellationError() }
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?) async throws -> AnchoredChanges {
        try await anchoredChanges(for: type, anchor: anchor, limit: 100)
    }
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?, limit: Int) async throws -> AnchoredChanges {
        guard anchor == nil else { return AnchoredChanges(records: [], deletedUUIDs: [], newAnchor: anchor) }
        let start = try RFC3339Timestamp("2026-11-09T08:00:00Z")
        let end = try RFC3339Timestamp("2026-11-09T09:00:00Z")
        let records: [HealthStoreRecord]
        if type.identifier == HKQuantityTypeIdentifier.stepCount.rawValue {
            records = [.quantity(QuantityRecord(uuid: UUID(uuidString: "0411d28b-d95e-4778-bc81-118e93eb22ff")!,
                originalType: type.identifier, value: 1234, unit: "count", start: start, end: end,
                sourceName: "RM4_SYNTHETIC", sourceDevice: "SYNTHETIC"))]
        } else if type.identifier == HKCategoryTypeIdentifier.sleepAnalysis.rawValue {
            records = [.sleep(SleepRecord(uuid: UUID(uuidString: "dce78075-a324-4eeb-b03f-a456d7c85dd0")!,
                value: HKCategoryValueSleepAnalysis.asleepREM.rawValue, start: start, end: end,
                sourceName: "RM4_SYNTHETIC"))]
        } else { records = [] }
        return AnchoredChanges(records: records, deletedUUIDs: [], newAnchor: HKQueryAnchor(fromValue: 1))
    }
}
