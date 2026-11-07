import Foundation
import Security
import XCTest
@testable import HealthBridge

final class PairingSecurityTests: XCTestCase {
    func testDeviceChangeIsRejectedWhileRealOutboxHasPendingBatch() async throws {
        let fixture = try await makeCommitterFixture(deviceID: "old-device", pending: true)
        defer { fixture.cleanup() }

        do {
            try await fixture.committer.commit(
                PairingConfiguration(
                    serverURL: URL(string: "http://192.168.1.21:8000")!,
                    deviceID: "new-device"
                ),
                secret: Data("new-secret".utf8)
            )
            XCTFail("Expected pending outbox to block device change")
        } catch {
            XCTAssertEqual(error as? SecurePairingCommitError, .pendingOutboxForPreviousDevice)
        }
        XCTAssertEqual(fixture.pairingStore.load()?.deviceID, "old-device")
        XCTAssertEqual(try fixture.secretStore.load(for: "old-device"), Data("old-secret".utf8))
        XCTAssertNil(try fixture.secretStore.load(for: "new-device"))
    }

    func testDeviceChangeIsRejectedWhileRealOutboxHasFailedBatch() async throws {
        let fixture = try await makeCommitterFixture(
            deviceID: "old-device",
            pending: true,
            failed: true
        )
        defer { fixture.cleanup() }

        do {
            try await fixture.committer.commit(
                PairingConfiguration(
                    serverURL: URL(string: "http://192.168.1.21:8000")!,
                    deviceID: "new-device"
                ),
                secret: Data("new-secret".utf8)
            )
            XCTFail("Expected failed outbox to block device change")
        } catch {
            XCTAssertEqual(error as? SecurePairingCommitError, .pendingOutboxForPreviousDevice)
        }
        XCTAssertEqual(fixture.pairingStore.load()?.deviceID, "old-device")
        XCTAssertEqual(try fixture.secretStore.load(for: "old-device"), Data("old-secret".utf8))
        XCTAssertNil(try fixture.secretStore.load(for: "new-device"))
    }

    func testSameDeviceServerAndSecretUpdateIsAllowedWithPendingOutbox() async throws {
        let fixture = try await makeCommitterFixture(deviceID: "old-device", pending: true)
        defer { fixture.cleanup() }

        try await fixture.committer.commit(
            PairingConfiguration(
                serverURL: URL(string: "http://192.168.1.22:8000")!,
                deviceID: "old-device"
            ),
            secret: Data("updated-secret".utf8)
        )

        XCTAssertEqual(fixture.pairingStore.load()?.serverURL.host, "192.168.1.22")
        XCTAssertEqual(try fixture.secretStore.load(for: "old-device"), Data("updated-secret".utf8))
    }

    func testDeviceChangeWithEmptyOutboxDeletesOldSecret() async throws {
        let fixture = try await makeCommitterFixture(deviceID: "old-device", pending: false)
        defer { fixture.cleanup() }

        try await fixture.committer.commit(
            PairingConfiguration(
                serverURL: URL(string: "http://192.168.1.23:8000")!,
                deviceID: "new-device"
            ),
            secret: Data("new-secret".utf8)
        )

        XCTAssertEqual(fixture.pairingStore.load()?.deviceID, "new-device")
        XCTAssertNil(try fixture.secretStore.load(for: "old-device"))
        XCTAssertEqual(try fixture.secretStore.load(for: "new-device"), Data("new-secret".utf8))
    }

    func testSecretCommitFailureLeavesExistingPairingAndSecretConsistent() async throws {
        let fixture = try await makeCommitterFixture(deviceID: "old-device", pending: false)
        defer { fixture.cleanup() }
        fixture.secretStore.failSaveForDeviceID = "new-device"

        do {
            try await fixture.committer.commit(
                PairingConfiguration(
                    serverURL: URL(string: "http://192.168.1.24:8000")!,
                    deviceID: "new-device"
                ),
                secret: Data("new-secret".utf8)
            )
            XCTFail("Expected injected secret failure")
        } catch {
            XCTAssertEqual(error as? PairingSecretFixtureError, .saveFailed)
        }

        XCTAssertEqual(fixture.pairingStore.load()?.deviceID, "old-device")
        XCTAssertEqual(try fixture.secretStore.load(for: "old-device"), Data("old-secret".utf8))
        XCTAssertNil(try fixture.secretStore.load(for: "new-device"))
    }

    func testOldSecretDeletionFailureRollsBackNewPairingAndSecret() async throws {
        let fixture = try await makeCommitterFixture(deviceID: "old-device", pending: false)
        defer { fixture.cleanup() }
        fixture.secretStore.failDeleteForDeviceID = "old-device"

        do {
            try await fixture.committer.commit(
                PairingConfiguration(
                    serverURL: URL(string: "http://192.168.1.26:8000")!,
                    deviceID: "new-device"
                ),
                secret: Data("new-secret".utf8)
            )
            XCTFail("Expected injected delete failure")
        } catch {
            XCTAssertEqual(error as? PairingSecretFixtureError, .deleteFailed)
        }

        XCTAssertEqual(fixture.pairingStore.load()?.deviceID, "old-device")
        XCTAssertEqual(try fixture.secretStore.load(for: "old-device"), Data("old-secret".utf8))
        XCTAssertNil(try fixture.secretStore.load(for: "new-device"))
    }

    func testSameDeviceConfigurationSaveFailureRestoresOldConfigurationAndSecret() async throws {
        let oldConfiguration = PairingConfiguration(
            serverURL: URL(string: "http://192.168.1.20:8000")!,
            deviceID: "old-device"
        )
        let pairingStore = PairingSaveFailureFixtureStore(configuration: oldConfiguration)
        let secretStore = PairingSecretFixtureStore()
        try secretStore.save(Data("old-secret".utf8), for: "old-device")
        pairingStore.failNextSave = true
        let committer = SecurePairingCommitter(
            pairingStore: pairingStore,
            secretStore: secretStore,
            pendingDeviceIDs: { [] }
        )

        do {
            try await committer.commit(
                PairingConfiguration(
                    serverURL: URL(string: "http://192.168.1.22:8000")!,
                    deviceID: "old-device"
                ),
                secret: Data("new-secret".utf8)
            )
            XCTFail("Expected injected pairing configuration save failure")
        } catch {
            XCTAssertEqual(error as? PairingSaveFixtureError, .saveFailed)
        }

        XCTAssertEqual(pairingStore.load(), oldConfiguration)
        XCTAssertEqual(try secretStore.load(for: "old-device"), Data("old-secret".utf8))
    }

    func testChangedDeviceConfigurationSaveFailureRestoresBothDeviceSecrets() async throws {
        let oldConfiguration = PairingConfiguration(
            serverURL: URL(string: "http://192.168.1.20:8000")!,
            deviceID: "old-device"
        )
        let pairingStore = PairingSaveFailureFixtureStore(configuration: oldConfiguration)
        let secretStore = PairingSecretFixtureStore()
        try secretStore.save(Data("old-secret".utf8), for: "old-device")
        try secretStore.save(Data("candidate-old-secret".utf8), for: "new-device")
        pairingStore.failNextSave = true
        let committer = SecurePairingCommitter(
            pairingStore: pairingStore,
            secretStore: secretStore,
            pendingDeviceIDs: { [] }
        )

        do {
            try await committer.commit(
                PairingConfiguration(
                    serverURL: URL(string: "http://192.168.1.24:8000")!,
                    deviceID: "new-device"
                ),
                secret: Data("new-secret".utf8)
            )
            XCTFail("Expected injected pairing configuration save failure")
        } catch {
            XCTAssertEqual(error as? PairingSaveFixtureError, .saveFailed)
        }

        XCTAssertEqual(pairingStore.load(), oldConfiguration)
        XCTAssertEqual(try secretStore.load(for: "old-device"), Data("old-secret".utf8))
        XCTAssertEqual(
            try secretStore.load(for: "new-device"),
            Data("candidate-old-secret".utf8)
        )
    }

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

    func testDisconnectKeepsPendingOutboxAndRemovesPairingSecret() async throws {
        let fixture = try await makeCommitterFixture(deviceID: "old-phone", pending: true)
        defer { fixture.cleanup() }
        let defaults = UserDefaults(suiteName: fixture.defaultsName)!
        let controller = BridgeRemovalController(defaults: defaults, pairing: fixture.pairingStore,
                                                  secrets: fixture.secretStore) {
            throw PairingSecretFixtureError.deleteFailed
        }
        try await controller.perform(.disconnect)
        XCTAssertNil(fixture.pairingStore.load())
        XCTAssertNil(try fixture.secretStore.load(for: "old-phone"))
        let reloaded = try FileOutboxStore(root: fixture.root)
        let count = await reloaded.localPendingCount()
        XCTAssertEqual(count, 1)
        XCTAssertTrue(controller.isPaused)
        XCTAssertFalse(controller.hasPendingRemoval)
    }

    func testDisconnectedPendingQueueCanReconnectToOwnerAfterReload() async throws {
        try await assertDisconnectedQueueCanReconnectToOwner(failed: false)
    }

    func testDisconnectedFailedQueueCanReconnectToOwnerAfterReload() async throws {
        try await assertDisconnectedQueueCanReconnectToOwner(failed: true)
    }

    func testMixedDeviceQueueBlocksPairingEvenForActiveDevice() async throws {
        let fixture = try await makeCommitterFixture(deviceID: "old-phone", pending: true)
        defer { fixture.cleanup() }
        let outbox = try FileOutboxStore(root: fixture.root)
        let otherID = try await outbox.enqueue(IngestBatch(
            deviceID: "other-phone", batchID: "other-batch",
            sentAt: try RFC3339Timestamp("2026-07-12T08:00:00Z"), source: .healthkit,
            samples: [], workouts: [], sleepSegments: []
        ))
        // A terminal failure is not upload-eligible, but still owns retained data.
        try await outbox.markFailed(otherID, category: .pairing, retryAt: nil)
        let committer = SecurePairingCommitter(
            pairingStore: fixture.pairingStore, secretStore: fixture.secretStore,
            pendingDeviceIDs: { await outbox.pendingDeviceIDs() }
        )
        for candidateID in ["old-phone", "other-phone"] {
            do {
                try await committer.commit(
                    PairingConfiguration(serverURL: URL(string: "http://192.168.1.20:8000")!,
                                         deviceID: candidateID),
                    secret: Data("candidate-secret".utf8)
                )
                XCTFail("Every retained batch must belong to the candidate device")
            } catch {
                XCTAssertEqual(error as? SecurePairingCommitError, .pendingOutboxForPreviousDevice)
            }
        }
        XCTAssertEqual(fixture.pairingStore.load()?.deviceID, "old-phone")
        XCTAssertEqual(try fixture.secretStore.load(for: "old-phone"), Data("old-secret".utf8))
        XCTAssertNil(try fixture.secretStore.load(for: "other-phone"))
    }

    func testDisconnectedSentQueueDoesNotBlockPairingWithAnotherDevice() async throws {
        let fixture = try await makeCommitterFixture(deviceID: "old-phone", pending: true)
        defer { fixture.cleanup() }
        let outbox = try FileOutboxStore(root: fixture.root)
        for itemID in await outbox.eligibleItemIDs(now: Date.distantFuture) {
            try await outbox.markSent(itemID)
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.defaultsName))
        let controller = BridgeRemovalController(defaults: defaults, pairing: fixture.pairingStore,
                                                  secrets: fixture.secretStore) {
            XCTFail("Disconnect must preserve the queue")
        }
        try await controller.perform(.disconnect)
        let reloaded = try FileOutboxStore(root: fixture.root)
        let committer = SecurePairingCommitter(
            pairingStore: fixture.pairingStore, secretStore: fixture.secretStore,
            pendingDeviceIDs: { await reloaded.pendingDeviceIDs() }
        )
        try await committer.commit(
            PairingConfiguration(serverURL: URL(string: "http://192.168.1.20:8000")!,
                                 deviceID: "other-phone"),
            secret: Data("other-secret".utf8)
        )
        XCTAssertEqual(fixture.pairingStore.load()?.deviceID, "other-phone")
        XCTAssertEqual(try fixture.secretStore.load(for: "other-phone"), Data("other-secret".utf8))
        XCTAssertTrue(controller.isPaused)
    }

    private func assertDisconnectedQueueCanReconnectToOwner(failed: Bool) async throws {
        let fixture = try await makeCommitterFixture(deviceID: "old-phone", pending: true, failed: failed)
        defer { fixture.cleanup() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.defaultsName))
        let controller = BridgeRemovalController(defaults: defaults, pairing: fixture.pairingStore,
                                                  secrets: fixture.secretStore) {
            XCTFail("Disconnect must preserve the queue")
        }
        try await controller.perform(.disconnect)

        // Recreate both stores so ownership must survive on disk, without an active pairing.
        let pairing = PairingStore(userDefaults: defaults)
        let outbox = try FileOutboxStore(root: fixture.root)
        let itemIDs = await outbox.eligibleItemIDs(now: Date.distantFuture)
        let itemID = try XCTUnwrap(itemIDs.first)
        let originalBody = try await outbox.body(for: itemID)
        let originalState = try await outbox.item(itemID).state
        let committer = SecurePairingCommitter(
            pairingStore: pairing, secretStore: fixture.secretStore,
            pendingDeviceIDs: { await outbox.pendingDeviceIDs() }
        )
        XCTAssertNil(pairing.load())
        XCTAssertNil(try fixture.secretStore.load(for: "old-phone"))
        do {
            try await committer.commit(
                PairingConfiguration(serverURL: URL(string: "http://192.168.1.20:8000")!,
                                     deviceID: "other-phone"),
                secret: Data("other-secret".utf8)
            )
            XCTFail("Disconnect must not allow another device to take over retained uploads")
        } catch {
            XCTAssertEqual(error as? SecurePairingCommitError, .pendingOutboxForPreviousDevice)
        }
        XCTAssertNil(pairing.load())
        XCTAssertNil(try fixture.secretStore.load(for: "other-phone"))

        let configuration = PairingConfiguration(serverURL: URL(string: "http://192.168.1.20:8000")!,
                                                 deviceID: "old-phone")
        try await committer.commit(configuration, secret: Data("reconnected-secret".utf8))
        XCTAssertEqual(pairing.load(), configuration)
        XCTAssertEqual(try fixture.secretStore.load(for: "old-phone"), Data("reconnected-secret".utf8))
        let retainedBody = try await outbox.body(for: itemID)
        let retainedState = try await outbox.item(itemID).state
        let pendingCount = await outbox.localPendingCount()
        XCTAssertEqual(retainedBody, originalBody)
        XCTAssertEqual(retainedState, originalState)
        XCTAssertEqual(pendingCount, 1)
        XCTAssertTrue(controller.isPaused)
    }

    func testDeleteFailureSurvivesReconstructionAndRetriesWithoutResuming() async throws {
        let fixture = try await makeCommitterFixture(deviceID: "old-phone", pending: true)
        defer { fixture.cleanup() }
        let defaults = UserDefaults(suiteName: fixture.defaultsName)!
        fixture.secretStore.failDeleteForDeviceID = "old-phone"
        let failed = BridgeRemovalController(defaults: defaults, pairing: fixture.pairingStore,
                                            secrets: fixture.secretStore) {}
        do { try await failed.perform(.deleteLocal); XCTFail("expected deletion failure") } catch {}
        XCTAssertNotNil(fixture.pairingStore.load())
        let outbox = try FileOutboxStore(root: fixture.root)
        let state = try HealthStateStore(root: fixture.root)
        let retried = BridgeRemovalController(defaults: defaults, pairing: fixture.pairingStore,
                                             secrets: fixture.secretStore) {
            try await outbox.removeAll()
            try await state.removeAll()
        }
        XCTAssertTrue(retried.hasPendingRemoval)
        XCTAssertTrue(retried.isPaused)
        do { try await retried.perform(.disconnect); XCTFail("must not downgrade deletion") } catch {}
        try await retried.perform(.deleteLocal)
        let remaining = await outbox.localPendingCount()
        XCTAssertEqual(remaining, 0)
        XCTAssertNil(fixture.pairingStore.load())
        XCTAssertNil(try fixture.secretStore.load(for: "old-phone"))
        XCTAssertTrue(retried.isPaused)
        XCTAssertFalse(retried.hasPendingRemoval)
    }

    private func makeCommitterFixture(
        deviceID: String,
        pending: Bool,
        failed: Bool = false
    ) async throws -> PairingCommitterFixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PairingCommitterTests-\(UUID().uuidString)", isDirectory: true)
        let defaultsName = "PairingCommitterTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defaults.removePersistentDomain(forName: defaultsName)
        let pairingStore = PairingStore(userDefaults: defaults)
        let oldConfiguration = PairingConfiguration(
            serverURL: URL(string: "http://192.168.1.20:8000")!,
            deviceID: deviceID
        )
        try pairingStore.save(oldConfiguration)
        let secretStore = PairingSecretFixtureStore()
        try secretStore.save(Data("old-secret".utf8), for: deviceID)
        let outbox = try FileOutboxStore(root: root)
        if pending {
            let id = try await outbox.enqueue(
                IngestBatch(
                    deviceID: deviceID,
                    batchID: "pending-batch",
                    sentAt: try RFC3339Timestamp("2026-07-12T08:00:00Z"),
                    source: .healthkit,
                    samples: [],
                    workouts: [],
                    sleepSegments: []
                )
            )
            if failed {
                try await outbox.markFailed(id, category: .network, retryAt: Date())
            }
        }
        return PairingCommitterFixture(
            root: root,
            defaultsName: defaultsName,
            pairingStore: pairingStore,
            secretStore: secretStore,
            committer: SecurePairingCommitter(
                pairingStore: pairingStore,
                secretStore: secretStore,
                pendingDeviceIDs: { await outbox.pendingDeviceIDs() }
            )
        )
    }
}

private struct PairingCommitterFixture {
    let root: URL
    let defaultsName: String
    let pairingStore: PairingStore
    let secretStore: PairingSecretFixtureStore
    let committer: SecurePairingCommitter

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
        UserDefaults(suiteName: defaultsName)?.removePersistentDomain(forName: defaultsName)
    }
}

private enum PairingSecretFixtureError: Error, Equatable {
    case saveFailed
    case deleteFailed
}

private enum PairingSaveFixtureError: Error, Equatable {
    case saveFailed
}

private final class PairingSaveFailureFixtureStore: PairingStoring, @unchecked Sendable {
    var failNextSave = false
    private var configuration: PairingConfiguration?

    init(configuration: PairingConfiguration?) {
        self.configuration = configuration
    }

    func save(_ configuration: PairingConfiguration) throws {
        if failNextSave {
            failNextSave = false
            throw PairingSaveFixtureError.saveFailed
        }
        self.configuration = configuration
    }

    func load() -> PairingConfiguration? {
        configuration
    }

    func clear() {
        configuration = nil
    }
}

private final class PairingSecretFixtureStore: SecretStoring, @unchecked Sendable {
    var failSaveForDeviceID: String?
    var failDeleteForDeviceID: String?
    private var values: [String: Data] = [:]

    func save(_ secret: Data, for deviceID: String) throws {
        if failSaveForDeviceID == deviceID {
            throw PairingSecretFixtureError.saveFailed
        }
        values[deviceID] = secret
    }

    func load(for deviceID: String) throws -> Data? {
        values[deviceID]
    }

    func delete(for deviceID: String) throws {
        if failDeleteForDeviceID == deviceID {
            failDeleteForDeviceID = nil
            throw PairingSecretFixtureError.deleteFailed
        }
        values.removeValue(forKey: deviceID)
    }
}
