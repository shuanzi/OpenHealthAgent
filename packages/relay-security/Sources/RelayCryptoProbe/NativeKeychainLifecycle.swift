// Test-only native lifecycle. Never accepts existing item IDs or real key material.
import Foundation
import CryptoKit
import Security
import CoreGraphics
import IOKit
import RelaySecurity

private func emitLifecycle(_ value: [String: Any]) {
    if let data=try? JSONSerialization.data(withJSONObject:value,options:[.sortedKeys]) {
        FileHandle.standardOutput.write(data + Data([10]))
    }
}

private func lockSnapshot() throws -> (console: Bool, windowServer: Bool) {
    guard let session=CGSessionCopyCurrentDictionary() as? [String:Any],
          session[kCGSessionOnConsoleKey as String] as? Bool == true else {
        throw RelayError.invalidProtocol
    }
    // These are observational macOS test markers, not production authorization.
    // Cross-check the WindowServer session against a fresh IORegistry property.
    let root=IORegistryGetRootEntry(kIOMainPortDefault)
    guard root != 0 else { throw RelayError.invalidProtocol }
    defer { IOObjectRelease(root) }
    guard let value=IORegistryEntryCreateCFProperty(root,"IOConsoleLocked" as CFString,kCFAllocatorDefault,0)?.takeRetainedValue(),
          let locked=value as? Bool else { throw RelayError.invalidProtocol }
    return (locked,session["CGSSessionScreenIsLocked"] as? Bool ?? false)
}

func expectStatus(_ expected: OSStatus, _ operation: () throws -> Void) throws {
    do { try operation() } catch RelayError.unavailableKeychain(let actual) {
        guard actual==expected else { throw RelayError.invalidProtocol }
        return
    }
    throw RelayError.invalidProtocol
}

func checkNativeKeychainEntry(_ s:RelayKeychain, warehouse:String, keyID:String, key:Data) throws -> [String:Bool] {
    var checks=[String:Bool]()
    guard try s.load(purpose:.warehouse,keyID:keyID)==key else { throw RelayError.invalidProtocol }
    checks["roundtrip"]=true
    try expectStatus(errSecDuplicateItem) { try s.saveNew(Data(repeating:0,count:32),purpose:.warehouse,keyID:keyID) }
    guard try s.load(purpose:.warehouse,keyID:keyID)==key else { throw RelayError.invalidProtocol }
    checks["duplicate_did_not_replace"]=true
    try expectStatus(errSecItemNotFound) { _=try s.load(purpose:.warehouse,keyID:UUID().uuidString.lowercased()) }
    checks["wrong_key_id_rejected"]=true
    try expectStatus(errSecItemNotFound) { _=try s.load(purpose:.receipt,keyID:keyID) }
    checks["wrong_purpose_rejected"]=true
    let other=try RelayKeychain(warehouseID:UUID().uuidString.lowercased())
    try expectStatus(errSecItemNotFound) { _=try other.load(purpose:.warehouse,keyID:keyID) }
    checks["new_warehouse_isolated"]=true
    let query:[CFString:Any]=[
        kSecClass:kSecClassGenericPassword,kSecUseDataProtectionKeychain:true,kSecAttrSynchronizable:false,
        kSecAttrService:"local.openhealthagent.relay.v1."+warehouse,kSecAttrAccount:"warehouse:"+keyID,
        kSecReturnAttributes:true,kSecMatchLimit:kSecMatchLimitOne
    ]
    var attributes:CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary,&attributes)==errSecSuccess,
          let attrs=attributes as? [String:Any],
          attrs[kSecAttrAccessible as String] as? String == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String else {
        throw RelayError.invalidProtocol
    }
    checks["non_sync_this_device_only_attributes"]=true
    return checks
}

func runNativeKeychainLifecycle() -> Int32 {
    let warehouse=UUID().uuidString.lowercased(), keyID=UUID().uuidString.lowercased()
    var created=false, cleaned=false, lockedDenied=false, restored=false
    var checks=[String:Bool](), failure=""
    var store:RelayKeychain?
    var samples=0, maxSampleGap:TimeInterval=0
    // Emit before creating anything, so an interrupted manual experiment still
    // has the nonsecret identifiers needed for narrowly targeted cleanup.
    emitLifecycle(["event":"synthetic_item_scope","cleanup_warehouse_id":warehouse,"cleanup_key_id":keyID])
    do {
        let initial=try lockSnapshot()
        guard !initial.console && !initial.windowServer else { throw RelayError.invalidProtocol }
        let key=SymmetricKey(size:.bits256).withUnsafeBytes{Data($0)}
        let s=try RelayKeychain(warehouseID:warehouse);store=s
        try s.saveNew(key,purpose:.warehouse,keyID:keyID);created=true
        checks=try checkNativeKeychainEntry(s,warehouse:warehouse,keyID:keyID,key:key)
        emitLifecycle(["event":"ready_for_manual_lock","checks":checks,"deadline_seconds":600])
        let deadline=ProcessInfo.processInfo.systemUptime+600
        var lockedReadCount=0, observedLocked=false
        var lastSample=ProcessInfo.processInfo.systemUptime, lastState=""
        while ProcessInfo.processInfo.systemUptime<deadline {
            let now=ProcessInfo.processInfo.systemUptime
            maxSampleGap=max(maxSampleGap,now-lastSample);lastSample=now;samples+=1
            let before=try lockSnapshot()
            let state="\(before.console)/\(before.windowServer)"
            if state != lastState {
                emitLifecycle(["event":"lock_observation","console_locked":before.console,
                               "window_server_locked":before.windowServer,"sample":samples])
                lastState=state
            }
            if before.console && before.windowServer {
                var sampleFailure=""
                do {
                    _=try s.load(purpose:.warehouse,keyID:keyID)
                    sampleFailure="read_succeeded_while_screen_locked"
                } catch RelayError.unavailableKeychain(let status) {
                    if status != errSecInteractionNotAllowed { sampleFailure="unexpected_locked_keychain_status" }
                }
                // Discard a sample if an unlock raced the read. It cannot prove lock refusal.
                let after=try lockSnapshot()
                if after.console && after.windowServer {
                    observedLocked=true
                    if sampleFailure.isEmpty { lockedReadCount+=1 }
                    if failure.isEmpty && !sampleFailure.isEmpty {
                        failure=sampleFailure
                        emitLifecycle(["event":"lock_check_failed","reason":failure])
                    }
                    if lockedReadCount>=3 && !lockedDenied {
                        lockedDenied=true
                        emitLifecycle(["event":"locked_reads_denied","reads":lockedReadCount,"status":errSecInteractionNotAllowed])
                    }
                }
            } else if !before.console && !before.windowServer && observedLocked && (lockedDenied || !failure.isEmpty) {
                guard try s.load(purpose:.warehouse,keyID:keyID)==key else { throw RelayError.invalidProtocol }
                restored=true
                emitLifecycle(["event":"unlocked_read_restored"])
                break
            }
            // Service framework callbacks as well as sampling. Record gaps so a
            // suspended process cannot silently claim it observed a lock cycle.
            RunLoop.current.run(until:Date(timeIntervalSinceNow:0.25))
        }
        if !lockedDenied || !restored { if failure.isEmpty { failure="lock_or_recovery_not_observed_before_deadline" } }
    } catch RelayError.unavailableKeychain(let status) {
        failure="keychain_status_\(status)"
    } catch { failure="native_lifecycle_check_failed" }
    if created, let s=store {
        do {
            try s.delete(purpose:.warehouse,keyID:keyID)
            try expectStatus(errSecItemNotFound) { _=try s.load(purpose:.warehouse,keyID:keyID) }
            cleaned=true
        } catch { if failure.isEmpty { failure="synthetic_item_cleanup_failed" } }
    }
    let passed=failure.isEmpty && checks.count==6 && lockedDenied && restored && cleaned
    let incomplete=failure=="lock_or_recovery_not_observed_before_deadline"
    var result:[String:Any]=["event":"result","screen_lock_experiment":passed ? "PASS":(incomplete && cleaned ? "NOT_OBSERVED":"FAIL"),"checks":checks,
        "locked_reads_denied":lockedDenied,"unlocked_read_restored":restored,
        "delete_then_missing":cleaned,"failure":failure,"synthetic_only":true,
        "samples":samples,"max_sample_gap_seconds":maxSampleGap]
    if created && !cleaned {
        // Only random synthetic identifiers for targeted recovery; never a key value.
        result["cleanup_warehouse_id"]=warehouse;result["cleanup_key_id"]=keyID
    }
    emitLifecycle(result)
    return passed ? 0:(incomplete && cleaned ? 2:1)
}
