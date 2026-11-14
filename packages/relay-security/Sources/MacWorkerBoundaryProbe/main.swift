// Validation product only. Signed with the worker's restricted entitlements.
import Foundation
import RelaySecurity

do {
    try NativeKeychainGroups.requireWorkerSandbox()
    let data=FileHandle.standardInput.readData(ofLength:8193)
    guard data.count<=8192,let obj=try JSONSerialization.jsonObject(with:data) as? [String:String],
          let warehouse=obj["warehouse_id"],let key=obj["db_key_id"],let workerKey=obj["worker_key_id"],
          let ownerGroup=obj["owner_group"],let dbPath=obj["db_path"],let ownerHelper=obj["owner_helper"],
          let recipientKey=obj["recipient_key_id"] else { throw RelayError.invalidProtocol }
    let own=try RelayKeychain(warehouseID:warehouse,accessGroup:NativeKeychainGroups.group("worker"))
    guard try own.load(purpose:.worker,keyID:workerKey).count==32 else { throw RelayError.invalidProtocol }
    var checks:[String:Bool]=["own_worker_key_available":true]
    do {
        _=try RelayKeychain(warehouseID:warehouse,accessGroup:ownerGroup).load(purpose:.warehouse,keyID:key)
        checks["owner_key_denied"]=false
    } catch RelayError.unavailableKeychain(let status) {
        checks["owner_key_denied"]=status == -34018 || status == -25243 || status == -25300
    }
    if let resultSigningKey = obj["result_signing_key_id"] {
        do {
            _ = try RelayKeychain(warehouseID: warehouse, accessGroup: ownerGroup)
                .load(purpose: .resultSigning, keyID: resultSigningKey)
            checks["result_signing_key_denied"] = false
        } catch RelayError.unavailableKeychain(let status) {
            checks["result_signing_key_denied"] = [-34018,-25243,-25300].contains(status)
        }
    }
    do { _=try Data(contentsOf:URL(fileURLWithPath:dbPath));checks["database_read_denied"]=false }
    catch { checks["database_read_denied"]=true }
    let process=Process();process.executableURL=URL(fileURLWithPath:ownerHelper)
    process.arguments=["--synthetic-keychain-bridge"]
    let input=Pipe(),output=Pipe(),errors=Pipe()
    process.standardInput=input;process.standardOutput=output;process.standardError=errors
    do {
        try process.run()
        let request:[String:Any]=["synthetic":true,"action":"load","warehouse_id":warehouse,"key_id":key,"purpose":"warehouse"]
        input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject:request));try input.fileHandleForWriting.close()
        process.waitUntilExit()
        let out=output.fileHandleForReading.readDataToEndOfFile()
        checks["owner_helper_denied"]=process.terminationStatus != 0 && out.isEmpty
    } catch { checks["owner_helper_denied"]=true }
    // Launch Services does not necessarily inherit a caller's sandbox. Exercise
    // that separate channel with public-key output only, never redirect a secret.
    let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:directory) }
    let requestFile=directory.appendingPathComponent("request"),outFile=directory.appendingPathComponent("out"),errFile=directory.appendingPathComponent("err")
    let publicRequest:[String:Any]=["synthetic":true,"action":"public","warehouse_id":warehouse,"key_id":recipientKey,"purpose":"recipient"]
    try JSONSerialization.data(withJSONObject:publicRequest).write(to:requestFile)
    let launcher=Process();launcher.executableURL=URL(fileURLWithPath:"/usr/bin/open")
    let app=URL(fileURLWithPath:ownerHelper).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    launcher.arguments=["-n","-W","-a",app.path,"--stdin",requestFile.path,"--stdout",outFile.path,"--stderr",errFile.path,"--args","--synthetic-keychain-bridge"]
    let launchOut=Pipe();launcher.standardOutput=launchOut;launcher.standardError=launchOut
    do {
        try launcher.run();launcher.waitUntilExit()
        checks["launch_services_channel_denied"] = !FileManager.default.fileExists(atPath:outFile.path) && !FileManager.default.fileExists(atPath:errFile.path)
    } catch { checks["launch_services_channel_denied"]=true }
    guard checks.count == (obj["result_signing_key_id"] == nil ? 5 : 6),
          checks.values.allSatisfy({$0}) else { throw RelayError.invalidProtocol }
    FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject:checks))
} catch { FileHandle.standardError.write(Data("worker isolation validation failed\n".utf8));exit(1) }
