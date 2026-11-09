// Validation-only system power observer. No lock control, keys or health data.
import AppKit
import Darwin
import Foundation

var timebase=mach_timebase_info_data_t()
mach_timebase_info(&timebase)
func record(_ event:String) {
    let value:[String:Any]=["event":event,"unix_time":Date().timeIntervalSince1970,
        "absolute_ticks":mach_absolute_time(),"continuous_ticks":mach_continuous_time(),
        "numer":timebase.numer,"denom":timebase.denom]
    if let data=try? JSONSerialization.data(withJSONObject:value) {
        FileHandle.standardOutput.write(data+Data([10]))
    }
}
let center=NSWorkspace.shared.notificationCenter
let sleeping=center.addObserver(forName:NSWorkspace.willSleepNotification,object:nil,queue:.main) { _ in record("will_sleep") }
let waking=center.addObserver(forName:NSWorkspace.didWakeNotification,object:nil,queue:.main) { _ in record("did_wake") }
record("ready")
RunLoop.main.run()
