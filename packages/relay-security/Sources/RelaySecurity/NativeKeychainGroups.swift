#if os(macOS)
import Foundation
import Security

public enum NativeKeychainGroups {
    public static func entitlements() throws -> [String:Any] {
        var code:SecCode?
        var staticCode:SecStaticCode?
        var information:CFDictionary?
        guard SecCodeCopySelf(SecCSFlags(),&code)==errSecSuccess,let code=code,
              SecCodeCopyStaticCode(code,SecCSFlags(),&staticCode)==errSecSuccess,let staticCode=staticCode,
              SecCodeCopySigningInformation(staticCode,SecCSFlags(rawValue:kSecCSSigningInformation),&information)==errSecSuccess,
              let info=information as? [String:Any],
              let values=info[kSecCodeInfoEntitlementsDict as String] as? [String:Any] else {
            throw RelayError.invalidProtocol
        }
        return values
    }
    public static func group(_ role:String) throws -> String {
        guard ["owner","worker"].contains(role),
              let groups=try entitlements()["keychain-access-groups"] as? [String] else { throw RelayError.invalidProtocol }
        let selected=groups.filter { $0.hasSuffix(".openhealthagent.rm3synthetic."+role) && !$0.contains("*") }
        guard selected.count==1 else { throw RelayError.invalidProtocol }
        return selected[0]
    }
    public static func requireWorkerSandbox() throws {
        let values=try entitlements()
        let allowed:Set<String>=["com.apple.application-identifier","com.apple.developer.team-identifier",
            "keychain-access-groups","com.apple.security.get-task-allow","com.apple.security.app-sandbox","com.apple.security.network.client"]
        guard Set(values.keys)==allowed,
              let team=values["com.apple.developer.team-identifier"] as? String,
              let appID=values["com.apple.application-identifier"] as? String,
              appID != team+".openhealthagent.rm3synthetic.owner",
              values["com.apple.security.app-sandbox"] as? Bool == true,
              values["com.apple.security.network.client"] as? Bool == true,
              values["com.apple.security.get-task-allow"] as? Bool != true,
              let groups=values["keychain-access-groups"] as? [String],
              groups==[try group("worker")] else { throw RelayError.invalidProtocol }
    }
}
#endif
