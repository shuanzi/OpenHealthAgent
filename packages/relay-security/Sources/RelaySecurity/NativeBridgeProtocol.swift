import Foundation
import CoreFoundation
import Darwin

public enum StrictJSON {
    /// Foundation also bridges NSNumber(0/1) to Bool; only CFBoolean is JSON bool.
    public static func boolean(_ value:Any?) -> Bool? {
        guard let value=value as? NSNumber, CFGetTypeID(value)==CFBooleanGetTypeID() else { return nil }
        return value.boolValue
    }
}

/// The signed helper's pipe grammar, validated before any Keychain access.
public struct NativeBridgeRequest {
    public let scope:String
    public let action:String
    public let warehouseID:String
    public let keyID:String
    public let purpose:RelayKeyPurpose
    public let payload:Data?

    /// Private key loads may leave this process only through an anonymous pipe.
    public func validateOutputFileDescriptor(_ fd:Int32) throws {
        guard action=="load" else { return }
        var info=stat()
        guard fstat(fd,&info)==0, (info.st_mode & mode_t(S_IFMT))==mode_t(S_IFIFO) else {
            throw RelayError.invalidProtocol
        }
    }

    public init(arguments:[String], data:Data) throws {
        guard arguments.count==2,
              ["--synthetic-keychain-bridge","--personal-keychain-bridge"].contains(arguments[1]),
              data.count<=12288,
              let obj=try JSONSerialization.jsonObject(with:data) as? [String:Any] else { throw RelayError.invalidProtocol }
        let personal=arguments[1]=="--personal-keychain-bridge"
        let mode=personal ? "personal" : "synthetic"
        let fields:Set<String>=[mode,"action","warehouse_id","key_id","purpose"]
        guard StrictJSON.boolean(obj[mode])==true,
              let action=obj["action"] as? String,["create","load","delete","public","sign"].contains(action),
              Set(obj.keys)==(action=="sign" ? fields.union(["payload"]) : fields),
              let warehouse=obj["warehouse_id"] as? String,RelayEnvelope.validUUID(warehouse),
              let key=obj["key_id"] as? String,RelayEnvelope.validUUID(key),
              let name=obj["purpose"] as? String,let purpose=RelayKeyPurpose(rawValue:name),
              [.warehouse,.recipient,.receipt,.consumer,.worker,.resultSigning,.admin].contains(purpose),
              !(action=="load" && purpose == .resultSigning),
              !(action=="public" && ![.recipient,.receipt,.resultSigning,.admin].contains(purpose)) else { throw RelayError.invalidProtocol }
        if action=="sign" {
            guard purpose == .resultSigning || purpose == .admin else { throw RelayError.invalidProtocol }
            let payload=try RelayEnvelope.unbase64(obj["payload"])
            let domain=Data((purpose == .admin ? "OHA-RELAY-ADMIN-v1\n" : "OHA-RELAY-RESULT-ENVELOPE-v1\n").utf8)
            guard payload.count<=8192,payload.starts(with:domain) else { throw RelayError.invalidProtocol }
            let body=try CanonicalJSON.object(Data(payload.dropFirst(domain.count)),limit:8192)
            if purpose == .admin {
                guard body["warehouse_id"] as? String == warehouse,
                      body["protocol"] as? String == "oha-relay-admin-v1" else { throw RelayError.invalidProtocol }
            } else {
                guard Set(body.keys)==Set(["header","enc","ciphertext"]),let header=body["header"] as? [String:Any],
                      header["result_signing_key_id"] as? String==key,header["warehouse_id"] as? String==warehouse else {
                    throw RelayError.invalidProtocol
                }
            }
            self.payload=payload
        } else { payload=nil }
        scope=personal ? "personal" : "rm3synthetic"
        self.action=action;warehouseID=warehouse;keyID=key;self.purpose=purpose
    }

    /// Exactly one bounded stdout object, no diagnostic or extra secret fields.
    public func encodeResponse(_ response:[String:Any]) throws -> Data {
        switch action {
        case "create","delete":
            let field=action=="create" ? "created" : "deleted"
            guard Set(response.keys)==[field],StrictJSON.boolean(response[field])==true else { throw RelayError.invalidProtocol }
        case "load","public","sign":
            let field=action=="load" ? "key" : (action=="public" ? "public" : "signature")
            guard Set(response.keys)==[field],try RelayEnvelope.unbase64(response[field]).count==(action=="sign" ? 64 : 32) else {
                throw RelayError.invalidProtocol
            }
        default:throw RelayError.invalidProtocol
        }
        let raw=try JSONSerialization.data(withJSONObject:response)
        guard raw.count<=4096 else { throw RelayError.invalidProtocol }
        return raw
    }
}
