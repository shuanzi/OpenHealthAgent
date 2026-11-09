// Sandboxed native deterministic worker. No owner helper, DB path or relay key.
import Foundation
import CryptoKit
import RelaySecurity

final class NoRedirect:NSObject,URLSessionTaskDelegate,@unchecked Sendable {
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,
                    newRequest request:URLRequest,completionHandler:@escaping (URLRequest?)->Void) { completionHandler(nil) }
}

struct Worker {
    let origin:String
    let keyID:String
    let keys:RelayKeychain
    let session:URLSession
    init(_ obj:[String:Any]) throws {
        try NativeKeychainGroups.requireWorkerSandbox()
        guard Set(obj.keys)==Set(["synthetic","warehouse_id","key_id","origin","once"]),
              obj["synthetic"] as? Bool == true, obj["once"] is Bool,
              let warehouse=obj["warehouse_id"] as? String,let keyID=obj["key_id"] as? String,
              RelayEnvelope.validUUID(warehouse),RelayEnvelope.validUUID(keyID),
              let origin=obj["origin"] as? String,let url=URLComponents(string:origin),
              url.scheme=="http",url.host=="127.0.0.1",let port=url.port,port>0,
              url.path.isEmpty,url.query==nil,url.fragment==nil,url.user==nil,url.password==nil else { throw RelayError.invalidProtocol }
        self.origin=origin;self.keyID=keyID
        keys=try RelayKeychain(warehouseID:warehouse,accessGroup:NativeKeychainGroups.group("worker"))
        let config=URLSessionConfiguration.ephemeral
        config.urlCache=nil;config.httpCookieStorage=nil;config.urlCredentialStorage=nil
        config.timeoutIntervalForRequest=35;config.timeoutIntervalForResource=35
        config.connectionProxyDictionary=[:]
        session=URLSession(configuration:config,delegate:NoRedirect(),delegateQueue:nil)
    }
    func request(_ path:String,_ body:[String:Any]) async throws -> [String:Any]? {
        let token=try keys.load(purpose:.worker,keyID:keyID)
        var request=URLRequest(url:URL(string:origin+path)!)
        request.httpMethod="POST";request.httpBody=try CanonicalJSON.encode(body)
        request.setValue("Bearer "+RelayEnvelope.base64(token),forHTTPHeaderField:"Authorization")
        request.setValue("application/json",forHTTPHeaderField:"Content-Type")
        let (bytes,response)=try await session.bytes(for:request)
        guard let response=response as? HTTPURLResponse,[200,204].contains(response.statusCode) else { throw RelayError.invalidProtocol }
        var data=Data()
        for try await byte in bytes {
            guard data.count<1_048_576 else { throw RelayError.invalidProtocol }
            data.append(byte)
        }
        if response.statusCode==204 && data.isEmpty { return nil }
        guard let obj=try JSONSerialization.jsonObject(with:data) as? [String:Any] else { throw RelayError.invalidProtocol }
        return obj
    }
    func cycle() async throws -> Bool {
        guard let claim=try await request("/local/v1/tasks/claim",[:]) else { return false }
        guard Set(claim.keys)==Set(["job_id","lease_id","lease_until","context"]),
              let job=claim["job_id"] as? String,let lease=claim["lease_id"] as? String,
              RelayEnvelope.validUUID(job),RelayEnvelope.validUUID(lease),
              let context=claim["context"] as? [String:Any],
              Set(context.keys)==Set(["protocol","allowed_scope","daily_metrics"]),
              context["protocol"] as? String == "oha-local-context-v1",context["allowed_scope"] as? String == "summary",
              let days=context["daily_metrics"] as? [[String:Any]] else { throw RelayError.invalidProtocol }
        let digest=SHA256.hash(data:try CanonicalJSON.encode(context)).map{String(format:"%02x",$0)}.joined()
        let result:[String:Any]=["protocol":"oha-local-analysis-v1","context_sha256":digest,"processed_days":days.count,
                                "message":"合成聚合数据处理完成；不提供诊断或治疗建议。"]
        guard let response=try await request("/local/v1/tasks/"+job+"/complete",["lease_id":lease,"result":result]),
              response["status"] as? String == "ok" else { throw RelayError.invalidProtocol }
        return true
    }
}

do {
    guard CommandLine.arguments.count==3,CommandLine.arguments[1]=="--synthetic-worker",
          let data=CommandLine.arguments[2].data(using:.utf8),data.count<=4096,
          let obj=try JSONSerialization.jsonObject(with:data) as? [String:Any] else { throw RelayError.invalidProtocol }
    // Arguments contain public identifiers only; the token is read in this sandbox.
    let worker=try Worker(obj),once=obj["once"] as? Bool == true
    var failures=0
    while true {
        do {
            let worked=try await worker.cycle();failures=0
            if once { break }
            if !worked { try await Task.sleep(nanoseconds:60_000_000_000) }
        } catch {
            if once { throw error }
            failures=min(9,failures+1)
            try await Task.sleep(nanoseconds:UInt64(min(300,1<<failures))*1_000_000_000)
        }
    }
} catch {
    FileHandle.standardError.write(Data("synthetic worker unavailable\n".utf8));exit(1)
}
