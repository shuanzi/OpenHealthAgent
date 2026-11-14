// Trusted local synthetic host. Secret results use an anonymous pipe to the parent,
// never arguments, environment, files or diagnostic output. No fallback/unlock UI.
import Foundation
import CryptoKit
import RelaySecurity

do {
    guard CommandLine.arguments == [CommandLine.arguments[0], "--synthetic-keychain-bridge"] else {
        throw RelayError.invalidProtocol
    }
    let data=FileHandle.standardInput.readData(ofLength:12289)
    guard data.count<=12288,
          let obj=try JSONSerialization.jsonObject(with:data) as? [String:Any],
          obj["synthetic"] as? Bool == true,
          let action=obj["action"] as? String,
          let warehouse=obj["warehouse_id"] as? String,
          let keyID=obj["key_id"] as? String,
          let name=obj["purpose"] as? String,
          let purpose=RelayKeyPurpose(rawValue:name),
          [.warehouse,.recipient,.receipt,.consumer,.worker,.resultSigning].contains(purpose) else {
        throw RelayError.invalidProtocol
    }
    let fields: Set<String> = ["synthetic","action","warehouse_id","key_id","purpose"]
    guard Set(obj.keys) == (action == "sign" ? fields.union(["payload"]) : fields) else {
        throw RelayError.invalidProtocol
    }
    let group=try NativeKeychainGroups.group(purpose == .worker ? "worker" : "owner")
    let store=try RelayKeychain(warehouseID:warehouse,accessGroup:group)
    var response:[String:Any]=[:]
    switch action {
    case "create":
        let key:Data
        if purpose == .recipient { key=Curve25519.KeyAgreement.PrivateKey().rawRepresentation }
        else if purpose == .receipt || purpose == .resultSigning { key=Curve25519.Signing.PrivateKey().rawRepresentation }
        else { key=SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) } }
        try store.saveNew(key,purpose:purpose,keyID:keyID)
        response["created"]=true
    case "load":
        guard purpose != .resultSigning else { throw RelayError.invalidProtocol }
        response["key"]=RelayEnvelope.base64(try store.load(purpose:purpose,keyID:keyID))
    case "public":
        let key=try store.load(purpose:purpose,keyID:keyID)
        if purpose == .recipient {
            response["public"]=RelayEnvelope.base64(try Curve25519.KeyAgreement.PrivateKey(rawRepresentation:key).publicKey.rawRepresentation)
        } else if purpose == .receipt || purpose == .resultSigning {
            response["public"]=RelayEnvelope.base64(try Curve25519.Signing.PrivateKey(rawRepresentation:key).publicKey.rawRepresentation)
        } else { throw RelayError.invalidProtocol }
    case "sign":
        guard purpose == .resultSigning else { throw RelayError.invalidProtocol }
        let payload = try RelayEnvelope.unbase64(obj["payload"])
        let domain = Data("OHA-RELAY-RESULT-ENVELOPE-v1\n".utf8)
        guard payload.count <= 8192, payload.starts(with: domain) else { throw RelayError.invalidProtocol }
        let body = try CanonicalJSON.object(Data(payload.dropFirst(domain.count)), limit: 8192)
        guard Set(body.keys) == Set(["header","enc","ciphertext"]),
              let header = body["header"] as? [String:Any],
              header["result_signing_key_id"] as? String == keyID,
              header["warehouse_id"] as? String == warehouse else { throw RelayError.invalidProtocol }
        let key = try store.load(purpose: purpose,keyID: keyID)
        response["signature"] = RelayEnvelope.base64(
            try Curve25519.Signing.PrivateKey(rawRepresentation: key).signature(for: payload))
    case "delete":
        try store.delete(purpose:purpose,keyID:keyID)
        response["deleted"]=true
    default:throw RelayError.invalidProtocol
    }
    FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject:response))
} catch RelayError.unavailableKeychain(let status) {
    FileHandle.standardError.write(Data("keychain unavailable status=\(status)\n".utf8))
    exit(2)
} catch {
    FileHandle.standardError.write(Data("synthetic keychain request rejected\n".utf8))
    exit(1)
}
