import Foundation
import CryptoKit
import HealthKit
import Security
import RelaySecurity
import RelayPhone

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

@MainActor
final class RelayPhoneController {
    let outbox: PhoneOutbox
    let healthState: HealthStateStore
    private let keys: any PhoneKeyAccess
    private let draftURL: URL
    private(set) var draft: PhonePairing?
    private let files = ProtectedFileStore()
    var hasIdentity: Bool { draft != nil }

    init(root: URL, keys: any PhoneKeyAccess = PhoneKeychain(), outbox: PhoneOutbox? = nil) throws {
        self.keys = keys
        draftURL = root.appendingPathComponent("relay-setup.json")
        healthState = try HealthStateStore(root: root.appendingPathComponent("relay-checkpoints"))
        self.outbox = outbox ?? PhoneOutbox(root: root.appendingPathComponent("relay-outbox"), keys: keys)
        if FileManager.default.fileExists(atPath: draftURL.path) {
            draft = try JSONDecoder().decode(PhonePairing.self, from: Data(contentsOf: draftURL))
            try draft?.validate()
        } else { draft = self.outbox.initialOwner }
    }

    func prepare(offer: RelayMacOffer) async throws -> String {
        let persistedOwner = try await outbox.owner()
        if let existing = draft ?? persistedOwner {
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
            draft = existing
        } else {
            let key = Curve25519.Signing.PrivateKey()
            let resultKey = offer.resultSigningKeyID.map { _ in Curve25519.KeyAgreement.PrivateKey() }
            let resultKeys: PhoneResultKeys?
            if let resultKey, let signingID = offer.resultSigningKeyID, let signingPublic = offer.resultSigningPublic {
                resultKeys = PhoneResultKeys(recipientKeyID: UUID().uuidString.lowercased(),
                                             recipientPublic: resultKey.publicKey.rawRepresentation,
                                             signingKeyID: signingID, signingPublic: signingPublic)
            } else { resultKeys = nil }
            let pairing = try PhonePairing(origin: offer.origin, warehouseID: offer.warehouseID,
                deviceID: UUID().uuidString.lowercased(), epoch: offer.epoch, recipientKeyID: offer.recipientKeyID,
                deviceSigningKeyID: UUID().uuidString.lowercased(), receiptKeyID: offer.receiptKeyID,
                uploadPrincipalID: UUID().uuidString.lowercased(), uploadKeyID: UUID().uuidString.lowercased(),
                recipientPublic: offer.recipientPublic, devicePublic: key.publicKey.rawRepresentation,
                receiptPublic: offer.receiptPublic, resultKeys: resultKeys)
            // Journal the key identity before creating it. Interrupted enrollment remains explicitly clearable.
            try files.write(JSONEncoder().encode(pairing), to: draftURL)
            draft = pairing
            try keys.saveNew(key.rawRepresentation, warehouseID: pairing.warehouseID, purpose: .deviceSignature, keyID: pairing.deviceSigningKeyID)
            if let resultKey, let resultKeys {
                try keys.saveNew(resultKey.rawRepresentation, warehouseID: pairing.warehouseID, purpose: .resultRecipient,
                                 keyID: resultKeys.recipientKeyID)
            }
        }
        return try enrollment()
    }

    func renewTransportRegistration() async throws -> String {
        guard try await outbox.canRenewTransportRegistration(), let old = draft else { throw PhoneOutboxError.busy }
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
        guard let draft else { throw PhoneOutboxError.pairingRequired }
        let secret = try RelayEnvelope.unbase64(uploadKey, length: 32)
        try await outbox.activate(draft, uploadKey: secret)
    }

    func clear() async throws {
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
        if FileManager.default.fileExists(atPath: draftURL.path) { try FileManager.default.removeItem(at: draftURL) }
        draft = nil
    }

    func collect(groups: Set<HealthDataGroup>, healthStore: any HealthStoreReading, now: Date) async throws {
        guard let pairing = try await outbox.activePairing() else { throw PhoneOutboxError.pairingRequired }
        // Check protected identity before reading HealthKit; never collect with an unavailable key.
        _ = try keys.load(warehouseID: pairing.warehouseID, purpose: .deviceSignature, keyID: pairing.deviceSigningKeyID)
        _ = try keys.load(warehouseID: pairing.warehouseID, purpose: .upload, keyID: pairing.uploadKeyID)
        let reader = HealthKitReader(healthStore: healthStore, outboxStore: RelayHealthOutbox(outbox),
            stateStore: healthState, groups: groups, relayBatchPreflight: { batch in
                let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(batch))
                let plaintext: [String: Any] = ["warehouse_id": pairing.warehouseID, "device_id": pairing.deviceID,
                    "pairing_epoch": pairing.epoch, "batch_id": batch.batchID, "batch": object]
                guard try CanonicalJSON.encode(plaintext).count <= 512 * 1024 else { throw PhoneOutboxError.batchTooLarge }
            })
        try await reader.collectIncremental(deviceID: pairing.deviceID, now: now)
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
