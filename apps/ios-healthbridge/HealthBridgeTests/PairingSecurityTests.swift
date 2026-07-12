import Foundation
import Security
import XCTest
@testable import HealthBridge

final class PairingSecurityTests: XCTestCase {
    func testLocalServerURLValidatorAllowsHTTPOnlyForDirectLocalHosts() {
        XCTAssertNotNil(LocalServerURLValidator.validate("http://192.168.1.20:8787"))
        XCTAssertNotNil(LocalServerURLValidator.validate("http://health-mac.local:8787"))
        XCTAssertNil(LocalServerURLValidator.validate("http://health-mac.example.ts.net:8787"))
        XCTAssertNotNil(LocalServerURLValidator.validate("https://health-mac.example.ts.net:8787"))
        XCTAssertNil(LocalServerURLValidator.validate("https://api.example.com"))
    }

    func testPairingStorePersistsOnlyServerURLAndDeviceID() throws {
        let suiteName = "PairingSecurityTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = PairingStore(userDefaults: defaults)
        let configuration = PairingConfiguration(
            serverURL: try XCTUnwrap(URL(string: "https://health-mac.local:8443")),
            deviceID: "iphone-1"
        )

        try store.save(configuration)

        XCTAssertEqual(store.load(), configuration)
        let domain = try XCTUnwrap(defaults.persistentDomain(forName: suiteName))
        XCTAssertEqual(domain.count, 2)
        XCTAssertEqual(
            Set(domain.values.compactMap { $0 as? String }),
            Set([configuration.serverURL.absoluteString, configuration.deviceID])
        )
        XCTAssertFalse(String(describing: domain).contains("device-secret"))
    }

    func testPairingStoreFailsClosedForIncompletePersistedConfigurationAndClearsBothValues() throws {
        let suiteName = "PairingSecurityTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = PairingStore(userDefaults: defaults)
        let configuration = PairingConfiguration(
            serverURL: try XCTUnwrap(URL(string: "http://127.0.0.1:8000")),
            deviceID: "iphone-1"
        )
        try store.save(configuration)
        store.clear()

        XCTAssertNil(store.load())

        defaults.set("http://127.0.0.1:8000", forKey: "pairing.serverURL")
        XCTAssertNil(store.load())
    }

    func testPairingStoreRejectsInvalidServerURLsBeforeWritingEitherKey() throws {
        let suiteName = "PairingSecurityTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = PairingStore(userDefaults: defaults)
        let invalidURLs = [
            "https://example.com",
            "http://user:password@127.0.0.1",
            "http://127.0.0.1/#fragment",
        ]

        for rawURL in invalidURLs {
            let configuration = PairingConfiguration(
                serverURL: try XCTUnwrap(URL(string: rawURL)),
                deviceID: "invalid-device"
            )

            XCTAssertThrowsError(try store.save(configuration)) { error in
                XCTAssertEqual(error as? PairingStoreError, .invalidServerURL)
            }
            XCTAssertNil(defaults.persistentDomain(forName: suiteName))
        }
    }

    func testPairingStoreInvalidSaveDoesNotOverwriteExistingValidConfiguration() throws {
        let suiteName = "PairingSecurityTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = PairingStore(userDefaults: defaults)
        let original = PairingConfiguration(
            serverURL: try XCTUnwrap(URL(string: "https://health-mac.local:8443")),
            deviceID: "iphone-1"
        )
        try store.save(original)
        let invalid = PairingConfiguration(
            serverURL: try XCTUnwrap(URL(string: "https://example.com")),
            deviceID: "attacker-device"
        )

        XCTAssertThrowsError(try store.save(invalid)) { error in
            XCTAssertEqual(error as? PairingStoreError, .invalidServerURL)
        }

        XCTAssertEqual(store.load(), original)
        let domain = try XCTUnwrap(defaults.persistentDomain(forName: suiteName))
        XCTAssertFalse(String(describing: domain).contains("example.com"))
        XCTAssertFalse(String(describing: domain).contains("attacker-device"))
    }

    func testKeychainSecretStoreRoundTripsUpdatesAndDeletesSecretUsingDeviceOnlyAccessibility() throws {
        let service = "PairingSecurityTests.\(UUID().uuidString)"
        let deviceID = "iphone-1"
        let store = KeychainSecretStore(service: service)
        defer { try? store.delete(for: deviceID) }

        try store.save(Data("first-secret".utf8), for: deviceID)
        XCTAssertEqual(try store.load(for: deviceID), Data("first-secret".utf8))

        try store.save(Data("replacement-secret".utf8), for: deviceID)
        XCTAssertEqual(try store.load(for: deviceID), Data("replacement-secret".utf8))

        var result: CFTypeRef?
        let status = SecItemCopyMatching(
            [
                kSecClass: kSecClassGenericPassword,
                kSecAttrService: service,
                kSecAttrAccount: deviceID,
                kSecReturnAttributes: true,
                kSecMatchLimit: kSecMatchLimitOne,
            ] as CFDictionary,
            &result
        )
        XCTAssertEqual(status, errSecSuccess)
        let attributes = try XCTUnwrap(result as? [CFString: Any])
        XCTAssertEqual(
            attributes[kSecAttrAccessible] as? String,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String
        )

        try store.delete(for: deviceID)
        XCTAssertNil(try store.load(for: deviceID))
    }

    func testLocalServerURLValidatorAllowsOnlyExplicitLocalHostClasses() {
        let allowed = [
            "http://localhost:8000",
            "http://127.0.0.1:1",
            "http://127.0.0.1:8000",
            "http://127.0.0.1:65535",
            "https://10.0.0.1",
            "https://172.16.0.1",
            "https://172.31.255.255",
            "https://192.168.255.255",
            "http://[::1]:8000",
            "https://[fc00::1]",
            "https://[fdff:ffff::1]",
            "http://[fe80::1]",
            "http://[febf::1]",
            "http://[fe80::1%25en0]",
            "https://health-mac.local:8443",
            "https://health-mac.tailnet.ts.net",
        ]

        for rawURL in allowed {
            XCTAssertNotNil(
                LocalServerURLValidator.validate(rawURL),
                "Expected local URL to be accepted: \(rawURL)"
            )
        }
    }

    func testLocalServerURLValidatorRejectsSchemesCredentialsFragmentsPublicAndSpoofedHosts() {
        let denied = [
            "ftp://127.0.0.1",
            "file:///tmp/health",
            "http://user:password@127.0.0.1",
            "http://127.0.0.1/#fragment",
            "https://example.com",
            "https://8.8.8.8",
            "https://[2001:db8::1]",
            "https://local",
            "https://ts.net",
            "https://health-mac.local.example.com",
            "https://health-mac.ts.net.example.com",
            "https://health-mac.local.evil",
            "https://health-mac.ts.net.evil",
        ]

        for rawURL in denied {
            XCTAssertNil(
                LocalServerURLValidator.validate(rawURL),
                "Expected non-local URL to be rejected: \(rawURL)"
            )
        }
    }

    func testLocalServerURLValidatorRejectsMalformedOrAmbiguousIPAddressHosts() {
        let denied = [
            "http://192.168.1",
            "http://192.168.1.256",
            "http://192.168.1.1.example.com",
            "http://0177.0.0.1",
            "http://0x7f.0.0.1",
            "http://2130706433",
            "http://[fd00::1",
            "http://fd00::1",
            "http://[gggg::1]",
            "http://127.0.0.1:999999999999999999999",
            "http://127.0.0.1:0",
            "http://127.0.0.1:65536",
            "http://127.0.0.1:",
            "http://127.0.0.1:abc",
            "http://[fe80::1%en0]",
            "http://",
            "not a URL",
        ]

        for rawURL in denied {
            XCTAssertNil(
                LocalServerURLValidator.validate(rawURL),
                "Expected malformed host to be rejected: \(rawURL)"
            )
        }
    }

    func testHMACSignerMatchesPythonGoldenVectorsAndCanonicalizesMethodToUppercase() {
        let postSignature = HMACSigner.sign(
            method: "POST",
            requestTarget: "/api/v1/mobile/ingest-batch",
            timestamp: 1_700_000_000,
            body: Data("{\"a\":1}".utf8),
            secret: Data("device-secret".utf8)
        )
        XCTAssertEqual(
            postSignature,
            "ffb599d014cf27182b69444a19fd8f7e0b484baecd480a1029e39d5d8031a0da"
        )
        XCTAssertEqual(
            HMACSigner.sign(
                method: "post",
                requestTarget: "/api/v1/mobile/ingest-batch",
                timestamp: 1_700_000_000,
                body: Data("{\"a\":1}".utf8),
                secret: Data("device-secret".utf8)
            ),
            postSignature
        )
        XCTAssertEqual(
            HMACSigner.sign(
                method: "GET",
                requestTarget: "/api/v1/mobile/sync-status?device_id=iphone-1",
                timestamp: 1_700_000_000,
                body: Data(),
                secret: Data("device-secret".utf8)
            ),
            "783ed0e37b1bea12ede2a452bd4b2baa9c2315deb870eba9a8ba0953180fcf91"
        )
    }
}
