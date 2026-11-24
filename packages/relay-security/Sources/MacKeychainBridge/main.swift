// Trusted local host. Secret results use an anonymous pipe to the parent,
// never arguments, environment, files or diagnostic output. No fallback/unlock UI.
import Foundation
import CryptoKit
import Darwin
import RelaySecurity

do {
    let data=FileHandle.standardInput.readData(ofLength:12289)
    let request=try NativeBridgeRequest(arguments:CommandLine.arguments,data:data)
    try request.validateOutputFileDescriptor(STDOUT_FILENO)
    let warehouse=request.warehouseID,keyID=request.keyID,purpose=request.purpose
    let group=try NativeKeychainGroups.group(purpose == .worker ? "worker" : "owner",scope:request.scope)
    let store=try RelayKeychain(warehouseID:warehouse,accessGroup:group)
    var response:[String:Any]=[:]
    switch request.action {
    case "create":
        let key:Data
        if purpose == .recipient { key=Curve25519.KeyAgreement.PrivateKey().rawRepresentation }
        else if purpose == .receipt || purpose == .resultSigning { key=Curve25519.Signing.PrivateKey().rawRepresentation }
        else { key=SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) } }
        try store.saveNew(key,purpose:purpose,keyID:keyID)
        response["created"]=true
    case "load":
        response["key"]=RelayEnvelope.base64(try store.load(purpose:purpose,keyID:keyID))
    case "public":
        let key=try store.load(purpose:purpose,keyID:keyID)
        if purpose == .recipient {
            response["public"]=RelayEnvelope.base64(try Curve25519.KeyAgreement.PrivateKey(rawRepresentation:key).publicKey.rawRepresentation)
        } else if purpose == .receipt || purpose == .resultSigning {
            response["public"]=RelayEnvelope.base64(try Curve25519.Signing.PrivateKey(rawRepresentation:key).publicKey.rawRepresentation)
        } else { throw RelayError.invalidProtocol }
    case "sign":
        guard let payload=request.payload else { throw RelayError.invalidProtocol }
        let key = try store.load(purpose: purpose,keyID: keyID)
        response["signature"] = RelayEnvelope.base64(
            try Curve25519.Signing.PrivateKey(rawRepresentation: key).signature(for: payload))
    case "delete":
        try store.delete(purpose:purpose,keyID:keyID)
        response["deleted"]=true
    default:throw RelayError.invalidProtocol
    }
    FileHandle.standardOutput.write(try request.encodeResponse(response))
} catch RelayError.unavailableKeychain(let status) {
    FileHandle.standardError.write(Data("keychain unavailable status=\(status)\n".utf8))
    exit(2)
} catch {
    let personal=CommandLine.arguments.dropFirst().first=="--personal-keychain-bridge"
    FileHandle.standardError.write(Data((personal ? "personal keychain request rejected\n" : "synthetic keychain request rejected\n").utf8))
    exit(1)
}
