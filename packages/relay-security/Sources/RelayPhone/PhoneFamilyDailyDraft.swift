import CryptoKit
import Foundation
import Security
import RelaySecurity

/// Candidate analysis enrollment lives separately from an established device's cache.
/// Its private recipient key stays in Keychain throughout setup and activation.
public struct PhoneFamilyDailyDraft {
    let store: PhoneDailyStore

    public init(directory: URL, keys: any PhoneKeyAccess = PhoneKeychain()) {
        store = PhoneDailyStore(files: PhoneFiles(root: directory), keys: keys)
    }

    init(directory: URL, keys: any PhoneKeyAccess, hooks: PhoneFiles.Hooks) {
        store = PhoneDailyStore(files: PhoneFiles(root: directory, hooks: hooks), keys: keys)
    }

    public func prepare(pairing: PhonePairing, scope: DailyScope, now: Date = Date()) throws -> DailyConfirmation {
        guard let text = pairing.family?.dailyOffer else { throw PhoneOutboxError.invalidPairing }
        let offer = try DailyOffer(text, pairing: pairing, now: now)
        let signing = try store.keys.load(warehouseID: pairing.warehouseID, purpose: .deviceSignature,
                                         keyID: pairing.deviceSigningKeyID)
        let device = try Curve25519.Signing.PrivateKey(rawRepresentation: signing)
        guard device.publicKey.rawRepresentation == pairing.devicePublic else { throw PhoneOutboxError.credentialUnavailable }
        if let saved = try store.load(pairing) {
            do { try validateKey(pairing: pairing, confirmation: saved.confirmation) }
            catch RelayError.unavailableKeychain(errSecItemNotFound) {
                // No outer response was published by the caller. Rebuild the interrupted candidate.
                try store.remove(pairing)
            }
        }
        let response = try store.accept(offer, scope: scope, pairing: pairing, device: device, now: now, journalKey: true)
        try validateKey(pairing: pairing, confirmation: response)
        return response
    }

    public func confirmation(pairing: PhonePairing) throws -> DailyConfirmation? {
        guard let state = try store.load(pairing) else { return nil }
        try validateKey(pairing: pairing, confirmation: state.confirmation)
        return state.confirmation
    }

    func validateKey(pairing: PhonePairing, confirmation: DailyConfirmation) throws {
        try PhoneFamilyResponse.validateDaily(confirmation, pairing: pairing)
        let object = try CanonicalJSON.object(Data(confirmation.json.utf8))
        guard let rid = object["daily_recipient_key_id"] as? String else { throw PhoneOutboxError.invalidPairing }
        let key = try store.keys.load(warehouseID: pairing.warehouseID, purpose: .dailyRecipient, keyID: rid)
        guard try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: key).publicKey.rawRepresentation ==
            RelayEnvelope.unbase64(object["daily_recipient_public"], length: 32) else {
            throw PhoneOutboxError.credentialUnavailable
        }
    }

    public func discard(pairing: PhonePairing) throws { try store.remove(pairing) }

    /// Called after the active cache has durably taken ownership of the recipient key.
    func finishTransfer() throws { try store.files.remove("daily.plist") }
}
