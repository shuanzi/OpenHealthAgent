import Foundation
import CryptoKit

/// Public identifiers and deterministic aggregates only. No owner key access.
public struct LocalWorkerRequest {
    public let warehouseID:String
    public let keyID:String
    public let origin:String
    public let once:Bool
    public let personal:Bool
    public var scope:String { personal ? "personal" : "rm3synthetic" }

    public init(_ obj:[String:Any], personal:Bool) throws {
        let mode=personal ? "personal" : "synthetic"
        guard Set(obj.keys)==Set([mode,"warehouse_id","key_id","origin","once"]),
              StrictJSON.boolean(obj[mode]) == true, let once=StrictJSON.boolean(obj["once"]),
              let warehouse=obj["warehouse_id"] as? String,let key=obj["key_id"] as? String,
              RelayEnvelope.validUUID(warehouse),RelayEnvelope.validUUID(key),
              let origin=obj["origin"] as? String,let url=URLComponents(string:origin),
              url.scheme=="http",url.host=="127.0.0.1",let port=url.port,(1...65535).contains(port),
              url.path.isEmpty,url.query==nil,url.fragment==nil,url.user==nil,url.password==nil else {
            throw RelayError.invalidProtocol
        }
        warehouseID=warehouse;keyID=key;self.origin=origin;self.once=once;self.personal=personal
    }

    public func result(_ context:[String:Any]) throws -> [String:Any] {
        guard Set(context.keys)==Set(["protocol","allowed_scope","daily_metrics"]),
              context["protocol"] as? String == "oha-local-context-v1",context["allowed_scope"] as? String == "summary",
              let days=context["daily_metrics"] as? [[String:Any]] else { throw RelayError.invalidProtocol }
        let digest=SHA256.hash(data:try CanonicalJSON.encode(context)).map{String(format:"%02x",$0)}.joined()
        return ["protocol":"oha-local-analysis-v1","context_sha256":digest,"processed_days":days.count,
                "message":(personal ? "个人" : "合成")+"聚合数据处理完成；不提供诊断或治疗建议。"]
    }
}
