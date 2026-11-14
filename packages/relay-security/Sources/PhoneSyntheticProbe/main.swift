import CryptoKit
import Foundation
import RelayPhone
import RelaySecurity
import Security

// Validation-only process. All synthetic secrets arrive on stdin and remain in memory.
private final class MemoryKeys: PhoneKeyAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    private func label(_ warehouse: String, _ purpose: RelayKeyPurpose, _ id: String) -> String {
        "\(warehouse)/\(purpose.rawValue)/\(id)"
    }
    func saveNew(_ data: Data, warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws {
        try lock.withLock {
            let key = label(warehouseID, purpose, keyID)
            guard values[key] == nil else { throw RelayError.invalidProtocol }
            values[key] = data
        }
    }
    func load(warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws -> Data {
        try lock.withLock {
            guard let value = values[label(warehouseID, purpose, keyID)] else {
                throw RelayError.unavailableKeychain(errSecItemNotFound)
            }
            return value
        }
    }
    func delete(warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws {
        lock.withLock { _ = values.removeValue(forKey: label(warehouseID, purpose, keyID)) }
    }
}

@main
struct PhoneSyntheticProbe {
    static func field(_ object: [String: Any], _ name: String) throws -> String {
        guard let value = object[name] as? String else { throw RelayError.invalidProtocol }
        return value
    }
    static func send(_ value: [String: Any]) {
        guard let raw = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
              let line = String(data: raw, encoding: .utf8) else { return }
        print(line)
        fflush(stdout)
    }
    static func snapshot(_ store: PhoneOutbox) async throws -> [String: Any] {
        let state = try await store.snapshot()
        return ["pending": state.pendingUpload, "awaiting_mac": state.awaitingMac,
                "attention": state.needsAttention, "unconfirmed": state.unconfirmedCount,
                "has_a2": state.lastCommittedAt != nil]
    }

    static func main() async {
        let keys = MemoryKeys()
        var store: PhoneOutbox?
        var pairing: PhonePairing?
        var storageRoot: URL?
        while let line = readLine() {
            do {
                guard let bytes = line.data(using: .utf8), bytes.count < 2 * 1024 * 1024,
                      let command = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                      let action = command["action"] as? String else { throw RelayError.invalidProtocol }
                switch action {
                case "setup":
                    guard store == nil else { throw RelayError.invalidProtocol }
                    let root = URL(fileURLWithPath: try field(command, "root"), isDirectory: true)
                    let privateKey = Curve25519.Signing.PrivateKey()
                    let warehouseID = try field(command, "warehouse_id")
                    var resultKeys: PhoneResultKeys?
                    if let signingID = command["result_signing_key_id"] as? String {
                        let key = Curve25519.KeyAgreement.PrivateKey()
                        let recipientID = UUID().uuidString.lowercased()
                        resultKeys = PhoneResultKeys(recipientKeyID: recipientID,
                            recipientPublic: key.publicKey.rawRepresentation, signingKeyID: signingID,
                            signingPublic: try RelayEnvelope.unbase64(command["result_signing_public"], length: 32))
                        try keys.saveNew(key.rawRepresentation, warehouseID: warehouseID,
                                         purpose: .resultRecipient, keyID: recipientID)
                    }
                    let candidate = try PhonePairing(origin: URL(string: field(command, "origin"))!,
                        warehouseID: warehouseID, deviceID: UUID().uuidString.lowercased(),
                        epoch: field(command, "pairing_epoch"), recipientKeyID: field(command, "recipient_key_id"),
                        deviceSigningKeyID: UUID().uuidString.lowercased(), receiptKeyID: field(command, "receipt_key_id"),
                        uploadPrincipalID: field(command, "upload_principal_id"), uploadKeyID: field(command, "upload_key_id"),
                        recipientPublic: RelayEnvelope.unbase64(command["recipient_public"], length: 32),
                        devicePublic: privateKey.publicKey.rawRepresentation,
                        receiptPublic: RelayEnvelope.unbase64(command["receipt_public"], length: 32),
                        resultKeys: resultKeys,
                        allowLoopbackHTTP: true)
                    try keys.saveNew(privateKey.rawRepresentation, warehouseID: candidate.warehouseID,
                                     purpose: .deviceSignature, keyID: candidate.deviceSigningKeyID)
                    store = PhoneOutbox(root: root, keys: keys, allowLoopbackHTTP: true)
                    storageRoot = root; pairing = candidate
                    var registration: [String: Any] = ["ok": true, "device_id": candidate.deviceID,
                        "device_signing_key_id": candidate.deviceSigningKeyID,
                        "device_public": RelayEnvelope.base64(candidate.devicePublic)]
                    if let resultKeys {
                        registration["result_recipient_key_id"] = resultKeys.recipientKeyID
                        registration["result_recipient_public"] = RelayEnvelope.base64(resultKeys.recipientPublic)
                    }
                    send(registration)
                case "activate":
                    guard let store, let pairing else { throw RelayError.invalidProtocol }
                    try await store.activate(pairing,
                        uploadKey: RelayEnvelope.unbase64(command["upload_key"], length: 32))
                    send(["ok": true, "active": (try await store.activePairing()) != nil])
                case "enqueue":
                    guard let store else { throw RelayError.invalidProtocol }
                    let batch = try field(command, "batch")
                    let checkpoint = (command["checkpoint"] as? String).map { Data($0.utf8) }
                    let id = try await store.enqueue(batch: Data(batch.utf8), checkpoint: checkpoint)
                    send(["ok": true, "batch_id": id, "state": try await snapshot(store)])
                case "commit_checkpoint":
                    guard let store else { throw RelayError.invalidProtocol }
                    try await store.markCheckpointCommitted(field(command, "batch_id"))
                    send(["ok": true, "state": try await snapshot(store)])
                case "sync":
                    guard let store else { throw RelayError.invalidProtocol }
                    let instant = (command["now"] as? TimeInterval).map(Date.init(timeIntervalSince1970:)) ?? Date()
                    _ = try await store.synchronize(now: instant)
                    send(["ok": true, "state": try await snapshot(store)])
                case "snapshot":
                    guard let store else { throw RelayError.invalidProtocol }
                    send(["ok": true, "state": try await snapshot(store)])
                case "results":
                    guard let store, let result = try await store.processingResults(
                        refresh: command["refresh"] as? Bool == true) else { throw RelayError.invalidProtocol }
                    var reply: [String: Any] = [
                        "ok": true, "availability": String(describing: result.availability),
                        "waiting_for_more_recent": result.waitingForMoreRecent,
                    ]
                    if let body = result.latest {
                        reply["result"] = [
                            "commit_id": body.binding.commitID, "envelope_id": body.binding.envelopeID,
                            "completed_at": body.completedAt,
                            "daily_metrics": body.dailyMetrics.map { day -> [String: Any] in
                                ["date": day.date, "steps_x100": day.stepsX100.map { $0 as Any } ?? NSNull(),
                                 "sleep_centi_hours": day.sleepCentiHours.map { $0 as Any } ?? NSNull()]
                            }
                        ]
                    }
                    send(reply)
                case "reopen":
                    guard let root = storageRoot else { throw RelayError.invalidProtocol }
                    let next = PhoneOutbox(root: root, keys: keys, allowLoopbackHTTP: true)
                    store = next
                    send(["ok": true, "active": (try await next.activePairing()) != nil,
                          "state": try await snapshot(next)])
                case "disconnect":
                    guard let store else { throw RelayError.invalidProtocol }
                    try await store.disconnect()
                    send(["ok": true, "state": try await snapshot(store)])
                case "quit":
                    send(["ok": true]); return
                default: throw RelayError.invalidProtocol
                }
            } catch {
                // No raw exception text, paths, ciphertext, payload, or keys on stdout/stderr.
                send(["ok": false, "category": error is PhoneOutboxError ? String(describing: error as! PhoneOutboxError) : "invalid_input"])
            }
        }
    }
}
