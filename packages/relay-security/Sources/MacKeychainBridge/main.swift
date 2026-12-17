// Trusted local host. Secret results use an anonymous pipe to the parent,
// never arguments, environment, files or diagnostic output. No fallback/unlock UI.
import Foundation
import CryptoKit
import Darwin
import RelaySecurity

func run(_ data: Data, arguments: [String]) throws -> Data {
    let request=try NativeBridgeRequest(arguments:arguments,data:data)
    try request.validateOutputFileDescriptor(STDOUT_FILENO)
    let warehouse=request.warehouseID,keyID=request.keyID,purpose=request.purpose
    let group=try NativeKeychainGroups.group(purpose == .worker ? "worker" : "owner",scope:request.scope)
    let store=try RelayKeychain(warehouseID:warehouse,accessGroup:group)
    var response:[String:Any]=[:]
    switch request.action {
    case "create":
        let key:Data
        if purpose == .recipient { key=Curve25519.KeyAgreement.PrivateKey().rawRepresentation }
        else if purpose == .receipt || purpose == .resultSigning || purpose == .dailySigning || purpose == .admin { key=Curve25519.Signing.PrivateKey().rawRepresentation }
        else { key=SymmetricKey(size:.bits256).withUnsafeBytes { Data($0) } }
        try store.saveNew(key,purpose:purpose,keyID:keyID)
        response["created"]=true
    case "load":
        response["key"]=RelayEnvelope.base64(try store.load(purpose:purpose,keyID:keyID))
    case "public":
        let key=try store.load(purpose:purpose,keyID:keyID)
        if purpose == .recipient {
            response["public"]=RelayEnvelope.base64(try Curve25519.KeyAgreement.PrivateKey(rawRepresentation:key).publicKey.rawRepresentation)
        } else if purpose == .receipt || purpose == .resultSigning || purpose == .dailySigning || purpose == .admin {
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
    return try request.encodeResponse(response)
}

let arguments = CommandLine.arguments
if arguments.count == 2 && ["--personal-keychain-broker", "--synthetic-keychain-broker"].contains(arguments[1]) {
    let bridgeArguments = [arguments[0], arguments[1].replacingOccurrences(of: "-broker", with: "-bridge")]
    while let line = readLine() {
        let response: Data
        do {
            response = try run(Data(line.utf8), arguments: bridgeArguments)
        } catch RelayError.unavailableKeychain(let status) {
            response = Data("{\"error\":\"keychain_unavailable\",\"status\":\(status)}".utf8)
        } catch {
            response = Data("{\"error\":\"invalid_request\"}".utf8)
        }
        FileHandle.standardOutput.write(response + Data([0x0a]))
        fflush(stdout)
    }
    exit(0)
}

do {
    let data = FileHandle.standardInput.readData(ofLength:1_048_577)
    FileHandle.standardOutput.write(try run(data, arguments: arguments))
} catch RelayError.unavailableKeychain(let status) {
    FileHandle.standardError.write(Data("keychain unavailable status=\(status)\n".utf8))
    exit(2)
} catch {
    let personal=CommandLine.arguments.dropFirst().first=="--personal-keychain-bridge"
    FileHandle.standardError.write(Data((personal ? "personal keychain request rejected\n" : "synthetic keychain request rejected\n").utf8))
    exit(1)
}
