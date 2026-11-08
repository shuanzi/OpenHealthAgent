import XCTest
import Security
import LocalAuthentication
@testable import RelaySecurity
final class RelayKeychainTests: XCTestCase {
    final class Backend: KeychainAccess {
        var status:OSStatus=errSecSuccess
        var value:Data?=Data(repeating:7,count:32)
        var last:[CFString:Any]=[:]
        func add(_ q:[CFString:Any])->OSStatus { last=q;return status }
        func read(_ q:[CFString:Any])->(OSStatus,Data?) { last=q;return(status,value) }
        func delete(_ q:[CFString:Any])->OSStatus { last=q;return status }
    }
    func testNonMigratingNonSynchronizingPurposeAndWarehouseScope() throws {
        let fake=Backend(),warehouse=UUID().uuidString.lowercased(),keyID=UUID().uuidString.lowercased()
        let store=try RelayKeychain(warehouseID:warehouse,backend:fake)
        for purpose in RelayKeyPurpose.allCases {
            try store.saveNew(Data(repeating:1,count:32),purpose:purpose,keyID:keyID)
            XCTAssertEqual(fake.last[kSecAttrAccessible] as? String,kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
            XCTAssertEqual(fake.last[kSecAttrSynchronizable] as? Bool,false)
            XCTAssertEqual(fake.last[kSecUseDataProtectionKeychain] as? Bool,true)
            XCTAssertEqual((fake.last[kSecUseAuthenticationContext] as? LAContext)?.interactionNotAllowed,true)
            XCTAssertEqual(fake.last[kSecAttrService] as? String,"local.openhealthagent.relay.v1."+warehouse)
            XCTAssertEqual(fake.last[kSecAttrAccount] as? String,purpose.rawValue+":"+keyID)
        }
    }
    func testFailClosedUnavailableLockedMissingAndDuplicate() throws {
        let fake=Backend(),store=try RelayKeychain(warehouseID:UUID().uuidString.lowercased(),backend:fake)
        let key=UUID().uuidString.lowercased()
        for status in [errSecMissingEntitlement,errSecInteractionNotAllowed,errSecAuthFailed,errSecItemNotFound,errSecDuplicateItem] {
            fake.status=status
            XCTAssertThrowsError(try store.load(purpose:.warehouse,keyID:key))
            XCTAssertThrowsError(try store.saveNew(Data(repeating:1,count:32),purpose:.warehouse,keyID:key))
        }
        fake.status=errSecSuccess;fake.value=Data(repeating:7,count:31)
        XCTAssertThrowsError(try store.load(purpose:.warehouse,keyID:key))
    }
    func testUnavailableDoesNotReturnCachedKeyAndRecoveryReadsAgain() throws {
        let fake=Backend(),store=try RelayKeychain(warehouseID:UUID().uuidString.lowercased(),backend:fake)
        let keyID=UUID().uuidString.lowercased()
        XCTAssertEqual(try store.load(purpose:.warehouse,keyID:keyID),Data(repeating:7,count:32))
        fake.status=errSecInteractionNotAllowed
        XCTAssertThrowsError(try store.load(purpose:.warehouse,keyID:keyID)) { error in
            guard case RelayError.unavailableKeychain(errSecInteractionNotAllowed)=error else {
                return XCTFail("Keychain denial must propagate without a fallback")
            }
        }
        XCTAssertThrowsError(try store.delete(purpose:.warehouse,keyID:keyID))
        fake.status=errSecSuccess;fake.value=Data(repeating:9,count:32)
        XCTAssertEqual(try store.load(purpose:.warehouse,keyID:keyID),fake.value)
    }
}
