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
              data.count<=1_048_576,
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
              [.warehouse,.recipient,.receipt,.consumer,.worker,.resultSigning,.dailySigning,.admin].contains(purpose),
              purpose == .dailySigning || data.count <= 12288,
              !(action=="load" && [.resultSigning,.dailySigning].contains(purpose)),
              !(action=="public" && ![.recipient,.receipt,.resultSigning,.dailySigning,.admin].contains(purpose)) else { throw RelayError.invalidProtocol }
        if action=="sign" {
            guard [.resultSigning,.dailySigning,.admin].contains(purpose) else { throw RelayError.invalidProtocol }
            let payload=try RelayEnvelope.unbase64(obj["payload"])
            guard payload.count <= (purpose == .dailySigning ? 704 * 1024 : 8192) else { throw RelayError.invalidProtocol }
            if purpose == .admin {
                try Self.validateAdminPayload(payload, warehouse: warehouse, key: key)
            } else if purpose == .dailySigning {
                let domain = Data("OHA-DAILY-ENVELOPE-v1\n".utf8)
                guard payload.starts(with: domain) else { throw RelayError.invalidProtocol }
                let body = try CanonicalJSON.object(Data(payload.dropFirst(domain.count)), limit: 704 * 1024)
                guard Set(body.keys) == Set(["header", "enc", "ciphertext"]),
                      let header = body["header"] as? [String: Any],
                      header["protocol"] as? String == "oha-daily-v1",
                      header["daily_signing_key_id"] as? String == key,
                      header["warehouse_id"] as? String == warehouse else { throw RelayError.invalidProtocol }
            } else {
                let domain = Data("OHA-RELAY-RESULT-ENVELOPE-v1\n".utf8)
                guard payload.starts(with: domain) else { throw RelayError.invalidProtocol }
                let body = try CanonicalJSON.object(Data(payload.dropFirst(domain.count)), limit: 8192)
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

    private static func validateAdminPayload(_ payload: Data, warehouse: String, key: String) throws {
        let relayDomain = Data("OHA-RELAY-ADMIN-v1\n".utf8)
        if payload.starts(with: relayDomain) {
            let body = try CanonicalJSON.object(Data(payload.dropFirst(relayDomain.count)), limit: 8192)
            try validateRelayCommand(body, warehouse: warehouse, key: key)
            return
        }

        let dailyDomain = Data("OHA-DAILY-ADMIN-v1\n".utf8)
        if payload.starts(with: dailyDomain) {
            let body = try CanonicalJSON.object(Data(payload.dropFirst(dailyDomain.count)), limit: 8192)
            var ids: Set<String> = ["request_id", "nonce", "warehouse_id", "device_id", "pairing_epoch", "grant_id"]
            var fields: Set<String> = ["protocol", "action", "issued_at", "policy_version"]
            guard body["protocol"] as? String == "oha-daily-admin-v1",
                  body["warehouse_id"] as? String == warehouse,
                  let action = body["action"] as? String, ["enable", "restrict", "revoke"].contains(action),
                  validInteger(body["issued_at"]), validInteger(body["policy_version"]),
                  (body["policy_version"] as? NSNumber)?.int64Value ?? 0 > 0 else { throw RelayError.invalidProtocol }
            if action == "enable" {
                ids.formUnion(["daily_signing_key_id", "daily_recipient_key_id"])
                fields.insert("daily_signing_public")
                try SigningPublicKeyPolicy.validate(RelayEnvelope.unbase64(body["daily_signing_public"], length: 32))
            }
            guard Set(body.keys) == ids.union(fields), ids.allSatisfy({ validUUID(body[$0]) }) else {
                throw RelayError.invalidProtocol
            }
            return
        }

        let activationDomain = Data("OHA-FAMILY-ACTIVATE-v1\n".utf8)
        guard payload.starts(with: activationDomain) else { throw RelayError.invalidProtocol }
        let body = try CanonicalJSON.object(Data(payload.dropFirst(activationDomain.count)), limit: 8192)
        let ids: Set<String> = ["device_id", "invite_id", "mailbox_id", "pairing_epoch", "warehouse_id"]
        guard Set(body.keys) == ids.union(["response_sha256"]),
              body["warehouse_id"] as? String == warehouse,
              ids.allSatisfy({ validUUID(body[$0]) }),
              validDigest(body["response_sha256"]) else {
            throw RelayError.invalidProtocol
        }
    }

    private static func validateRelayCommand(_ body: [String: Any], warehouse: String, key: String) throws {
        guard body["warehouse_id"] as? String == warehouse,
              body["protocol"] as? String == "oha-relay-admin-v1",
              let action = body["action"] as? String,
              validInteger(body["issued_at"]) else { throw RelayError.invalidProtocol }
        var ids: Set<String> = ["request_id", "nonce", "warehouse_id"]
        var fields: Set<String> = ["protocol", "action", "issued_at"]
        switch action {
        case "status":
            break
        case "create_mailbox":
            ids.insert("mailbox_id")
            fields.formUnion(["submit_token_sha256", "expires_at"])
            guard validDigest(body["submit_token_sha256"]), validInteger(body["expires_at"]) else {
                throw RelayError.invalidProtocol
            }
        case "read_mailbox":
            ids.insert("mailbox_id")
        case "complete_mailbox":
            ids.formUnion(["mailbox_id", "device_id", "pairing_epoch", "admin_key_id"])
            fields.formUnion(["response_sha256", "activation_signature"])
            guard body["admin_key_id"] as? String == key, validDigest(body["response_sha256"]) else {
                throw RelayError.invalidProtocol
            }
            _ = try RelayEnvelope.unbase64(body["activation_signature"], length: 64)
        case "enroll":
            ids.formUnion(["device_id", "pairing_epoch", "device_signing_key_id", "upload_principal_id", "upload_key_id"])
            fields.formUnion(["device_signing_public", "upload_secret"])
            try SigningPublicKeyPolicy.validate(RelayEnvelope.unbase64(body["device_signing_public"], length: 32))
            _ = try RelayEnvelope.unbase64(body["upload_secret"], length: 32)
        case "revoke":
            ids.formUnion(["device_id", "pairing_epoch"])
        default:
            throw RelayError.invalidProtocol
        }
        guard Set(body.keys) == fields.union(ids), ids.allSatisfy({ validUUID(body[$0]) }) else {
            throw RelayError.invalidProtocol
        }
    }

    private static func validUUID(_ value: Any?) -> Bool {
        guard let value = value as? String else { return false }
        return RelayEnvelope.validUUID(value)
    }

    private static func validDigest(_ value: Any?) -> Bool {
        guard let value = value as? String else { return false }
        return value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func validInteger(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber, StrictJSON.boolean(number) == nil else { return false }
        let integer = number.doubleValue
        return abs(integer) <= 9_007_199_254_740_991 && integer == integer.rounded()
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
