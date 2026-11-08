// Synthetic interoperability driver only. Private inputs use stdin, never argv/env/files.
import Foundation
import CryptoKit
import Security
import RelaySecurity

if CommandLine.arguments == [CommandLine.arguments[0], "--synthetic-keychain-lifecycle"] {
    exit(runNativeKeychainLifecycle())
}

do {
    guard CommandLine.arguments == [CommandLine.arguments[0], "--synthetic-probe"] else { throw RelayError.invalidProtocol }
    let data=FileHandle.standardInput.readData(ofLength:2_097_153)
    guard data.count<=2_097_152,let obj=try JSONSerialization.jsonObject(with:data) as? [String:Any],
          obj["synthetic"] as? Bool == true, let action=obj["action"] as? String else { throw RelayError.invalidProtocol }
    func bytes(_ name:String) throws -> Data { try RelayEnvelope.unbase64(obj[name]) }
    var response:[String:Any]=[:]
    if action=="keychain" {
        // Only isolated synthetic entries, never an existing warehouse or key.
        let warehouse=UUID().uuidString.lowercased(),keyID=UUID().uuidString.lowercased()
        let store=try RelayKeychain(warehouseID:warehouse)
        let key=SymmetricKey(size:.bits256).withUnsafeBytes{Data($0)}
        try store.saveNew(key,purpose:.warehouse,keyID:keyID)
        do {
            var checks=try checkNativeKeychainEntry(store,warehouse:warehouse,keyID:keyID,key:key)
            try store.delete(purpose:.warehouse,keyID:keyID)
            try expectStatus(errSecItemNotFound) { _=try store.load(purpose:.warehouse,keyID:keyID) }
            checks["delete_then_missing"]=true
            response["keychain_roundtrip"]=true
            response["native_checks"]=checks
        } catch {
            let failure=error
            do {
                try store.delete(purpose:.warehouse,keyID:keyID)
                try expectStatus(errSecItemNotFound) { _=try store.load(purpose:.warehouse,keyID:keyID) }
            } catch {
                // Only this probe's random identifiers, never the key itself.
                let recovery:[String:Any]=["synthetic_cleanup_required":true,
                    "cleanup_warehouse_id":warehouse,"cleanup_key_id":keyID]
                if let data=try? JSONSerialization.data(withJSONObject:recovery) {
                    FileHandle.standardOutput.write(data)
                }
            }
            throw failure
        }
    } else if action=="canonical" {
        response["canonical"]=RelayEnvelope.base64(try CanonicalJSON.normalize(bytes("raw")))
    } else if action=="ed25519-vector" {
        let key=try Curve25519.Signing.PublicKey(rawRepresentation:bytes("public"))
        guard key.isValidSignature(try bytes("signature"),for:Data()) else { throw RelayError.invalidProtocol }
        response["verified"]=true
    } else if action=="hpke-vector" {
        var recipient=try HPKE.Recipient(privateKey:Curve25519.KeyAgreement.PrivateKey(rawRepresentation:bytes("private")),
              ciphersuite:.Curve25519_SHA256_ChachaPoly,info:bytes("info"),encapsulatedKey:bytes("enc"))
        response["plaintext"]=RelayEnvelope.base64(try recipient.open(bytes("ciphertext"),authenticating:bytes("aad")))
    } else {
        guard let ids=obj["identifiers"] as? [String:String] else { throw RelayError.invalidProtocol }
        let p=try RelayPairing(identifiers:ids,recipientPublic:bytes("recipient_public"),
            devicePublic:bytes("device_public"),receiptPublic:bytes("receipt_public"),revoked:obj["revoked"] as? Bool ?? false)
        switch action {
        case "seal":
            guard let batch=obj["batch"] as? [String:Any] else { throw RelayError.invalidProtocol }
            response["envelope"]=RelayEnvelope.base64(try RelayEnvelope.seal(batch:batch,pairing:p,
                signingKey:Curve25519.Signing.PrivateKey(rawRepresentation:bytes("device_private"))))
        case "open":
            let plain=try RelayEnvelope.open(bytes("envelope"),pairing:p,
                key:Curve25519.KeyAgreement.PrivateKey(rawRepresentation:bytes("recipient_private")))
            response["plaintext"]=RelayEnvelope.base64(try CanonicalJSON.encode(plain))
        case "receipt":
            guard let commit=obj["commit_id"] as? String else { throw RelayError.invalidProtocol }
            response["receipt"]=RelayEnvelope.base64(try RelayEnvelope.signReceipt(bytes("envelope"),pairing:p,
                key:Curve25519.Signing.PrivateKey(rawRepresentation:bytes("receipt_private")),commitID:commit))
        case "verify-receipt":
            try RelayEnvelope.verifyReceipt(bytes("receipt"),envelope:bytes("envelope"),pairing:p)
            response["verified"]=true
        default: throw RelayError.invalidProtocol
        }
    }
    FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject:response))
} catch RelayError.unavailableKeychain(let status) {
    FileHandle.standardError.write(Data("keychain unavailable status=\(status)\n".utf8))
    exit(2)
} catch {
    // Do not print exception descriptions, input, secrets, or plaintext.
    FileHandle.standardError.write(Data("synthetic probe rejected\n".utf8))
    exit(1)
}
