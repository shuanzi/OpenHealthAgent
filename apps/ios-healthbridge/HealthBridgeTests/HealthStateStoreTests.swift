import HealthKit
import XCTest
import SQLite3
import Darwin
import CryptoKit
import Security
import RelaySecurity
@testable import RelayPhone
@testable import HealthBridge

final class HealthStateStoreTests: XCTestCase {
    private var fixtureRoots: [URL] = []
    private var fixtureStores: [HealthStateStore] = []

    override func tearDown() async throws {
        for store in fixtureStores { await store.close() }
        for root in fixtureRoots { try? FileManager.default.removeItem(at: root) }
        fixtureStores.removeAll()
        fixtureRoots.removeAll()
        try await super.tearDown()
    }

    private func trackedStore(root: URL, protectedFileStore: ProtectedFileStore = ProtectedFileStore(),
        stopSignal: SyncPauseState = SyncPauseState(),
        syncDirectory: @escaping @Sendable (URL) throws -> Void = { try ProtectedFileStore.syncDirectory($0) },
        removeFile: @escaping @Sendable (URL) throws -> Void = { try HealthStateStore.unlinkFile($0) }) throws -> HealthStateStore {
        let store = try HealthStateStore(root: root, protectedFileStore: protectedFileStore, stopSignal: stopSignal,
            syncDirectory: syncDirectory, removeFile: removeFile)
        fixtureStores.append(store)
        return store
    }

    func testPublishedRecoveryRetainsLegacyUntilDirectorySyncRecovers() async throws {
        let root = temporaryDirectory()
        let original = Data("{\"anchors\":{},\"snapshots\":{}}".utf8)
        try writeLegacy(original, root: root)
        let faults = StateFileFaults()
        faults.failSync = true
        let store = try trackedStore(root: root, syncDirectory: { try faults.sync($0) })
        do { try await store.prepare(); XCTFail("rename directory sync must fail") } catch {}
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("health-state.json")), original)
        try await store.prepare() // Open the published database despite persistent directory EIO.
        try await store.commit(typeIdentifier: "new", anchor: HKQueryAnchor(fromValue: 99), snapshots: [])
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("health-state.json")), original)
        faults.failSync = false
        try await store.prepare()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("health-state.json").path))
        let anchor = try await store.anchor(for: "new")
        XCTAssertEqual(anchor, HKQueryAnchor(fromValue: 99))
    }

    func testPublishedRecoveryRetriesLegacyUnlinkWithoutReimporting() async throws {
        let root = temporaryDirectory()
        let original = Data("{\"anchors\":{},\"snapshots\":{}}".utf8)
        try writeLegacy(original, root: root)
        let faults = StateFileFaults()
        faults.failRemoval = "health-state.json"
        let store = try trackedStore(root: root, removeFile: { try faults.remove($0) })
        try await store.prepare()
        try await store.commit(typeIdentifier: "new", anchor: HKQueryAnchor(fromValue: 99), snapshots: [])
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("health-state.json")), original)
        faults.failRemoval = nil
        try await store.prepare()
        let anchor = try await store.anchor(for: "new")
        XCTAssertEqual(anchor, HKQueryAnchor(fromValue: 99))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("health-state.json").path))
    }

    func testMigrationRejectsInvalidUTF8SurrogatesAndMissingRequiredPayloadWithoutDeletingSource() async throws {
        let uuid = UUID()
        let raw = String(decoding: try JSONEncoder().encode(makeSnapshot(uuid: uuid)), as: UTF8.self)
        let known = raw.replacingOccurrences(of: "\"iPhone\"", with: "\"\\uD800\"")
        let unknown = "{\"unknown\":\"\\uD800\"," + raw.dropFirst()
        var object = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as! [String: Any]
        var payload = object["payload"] as! [String: Any]
        var sample = (payload["sample"] as! [String: Any])["_0"] as! [String: Any]
        sample["metadata"] = ["bad": "UTF8MARKER"]
        payload["sample"] = ["_0": sample]; object["payload"] = payload
        var badUTF8 = try JSONSerialization.data(withJSONObject: object)
        let metadataSurrogate = Data(String(decoding: badUTF8, as: UTF8.self).replacingOccurrences(of: "UTF8MARKER", with: "\\uD800").utf8)
        let marker = try XCTUnwrap(badUTF8.range(of: Data("UTF8MARKER".utf8)))
        badUTF8[marker.lowerBound] = 0xff
        sample.removeValue(forKey: "start_time")
        payload["sample"] = ["_0": sample]; object["payload"] = payload
        let missingField = try JSONSerialization.data(withJSONObject: object)
        object.removeValue(forKey: "payload")
        let missingPayload = try JSONSerialization.data(withJSONObject: object)
        for token in [badUTF8, metadataSurrogate, Data(known.utf8), Data(unknown.utf8), missingField, missingPayload] {
            let root = temporaryDirectory()
            var original = Data("{\"anchors\":{},\"snapshots\":{\"\(uuid.uuidString)\":".utf8)
            original.append(token); original.append(Data("}}".utf8))
            try writeLegacy(original, root: root)
            let store = try trackedStore(root: root)
            do { try await store.prepare(); XCTFail("Invalid full snapshot must fail migration") } catch {}
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("health-state.json")), original)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["health-state.json"])
        }
    }

    func testMigrationPreservesLegacyTimestampStringsWithoutApplyingNewProducerRules() async throws {
        let root = temporaryDirectory()
        let uuid = UUID()
        let token = String(decoding: try JSONEncoder().encode(makeSnapshot(uuid: uuid)), as: UTF8.self)
            .replacingOccurrences(of: "2026-07-12T07:00:00+08:00", with: "2026-02-30T07:00:00+08:00")
        try writeLegacy(Data("{\"anchors\":{},\"snapshots\":{\"\(uuid.uuidString)\":\(token)}}".utf8), root: root)
        let store = try trackedStore(root: root)
        try await store.prepare()
        let loaded = try await store.snapshot(for: uuid)
        let saved = try XCTUnwrap(loaded)
        guard case .sample(let payload) = saved.payload else { return XCTFail("sample expected") }
        XCTAssertEqual(payload.startTime.rawValue, "2026-02-30T07:00:00+08:00")
        XCTAssertEqual(try databaseBlob(root, sql: "SELECT payload_json FROM snapshots"), Data(token.utf8))
        XCTAssertThrowsError(try RFC3339Timestamp(payload.startTime.rawValue))
    }

    func testMigrationRejectsNonRFC8259NumbersContainersAndExcessiveDepthWithoutDeletingSource() async throws {
        let uuid = UUID()
        let raw = String(decoding: try JSONEncoder().encode(makeSnapshot(uuid: uuid)), as: UTF8.self)
        let invalid = ["01", "-01", "+1", "1.", "1e+", "1E-", "00", ".5", "[1,]", "[,]", "[1,,2]", "{\"a\":1,}", "{,}",
            String(repeating: "[", count: 65) + "0" + String(repeating: "]", count: 65)]
        var tokens = invalid.flatMap { value in
            ["{\"extension\":\(value)," + raw.dropFirst(),
             raw.replacingOccurrences(of: "\"source_name\":\"iPhone\"", with: "\"metadata\":{\"x\":\(value)},\"source_name\":\"iPhone\"")]
        }
        tokens.append(String(raw.dropLast()) + ",}")
        for token in tokens {
            let root = temporaryDirectory()
            let original = Data("{\"anchors\":{},\"snapshots\":{\"\(uuid.uuidString)\":\(token)}}".utf8)
            try writeLegacy(original, root: root)
            let store = try trackedStore(root: root)
            do { try await store.prepare(); XCTFail("Non-RFC8259 snapshot must fail") } catch {}
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("health-state.json")), original)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["health-state.json"])
        }
    }

    func testMigrationAcceptsValidUnknownFieldsAndDuplicateExtensionKeys() async throws {
        let root = temporaryDirectory(), uuid = UUID()
        let raw = String(decoding: try JSONEncoder().encode(makeSnapshot(uuid: uuid)), as: UTF8.self)
        let token = "{\"extension\":[null,true,false,-0,1.25,1e+2,{\"x\":\"\\uD83D\\uDE00\"}],\"extension\":2," + raw.dropFirst()
        try writeLegacy(Data("{\"anchors\":{},\"snapshots\":{\"\(uuid.uuidString)\":\(token)}}".utf8), root: root)
        let store = try trackedStore(root: root)
        try await store.prepare()
        XCTAssertEqual(try databaseBlob(root, sql: "SELECT payload_json FROM snapshots"), Data(token.utf8))
    }

    func testLegacyTimestampNormalizationIsLosslessAndStrictEncodingRejectsStoredInvalidValues() throws {
        let decoder = JSONDecoder()
        decoder.userInfo[RFC3339Timestamp.legacyStorageDecoding] = true
        func stored(_ raw: String) throws -> RFC3339Timestamp { try decoder.decode(RFC3339Timestamp.self, from: JSONEncoder().encode(raw)) }
        for (raw, normalized) in [
            ("2026-07-12T10:00:00.1234567890Z", "2026-07-12T10:00:00.123456789Z"),
            ("2026-07-12T10:00:00+08:00\n", "2026-07-12T10:00:00+08:00"),
            ("٢٠٢٦-٠٧-١٢T١٠:٠٠:٠٠Z", "2026-07-12T10:00:00Z")
        ] {
            let timestamp = try stored(raw)
            XCTAssertEqual(try timestamp.normalizedStrict().rawValue, normalized)
            XCTAssertThrowsError(try JSONEncoder().encode(timestamp)) { XCTAssertTrue($0 is EncodingError) }
        }
        let valid = try RFC3339Timestamp("2026-07-12T10:00:00Z")
        XCTAssertEqual(try valid.normalizedStrict(), valid)
        for raw in ["2026-02-30T07:00:00+08:00", "2026-07-12T10:00:00.1234567891Z", "2026-07-12T24:00:00Z",
                    "2026-07-12T10:00:00+99:99", "2026-07-12T10:00:00Z\n\n", "²026-07-12T10:00:00Z"] {
            let timestamp = try stored(raw)
            XCTAssertThrowsError(try timestamp.normalizedStrict()) { XCTAssertEqual($0 as? RFC3339TimestampError, .invalidFormat(raw)) }
            XCTAssertThrowsError(try JSONEncoder().encode(timestamp)) { XCTAssertTrue($0 is EncodingError) }
        }
    }

    func testLegacyDeletionNormalizesBeforeDirectAndRelayEnqueueAndFreshOutboxReload() async throws {
        for relay in [false, true] {
            let root = temporaryDirectory(), uuid = UUID()
            let token = try legacyTimestampToken(uuid: uuid, start: "2026-07-12T10:00:00.1234567890Z", end: "2026-07-12T10:00:00+08:00\n")
            let store = try await prepareLegacyTimestampStore(root: root, uuid: uuid, token: token)
            XCTAssertEqual(try databaseBlob(root, sql: "SELECT payload_json FROM snapshots"), token)
            let source = LegacyTimestampDeletionSource(uuid: uuid)
            let queueRoot = root.appendingPathComponent("queue")
            do {
                let direct = try FileOutboxStore(root: queueRoot)
                let phone = try await timestampPhoneOutbox(root: queueRoot.appendingPathComponent("relay"))
                let reader = HealthKitReader(healthStore: source,
                    outboxStore: relay ? RelayHealthOutbox(phone) : direct, stateStore: store, groups: [.activity],
                    relayBatchPreflight: relay ? { _ in } : nil, maxRelayPagesPerType: 1)
                _ = try await reader.collectIncremental(deviceID: timestampDeviceID)
            } // Release the writer and reader before loading an entirely fresh outbox.
            let batch: IngestBatch
            if relay {
                let entries = try FileManager.default.contentsOfDirectory(at: queueRoot.appendingPathComponent("relay"), includingPropertiesForKeys: nil)
                    .filter { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil }
                XCTAssertEqual(entries.count, 1)
                let entry = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: XCTUnwrap(entries.first)), format: nil) as? [String: Any])
                batch = try JSONDecoder().decode(IngestBatch.self, from: XCTUnwrap(entry["batch"] as? Data))
                let reopened = PhoneOutbox(root: queueRoot.appendingPathComponent("relay"), keys: timestampKeys)
                let pending = try await reopened.snapshot().pendingUpload
                XCTAssertEqual(pending, 1)
            } else {
                let reopened = try FileOutboxStore(root: queueRoot)
                let ids = await reopened.eligibleItemIDs(now: Date() + 1)
                XCTAssertEqual(ids.count, 1)
                batch = try await reopened.item(XCTUnwrap(ids.first)).batch
            }
            let deletion = try XCTUnwrap(batch.samples.first)
            XCTAssertEqual(deletion.operation, .delete)
            XCTAssertEqual(deletion.startTime.rawValue, "2026-07-12T10:00:00.123456789Z")
            XCTAssertEqual(deletion.endTime.rawValue, "2026-07-12T10:00:00+08:00")
            let remaining = try await store.snapshot(for: uuid)
            XCTAssertNil(remaining)
        }
    }

    func testUnnormalizableLegacyDeletionKeepsAnchorsSnapshotsAndBothOutboxesEmpty() async throws {
        for relay in [false, true] {
            for start in ["2026-02-30T07:00:00+08:00", "2026-07-12T10:00:00.1234567891Z"] {
                let root = temporaryDirectory(), uuid = UUID()
                let token = try legacyTimestampToken(uuid: uuid, start: start, end: "2026-07-12T10:00:00Z")
                let store = try await prepareLegacyTimestampStore(root: root, uuid: uuid, token: token)
                let source = LegacyTimestampDeletionSource(uuid: uuid)
                let queueRoot = root.appendingPathComponent("queue")
                let direct = try FileOutboxStore(root: queueRoot)
                let phone = try await timestampPhoneOutbox(root: queueRoot.appendingPathComponent("relay"))
                // An ordinary repeat query with no visible changes must retain readable old data.
                source.deletes = false
                source.repeatsExisting = relay
                let reader = HealthKitReader(healthStore: source,
                    outboxStore: relay ? RelayHealthOutbox(phone) : direct, stateStore: store, groups: [.activity],
                    relayBatchPreflight: relay ? { _ in } : nil, maxRelayPagesPerType: 1)
                _ = try await reader.collectIncremental(deviceID: timestampDeviceID)
                XCTAssertEqual(try databaseBlob(root, sql: "SELECT payload_json FROM snapshots"), token)
                source.deletes = true
                source.repeatsExisting = false
                do {
                    _ = try await reader.collectIncremental(deviceID: timestampDeviceID)
                    XCTFail("Lossy legacy timestamp must not reach a queue")
                } catch {
                    let cause = (error as? RelayTypeCollectionFailure)?.underlying ?? error
                    XCTAssertTrue(cause is RFC3339TimestampError)
                    XCTAssertEqual(RelayCollectionFailureCategory(cause), .encoding)
                    if relay { XCTAssertEqual((error as? RelayTypeCollectionFailure)?.summary.category, .encoding) }
                }
                let anchor = try await store.anchor(for: HKQuantityTypeIdentifier.stepCount.rawValue)
                let snapshot = try await store.snapshot(for: uuid)
                XCTAssertEqual(anchor, HKQueryAnchor(fromValue: 1))
                let persisted = try XCTUnwrap(snapshot)
                guard case .sample(let payload) = persisted.payload else { return XCTFail("sample expected") }
                XCTAssertThrowsError(try JSONEncoder().encode(payload.startTime)) { XCTAssertTrue($0 is EncodingError) }
                XCTAssertEqual(try databaseBlob(root, sql: "SELECT payload_json FROM snapshots"), token)
                let directCount = await direct.localPendingCount()
                let relayCount = try await phone.snapshot().unconfirmedCount
                XCTAssertEqual(directCount, 0)
                XCTAssertEqual(relayCount, 0)
                let reopened = try FileOutboxStore(root: queueRoot)
                XCTAssertEqual(reopened.initialPendingCount, 0)
            }
        }
    }

    private let timestampDeviceID = "a1111111-1111-4111-a111-111111111111"
    private let timestampKeys = TimestampTestKeys()

    private func timestampPhoneOutbox(root: URL) async throws -> PhoneOutbox {
        let signing = Curve25519.Signing.PrivateKey()
        let pairing = try PhonePairing(origin: URL(string: "https://example.invalid")!, warehouseID: UUID().uuidString.lowercased(),
            deviceID: timestampDeviceID, epoch: UUID().uuidString.lowercased(), recipientKeyID: UUID().uuidString.lowercased(),
            deviceSigningKeyID: UUID().uuidString.lowercased(), receiptKeyID: UUID().uuidString.lowercased(),
            uploadPrincipalID: UUID().uuidString.lowercased(), uploadKeyID: UUID().uuidString.lowercased(),
            recipientPublic: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
            devicePublic: signing.publicKey.rawRepresentation, receiptPublic: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        try timestampKeys.saveNew(signing.rawRepresentation, warehouseID: pairing.warehouseID, purpose: .deviceSignature, keyID: pairing.deviceSigningKeyID)
        var hooks = PhoneFiles.Hooks(); hooks.simulateCompleteProtection = true
        let outbox = PhoneOutbox(root: root, keys: timestampKeys, fileHooks: hooks, resultHooks: hooks) { _ in
            PhoneHTTPResult(status: 404, body: Data(#"{"error":"relay_request_rejected"}"#.utf8))
        }
        try await outbox.activate(pairing, uploadKey: Data(repeating: 0x45, count: 32))
        return outbox
    }

    private func legacyTimestampToken(uuid: UUID, start: String, end: String) throws -> Data {
        let raw = String(decoding: try JSONEncoder().encode(makeSnapshot(uuid: uuid)), as: UTF8.self)
        func quoted(_ value: String) throws -> String { String(decoding: try JSONEncoder().encode(value), as: UTF8.self) }
        return Data(try raw.replacingOccurrences(of: quoted("2026-07-12T07:00:00+08:00"), with: quoted(start))
            .replacingOccurrences(of: quoted("2026-07-12T08:00:00+08:00"), with: quoted(end)).utf8)
    }

    private func prepareLegacyTimestampStore(root: URL, uuid: UUID, token: Data) async throws -> HealthStateStore {
        let anchor = try NSKeyedArchiver.archivedData(withRootObject: HKQueryAnchor(fromValue: 1), requiringSecureCoding: true)
        let anchors = try JSONEncoder().encode([HKQuantityTypeIdentifier.stepCount.rawValue: anchor])
        var original = Data("{\"anchors\":".utf8); original.append(anchors)
        original.append(Data(",\"snapshots\":{\"\(uuid.uuidString)\":".utf8)); original.append(token); original.append(Data("}}".utf8))
        try writeLegacy(original, root: root)
        let store = try trackedStore(root: root)
        try await store.prepare()
        return store
    }

    func testProtectionHookPauseRollsBackExistingAndStagingCommitAndClear() async throws {
        for existing in [false, true] {
            for clear in [false, true] {
                let root = temporaryDirectory()
                let signal = SyncPauseState()
                let security = SwitchableFileSecurityApplier()
                let store = try trackedStore(root: root, protectedFileStore: ProtectedFileStore(securityApplier: security), stopSignal: signal)
                if existing { try await store.commit(typeIdentifier: "old", anchor: HKQueryAnchor(fromValue: 1), snapshots: []) }
                else { try writeLegacy(Data("{\"anchors\":{},\"snapshots\":{}}".utf8), root: root) }
                let source = root.appendingPathComponent(existing ? "health-state.sqlite" : "health-state.json")
                let before = try Data(contentsOf: source)
                security.onApply = { signal.setPaused(true) }
                do {
                    if clear { try await store.clearAnchors() }
                    else { try await store.commit(typeIdentifier: "new", anchor: HKQueryAnchor(fromValue: 2), snapshots: []) }
                    XCTFail("Pause in protection hook must prevent COMMIT")
                } catch { XCTAssertEqual(error as? HealthStateStoreError, .protectedDataUnavailable) }
                XCTAssertEqual(try Data(contentsOf: source), before)
                XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("health-state.sqlite.migrating").path))
                signal.setPaused(false); security.onApply = nil
                if existing {
                    let old = try await store.anchor(for: "old")
                    let new = try await store.anchor(for: "new")
                    XCTAssertEqual(old, HKQueryAnchor(fromValue: 1)); XCTAssertNil(new)
                }
            }
        }
    }

    func testRemoveAllDurablyRemovesOldSourcesBeforePublishedDatabaseAndRetries() async throws {
        let root = temporaryDirectory()
        let faults = StateFileFaults()
        let store = try trackedStore(root: root, syncDirectory: { try faults.sync($0) }, removeFile: { try faults.remove($0) })
        try await store.commit(typeIdentifier: "new", anchor: HKQueryAnchor(fromValue: 99), snapshots: [])
        try writeLegacy(Data("{\"anchors\":{},\"snapshots\":{}}".utf8), root: root)
        faults.failSync = true
        do { try await store.removeAll(); XCTFail("First source-deletion fsync must fail") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("health-state.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("health-state.sqlite").path))
        let anchor = try await store.anchor(for: "new")
        XCTAssertEqual(anchor, HKQueryAnchor(fromValue: 99))
        faults.failSync = false
        faults.events = []
        try await store.removeAll()
        let syncIndex = try XCTUnwrap(faults.events.firstIndex(of: "sync"))
        let finalIndex = try XCTUnwrap(faults.events.firstIndex(of: "remove:health-state.sqlite"))
        XCTAssertLessThan(syncIndex, finalIndex)
        XCTAssertEqual(faults.events.last, "sync")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testSQLitePragmasAreEffectiveForFreshAndReopenedConnections() async throws {
        let store = try trackedStore(root: temporaryDirectory())
        try await store.clearAnchors()
        let expected = ["journal_mode": "delete", "synchronous": "2", "temp_store": "2", "locking_mode": "normal", "busy_timeout": "2000"]
        let created = try await store.pragmaValues()
        XCTAssertEqual(created, expected)
        await store.close()
        let reopened = try await store.pragmaValues()
        XCTAssertEqual(reopened, expected)
    }

    func testEmbeddedNULAnchorKeysMigrateReadWriteAndDeleteWithoutCollision() async throws {
        let root = temporaryDirectory()
        let suffix = "steps\u{0000}suffix"
        let anchors = try JSONEncoder().encode(["steps": NSKeyedArchiver.archivedData(withRootObject: HKQueryAnchor(fromValue: 1), requiringSecureCoding: true),
            suffix: NSKeyedArchiver.archivedData(withRootObject: HKQueryAnchor(fromValue: 2), requiringSecureCoding: true)])
        try writeLegacy(Data("{\"anchors\":\(String(decoding: anchors, as: UTF8.self)),\"snapshots\":{}}".utf8), root: root)
        let store = try trackedStore(root: root)
        let first = try await store.anchor(for: "steps")
        let second = try await store.anchor(for: suffix)
        XCTAssertEqual(first, HKQueryAnchor(fromValue: 1)); XCTAssertEqual(second, HKQueryAnchor(fromValue: 2))
        try await store.commit(typeIdentifier: suffix, anchor: nil, snapshots: [])
        let retained = try await store.anchor(for: "steps")
        let removed = try await store.anchor(for: suffix)
        XCTAssertEqual(retained, HKQueryAnchor(fromValue: 1)); XCTAssertNil(removed)
    }
    func testLegacyWorkoutSnapshotDecodesAndLoadsPersistedHealthStateWithoutMigration() async throws {
        let root = temporaryDirectory()
        let uuid = UUID(uuidString: "00000000-0000-0000-0000-000000000016")!
        let identifier = HKObjectType.workoutType().identifier
        let snapshotJSON = """
            {"uuid":"\(uuid.uuidString)","typeIdentifier":"\(identifier)",
             "payload":{"workout":{"_0":{
               "external_uuid":"\(uuid.uuidString)","workout_type":"running","operation":"upsert",
               "start_time":"2026-06-22T08:00:00+08:00","end_time":"2026-06-22T08:30:00+08:00",
               "duration_sec":1800,"total_energy_kcal":220.5,"distance_m":5000,
               "avg_heart_rate":140,"max_heart_rate":165}}}}
            """
        let snapshot = try JSONDecoder().decode(HealthObjectSnapshot.self, from: Data(snapshotJSON.utf8))
        guard case let .workout(payload) = snapshot.payload else { return XCTFail("Expected legacy workout") }
        XCTAssertNil(payload.sourceName)
        XCTAssertNil(payload.sourceDevice)
        XCTAssertNil(payload.sourceBundleID)
        XCTAssertEqual(payload.durationSec, 1_800)

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let stateJSON = """
            {"anchors":{},"snapshots":{"\(uuid.uuidString)":\(snapshotJSON)}}
            """
        try Data(stateJSON.utf8).write(to: root.appendingPathComponent("health-state.json"))
        let store = try trackedStore(root: root)
        let loaded = try await store.snapshot(for: uuid)
        XCTAssertEqual(loaded, snapshot)
        try await store.clearAnchors()
        let reloaded = try trackedStore(root: root)
        let retained = try await reloaded.snapshot(for: uuid)
        XCTAssertEqual(retained, snapshot)
    }

    func testClearAnchorsPreservesEverySnapshotAcrossReload() async throws {
        let root = temporaryDirectory()
        let store = try trackedStore(root: root)
        let snapshots = [makeSnapshot(uuid: UUID(), typeIdentifier: HKQuantityTypeIdentifier.stepCount.rawValue),
                         makeSnapshot(uuid: UUID(), typeIdentifier: HKQuantityTypeIdentifier.bodyMass.rawValue)]
        for snapshot in snapshots {
            try await store.commit(typeIdentifier: snapshot.typeIdentifier, anchor: HKQueryAnchor(fromValue: 42),
                                   snapshots: [snapshot])
        }

        try await store.clearAnchors()

        let reloaded = try trackedStore(root: root)
        for candidate in [store, reloaded] {
            for snapshot in snapshots {
                let anchor = try await candidate.anchor(for: snapshot.typeIdentifier)
                let saved = try await candidate.snapshot(for: snapshot.uuid)
                XCTAssertNil(anchor)
                XCTAssertEqual(saved, snapshot)
            }
        }
    }

    func testClearAnchorsWriteFailureRetainsPreviousAnchorsAndSnapshots() async throws {
        let root = temporaryDirectory()
        let security = SwitchableFileSecurityApplier()
        let store = try trackedStore(root: root, protectedFileStore: ProtectedFileStore(securityApplier: security))
        let snapshot = makeSnapshot(uuid: UUID())
        try await store.commit(typeIdentifier: snapshot.typeIdentifier, anchor: HKQueryAnchor(fromValue: 42), snapshots: [snapshot])
        security.shouldFail = true
        do { try await store.clearAnchors(); XCTFail("protected write must fail") }
        catch { XCTAssertEqual(error as? StateSecurityTestError, .failed) }
        let reloaded = try trackedStore(root: root)
        for candidate in [store, reloaded] {
            let anchor = try await candidate.anchor(for: snapshot.typeIdentifier)
            let saved = try await candidate.snapshot(for: snapshot.uuid)
            XCTAssertEqual(anchor, HKQueryAnchor(fromValue: 42))
            XCTAssertEqual(saved, snapshot)
        }
    }

    func testBatchCommitPersistsAllTypeMutationsWithOneProtectedWrite() async throws {
        let root = temporaryDirectory()
        let security = SwitchableFileSecurityApplier()
        let store = try trackedStore(
            root: root,
            protectedFileStore: ProtectedFileStore(securityApplier: security)
        )
        let stepIdentifier = HKQuantityTypeIdentifier.stepCount.rawValue
        let bodyIdentifier = HKQuantityTypeIdentifier.bodyMass.rawValue
        let stepSnapshot = makeSnapshot(
            uuid: UUID(uuidString: "10000000-0000-0000-0000-000000000001")!,
            typeIdentifier: stepIdentifier
        )
        let bodySnapshot = makeSnapshot(
            uuid: UUID(uuidString: "10000000-0000-0000-0000-000000000002")!,
            typeIdentifier: bodyIdentifier
        )

        try await store.commit(changes: [
            HealthStateChange(
                typeIdentifier: stepIdentifier,
                anchor: HKQueryAnchor(fromValue: 10),
                snapshots: [stepSnapshot],
                removedUUIDs: []
            ),
            HealthStateChange(
                typeIdentifier: bodyIdentifier,
                anchor: HKQueryAnchor(fromValue: 20),
                snapshots: [bodySnapshot],
                removedUUIDs: []
            ),
        ])

        XCTAssertEqual(security.applyCount, 1)
        let reloaded = try trackedStore(root: root)
        let stepAnchor = try await reloaded.anchor(for: stepIdentifier)
        let bodyAnchor = try await reloaded.anchor(for: bodyIdentifier)
        let storedStep = try await reloaded.snapshot(for: stepSnapshot.uuid)
        let storedBody = try await reloaded.snapshot(for: bodySnapshot.uuid)
        XCTAssertEqual(stepAnchor, HKQueryAnchor(fromValue: 10))
        XCTAssertEqual(bodyAnchor, HKQueryAnchor(fromValue: 20))
        XCTAssertEqual(storedStep, stepSnapshot)
        XCTAssertEqual(storedBody, bodySnapshot)
    }

    func testBatchCommitWriteFailureLeavesEveryTypeUnchangedInMemoryAndOnReload() async throws {
        let root = temporaryDirectory()
        let security = SwitchableFileSecurityApplier()
        let store = try trackedStore(
            root: root,
            protectedFileStore: ProtectedFileStore(securityApplier: security)
        )
        let stepIdentifier = HKQuantityTypeIdentifier.stepCount.rawValue
        let bodyIdentifier = HKQuantityTypeIdentifier.bodyMass.rawValue
        let oldStep = makeSnapshot(
            uuid: UUID(uuidString: "20000000-0000-0000-0000-000000000001")!,
            typeIdentifier: stepIdentifier
        )
        let oldBody = makeSnapshot(
            uuid: UUID(uuidString: "20000000-0000-0000-0000-000000000002")!,
            typeIdentifier: bodyIdentifier
        )
        let newStep = makeSnapshot(
            uuid: UUID(uuidString: "20000000-0000-0000-0000-000000000003")!,
            typeIdentifier: stepIdentifier
        )
        let newBody = makeSnapshot(
            uuid: UUID(uuidString: "20000000-0000-0000-0000-000000000004")!,
            typeIdentifier: bodyIdentifier
        )
        try await store.commit(changes: [
            HealthStateChange(
                typeIdentifier: stepIdentifier,
                anchor: HKQueryAnchor(fromValue: 1),
                snapshots: [oldStep],
                removedUUIDs: []
            ),
            HealthStateChange(
                typeIdentifier: bodyIdentifier,
                anchor: HKQueryAnchor(fromValue: 2),
                snapshots: [oldBody],
                removedUUIDs: []
            ),
        ])
        security.shouldFail = true

        do {
            try await store.commit(changes: [
                HealthStateChange(
                    typeIdentifier: stepIdentifier,
                    anchor: HKQueryAnchor(fromValue: 11),
                    snapshots: [newStep],
                    removedUUIDs: [oldStep.uuid]
                ),
                HealthStateChange(
                    typeIdentifier: bodyIdentifier,
                    anchor: HKQueryAnchor(fromValue: 12),
                    snapshots: [newBody],
                    removedUUIDs: [oldBody.uuid]
                ),
            ])
            XCTFail("Expected the single protected write to fail")
        } catch {
            XCTAssertEqual(error as? StateSecurityTestError, .failed)
        }

        try await assertOldBatchState(
            store: store,
            stepIdentifier: stepIdentifier,
            bodyIdentifier: bodyIdentifier,
            oldStep: oldStep,
            oldBody: oldBody,
            newStep: newStep,
            newBody: newBody
        )
        let reloaded = try trackedStore(root: root)
        try await assertOldBatchState(
            store: reloaded,
            stepIdentifier: stepIdentifier,
            bodyIdentifier: bodyIdentifier,
            oldStep: oldStep,
            oldBody: oldBody,
            newStep: newStep,
            newBody: newBody
        )
    }

    func testCommitSecurelyArchivesAnchorAndReloadsIt() async throws {
        let root = temporaryDirectory()
        let typeIdentifier = HKQuantityTypeIdentifier.stepCount.rawValue
        let anchor = HKQueryAnchor(fromValue: 42)
        let store = try trackedStore(root: root)

        try await store.commit(typeIdentifier: typeIdentifier, anchor: anchor, snapshots: [])

        let reloaded = try trackedStore(root: root)
        let loadedAnchor = try await reloaded.anchor(for: typeIdentifier)
        let restored = try XCTUnwrap(loadedAnchor)
        XCTAssertEqual(restored, anchor)

        let archivedData = try databaseBlob(root, sql: "SELECT anchor_data FROM anchors")
        XCTAssertNotNil(
            try NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: archivedData)
        )
    }

    func testCheckpointSecurelyArchivesAnchorAndRepeatedCommitIsIdempotent() async throws {
        let root = temporaryDirectory()
        let identifier = HKQuantityTypeIdentifier.stepCount.rawValue
        let anchor = HKQueryAnchor(fromValue: 43)
        let snapshot = makeSnapshot(
            uuid: UUID(uuidString: "30000000-0000-0000-0000-000000000001")!,
            typeIdentifier: identifier
        )
        let store = try trackedStore(root: root)
        let checkpoint = try HealthStateCheckpoint(
            changes: [
                HealthStateChange(
                    typeIdentifier: identifier,
                    anchor: anchor,
                    snapshots: [snapshot],
                    removedUUIDs: []
                ),
            ]
        )

        let anchorData = try XCTUnwrap(checkpoint.changes.first?.anchorData)
        XCTAssertNotNil(
            try NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: anchorData)
        )

        try await store.commit(checkpoint: checkpoint)
        try await store.commit(checkpoint: checkpoint)

        let storedAnchor = try await store.anchor(for: identifier)
        let storedSnapshot = try await store.snapshot(for: snapshot.uuid)
        XCTAssertEqual(storedAnchor, anchor)
        XCTAssertEqual(storedSnapshot, snapshot)
        let reloaded = try trackedStore(root: root)
        let reloadedAnchor = try await reloaded.anchor(for: identifier)
        let reloadedSnapshot = try await reloaded.snapshot(for: snapshot.uuid)
        XCTAssertEqual(reloadedAnchor, anchor)
        XCTAssertEqual(reloadedSnapshot, snapshot)
    }

    func testDeleteIndexReturnsKnownSnapshotAndNilForUnknownUUID() async throws {
        let root = temporaryDirectory()
        let knownUUID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let snapshot = makeSnapshot(uuid: knownUUID)
        let store = try trackedStore(root: root)

        try await store.commit(
            typeIdentifier: snapshot.typeIdentifier,
            anchor: HKQueryAnchor(fromValue: 1),
            snapshots: [snapshot]
        )

        let known = try await store.snapshot(for: knownUUID)
        let unknown = try await store.snapshot(for: UUID())
        XCTAssertEqual(known, snapshot)
        XCTAssertNil(unknown)

        let reloaded = try trackedStore(root: root)
        let reloadedKnown = try await reloaded.snapshot(for: knownUUID)
        let reloadedUnknown = try await reloaded.snapshot(for: UUID())
        XCTAssertEqual(reloadedKnown, snapshot)
        XCTAssertNil(reloadedUnknown)
    }

    func testCommitRemovesKnownSnapshotAndPersistsRemoval() async throws {
        let root = temporaryDirectory()
        let knownUUID = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
        let snapshot = makeSnapshot(uuid: knownUUID)
        let store = try trackedStore(root: root)
        try await store.commit(
            typeIdentifier: snapshot.typeIdentifier,
            anchor: HKQueryAnchor(fromValue: 1),
            snapshots: [snapshot]
        )

        try await store.commit(
            typeIdentifier: snapshot.typeIdentifier,
            anchor: HKQueryAnchor(fromValue: 2),
            snapshots: [],
            removedUUIDs: [knownUUID]
        )

        let removed = try await store.snapshot(for: knownUUID)
        XCTAssertNil(removed)
        let reloaded = try trackedStore(root: root)
        let reloadedRemoved = try await reloaded.snapshot(for: knownUUID)
        XCTAssertNil(reloadedRemoved)
    }

    func testCommitWriteFailureDoesNotAdvanceAnchorOrSnapshotIndex() async throws {
        let root = temporaryDirectory()
        let original = makeSnapshot(
            uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000004")!
        )
        let added = makeSnapshot(
            uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000005")!
        )
        let firstAnchor = HKQueryAnchor(fromValue: 1)
        let secondAnchor = HKQueryAnchor(fromValue: 2)
        let security = SwitchableFileSecurityApplier()
        let store = try trackedStore(
            root: root,
            protectedFileStore: ProtectedFileStore(securityApplier: security)
        )
        try await store.commit(
            typeIdentifier: original.typeIdentifier,
            anchor: firstAnchor,
            snapshots: [original]
        )
        security.shouldFail = true

        do {
            try await store.commit(
                typeIdentifier: original.typeIdentifier,
                anchor: secondAnchor,
                snapshots: [added],
                removedUUIDs: [original.uuid]
            )
            XCTFail("Expected protected state write to fail")
        } catch {
            XCTAssertEqual(error as? StateSecurityTestError, .failed)
        }

        let inMemoryAnchor = try await store.anchor(for: original.typeIdentifier)
        let inMemoryOriginal = try await store.snapshot(for: original.uuid)
        let inMemoryAdded = try await store.snapshot(for: added.uuid)
        XCTAssertEqual(inMemoryAnchor, firstAnchor)
        XCTAssertEqual(inMemoryOriginal, original)
        XCTAssertNil(inMemoryAdded)

        let reloaded = try trackedStore(root: root)
        let persistedAnchor = try await reloaded.anchor(for: original.typeIdentifier)
        let persistedOriginal = try await reloaded.snapshot(for: original.uuid)
        let persistedAdded = try await reloaded.snapshot(for: added.uuid)
        XCTAssertEqual(persistedAnchor, firstAnchor)
        XCTAssertEqual(persistedOriginal, original)
        XCTAssertNil(persistedAdded)
    }

    func testStateFileIsExcludedFromBackup() async throws {
        let root = temporaryDirectory()
        let store = try trackedStore(root: root)
        try await store.commit(
            typeIdentifier: HKQuantityTypeIdentifier.stepCount.rawValue,
            anchor: HKQueryAnchor(fromValue: 1),
            snapshots: []
        )
        let file = root.appendingPathComponent("health-state.sqlite")

        let values = try file.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    func testStrictASCIITimestampsCoverCalendarFractionAndOffsetBoundaries() throws {
        var valid = ["2026-01-01T00:00:00Z", "2026-01-01T00:00:00+08:00", "2026-01-01T00:00:00-00:00",
            "2026-01-01T00:00:00+00:00", "2026-01-01T00:00:00+23:59", "2026-01-01T00:00:00-23:59",
            "2024-02-29T00:00:00Z", "2000-02-29T23:59:59Z", "0001-01-01T00:00:00Z", "9999-12-31T23:59:59Z"]
        for count in 1...9 { valid.append("2026-01-01T12:00:00." + "123456789".prefix(count) + "Z") }
        for value in valid { XCTAssertNoThrow(try RFC3339Timestamp(value), value) }
        let invalid = ["0000-01-01T00:00:00Z", "2026-02-29T00:00:00Z", "2100-02-29T00:00:00Z",
            "2026-02-30T00:00:00Z", "2026-04-31T00:00:00Z", "2026-00-01T00:00:00Z", "2026-13-01T00:00:00Z",
            "2026-01-00T00:00:00Z", "2026-01-01T24:00:00Z", "2026-01-01T23:59:60Z", "2026-01-01T23:60:00Z",
            "2026-01-01T00:00:00+24:00", "2026-01-01T00:00:00-24:00", "2026-01-01T00:00:00+99:99",
            "2026-01-01T00:00:00+08:60", "2026-01-01T12:00:00.Z", "2026-01-01T12:00:00.1234567890Z",
            "2026-01-01t00:00:00Z", "2026-01-01T00:00:00z", " 2026-01-01T00:00:00Z",
            "2026-01-01T00:00:00Z ", "2026-01-01T00:00:00Z\n", "٢٠٢٦-01-01T00:00:00Z", "2026-01-01T00:00:00Zx"]
        for value in invalid { XCTAssertThrowsError(try RFC3339Timestamp(value), value) }
    }

    func testConstructionAndEmptyReadsDoNotTouchDiskAndFirstFailureLeavesNoPublishedFile() async throws {
        let root = temporaryDirectory()
        let security = SwitchableFileSecurityApplier()
        security.shouldFail = true
        let store = try trackedStore(root: root, protectedFileStore: ProtectedFileStore(securityApplier: security))
        try await store.prepare()
        let anchor = try await store.anchor(for: "empty")
        XCTAssertNil(anchor)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        do { try await store.clearAnchors(); XCTFail("Must preserve failure") }
        catch { XCTAssertEqual(error as? StateSecurityTestError, .failed) }
        XCTAssertEqual(security.applyCount, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        security.shouldFail = false
        try await store.clearAnchors()
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("health-state.sqlite").path))
    }

    func testStreamingMigrationPreservesEscapedAnchorAndRawLegacyWorkoutAndNestedMetadata() async throws {
        let root = temporaryDirectory()
        let uuid = UUID()
        let identifier = HKObjectType.workoutType().identifier
        let anchor = HKQueryAnchor(fromValue: 65_535)
        let archived = try NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: true)
        let opaque = Data([0xff, 0xfe, 0xff, 0xff, 0xfe, 0xff])
        let encoder = JSONEncoder()
        let anchorObject = try encoder.encode([identifier: archived, "slash\\\"/😀": opaque])
        XCTAssertTrue(String(decoding: anchorObject, as: UTF8.self).contains("\\/"))
        let raw = """
        {"uuid":"\(uuid.uuidString.lowercased())","typeIdentifier":"\(identifier)",
         "payload":{"workout":{"_0":{"external_uuid":"\(uuid.uuidString)","workout_type":"running","operation":"upsert",
         "start_time":"2026-06-22T08:00:00+08:00","end_time":"2026-06-22T08:30:00+08:00","duration_sec":1800,
         "metadata":{"quote":"\\\"","slash":"\\\\","braces":"{}","emoji":"\\uD83D\\uDE00","nested":{"list":[true,null,3]}}}}}}
        """
        let sampleID = UUID()
        var sampleObject = try JSONSerialization.jsonObject(with: encoder.encode(makeSnapshot(uuid: sampleID))) as! [String: Any]
        var payload = sampleObject["payload"] as! [String: Any]
        var samplePayload = (payload["sample"] as! [String: Any])["_0"] as! [String: Any]
        samplePayload["metadata"] = ["nested": ["items": ["quoted\"", "backslash\\", "{}", "😀"]],
            "crossChunk": String(repeating: "x", count: 270_000) + "\\\"😀"] as [String: Any]
        payload["sample"] = ["_0": samplePayload]
        sampleObject["payload"] = payload
        let sampleBytes = try JSONSerialization.data(withJSONObject: sampleObject)
        let fixture = Data(("{\"snapshots\":{\"\(uuid.uuidString.lowercased())\":" + raw
            + ",\"\(sampleID.uuidString)\":" + String(decoding: sampleBytes, as: UTF8.self)
            + "},\"anchors\":" + String(decoding: anchorObject, as: UTF8.self) + "}\n\t").utf8)
        try writeLegacy(fixture, root: root)
        let store = try trackedStore(root: root)
        try await store.prepare()
        let savedAnchor = try await store.anchor(for: identifier)
        let saved = try await store.snapshot(for: uuid)
        XCTAssertEqual(savedAnchor, anchor)
        XCTAssertEqual(saved, try JSONDecoder().decode(HealthObjectSnapshot.self, from: Data(raw.utf8)))
        XCTAssertEqual(try databaseBlob(root, sql: "SELECT payload_json FROM snapshots WHERE uuid='\(uuid.uuidString)'"), Data(raw.utf8))
        let savedSample = try await store.snapshot(for: sampleID)
        XCTAssertEqual(savedSample, try JSONDecoder().decode(HealthObjectSnapshot.self, from: sampleBytes))
        XCTAssertEqual(try databaseBlob(root, sql: "SELECT payload_json FROM snapshots WHERE uuid='\(sampleID.uuidString)'"), sampleBytes)
        XCTAssertEqual(try databaseBlob(root, sql: "SELECT anchor_data FROM anchors WHERE type_identifier != '\(identifier)'"), opaque)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("health-state.json").path))
    }

    func testEmptyAndMissingLegacyDictionariesAndReverseKeyOrder() async throws {
        for json in ["{\"anchors\":{},\"snapshots\":{}}", "{\"snapshots\":{},\"anchors\":{}}"] {
            let root = temporaryDirectory()
            try writeLegacy(Data(json.utf8), root: root)
            let store = try trackedStore(root: root)
            try await store.prepare()
            let anchor = try await store.anchor(for: "empty")
            XCTAssertNil(anchor)
            await store.close()
        }
    }

    func testFirstLegacyWriteHasOneProtectionHookAndFailurePreservesOriginal() async throws {
        let root = temporaryDirectory()
        let original = Data("{\"anchors\":{},\"snapshots\":{}}".utf8)
        try writeLegacy(original, root: root)
        let security = SwitchableFileSecurityApplier()
        security.shouldFail = true
        let store = try trackedStore(root: root, protectedFileStore: ProtectedFileStore(securityApplier: security))
        do { try await store.clearAnchors(); XCTFail("Protection failure must keep legacy") }
        catch { XCTAssertEqual(error as? StateSecurityTestError, .failed) }
        XCTAssertEqual(security.applyCount, 1)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("health-state.json")), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["health-state.json"])
        security.shouldFail = false
        try await store.commit(typeIdentifier: "new", anchor: HKQueryAnchor(fromValue: 7), snapshots: [])
        XCTAssertEqual(security.applyCount, 2)
        let anchor = try await store.anchor(for: "new")
        XCTAssertEqual(anchor, HKQueryAnchor(fromValue: 7))
    }

    func testInvalidLegacyRecoveryMatrixLeavesOriginalBytesAndCleansStaging() async throws {
        let id = UUID().uuidString
        let invalid = ["{}", "{\"anchors\":{}}", "{\"snapshots\":{}}", "", "{", "{\"anchors\":{}", "{\"anchors\":{},\"snapshots\":{}}garbage",
            "{\"unknown\":{}}", "{\"anchors\":{},\"anchors\":{}}", "{\"anchors\":{\"key\":\"%%%\"}}",
            "{\"anchors\":{},}", "{\"snapshots\":{\"\(id)\":{\"uuid\":\"\(UUID())\",\"typeIdentifier\":\"sample\"}}}",
            "{\"snapshots\":{\"\(id)\":{\"uuid\":\"\(id)\",\"typeIdentifier\":\"\"}}}"]
        for json in invalid {
            let root = temporaryDirectory()
                let bytes = Data(json.utf8)
            try writeLegacy(bytes, root: root)
            let store = try trackedStore(root: root)
            do { try await store.prepare(); XCTFail("Invalid legacy JSON must fail") } catch {}
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("health-state.json")), bytes)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["health-state.json"])
        }
    }

    func testPublishedDatabaseWinsOverStaleLegacyAndRemovesLeftovers() async throws {
        let root = temporaryDirectory()
        let store = try trackedStore(root: root)
        try await store.commit(typeIdentifier: "steps", anchor: HKQueryAnchor(fromValue: 99), snapshots: [])
        await store.close()
        try writeLegacy(Data("{\"anchors\":{},\"snapshots\":{}}".utf8), root: root)
        for name in ["health-state.sqlite.migrating", "health-state.sqlite.migrating-journal", ".health-state.json.old.tmp"] {
            try Data("stale".utf8).write(to: root.appendingPathComponent(name))
        }
        let reopened = try trackedStore(root: root)
        try await reopened.prepare()
        let saved = try await reopened.anchor(for: "steps")
        XCTAssertEqual(saved, HKQueryAnchor(fromValue: 99))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["health-state.sqlite"])
    }

    func testPublishedEmptyCorruptOrIncompleteDatabaseFailsClosedDespiteValidLegacy() async throws {
        for mode in 0...3 {
            let root = temporaryDirectory()
            try writeLegacy(Data("{\"anchors\":{},\"snapshots\":{}}".utf8), root: root)
            let file = root.appendingPathComponent("health-state.sqlite")
            if mode < 2 { try Data((mode == 0 ? "" : "corrupt sqlite").utf8).write(to: file) }
            else {
                var db: OpaquePointer?
                XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
                let sql = mode == 2 ? "CREATE TABLE unrelated(value TEXT)" : "CREATE TABLE meta(key TEXT, value TEXT); INSERT INTO meta VALUES('schema_version','1'),('migration_complete','0')"
                XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
                sqlite3_close(db)
            }
            let original = try Data(contentsOf: file)
            let store = try trackedStore(root: root)
            do { try await store.prepare(); XCTFail("Published corruption must fail closed") } catch {}
            XCTAssertEqual(try Data(contentsOf: file), original)
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("health-state.json").path))
        }
    }

    func testStreamingTwentyThousandSnapshotsHasBoundedMemoryAndPreservesRandomRows() async throws {
        let root = temporaryDirectory()
        let ids = try makeLargeLegacy(root: root, count: 20_000)
        let size = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("health-state.json").path)[.size] as! NSNumber
        let before = residentBytes()
        let sampler = Task.detached {
            var peak = before
            while !Task.isCancelled {
                peak = max(peak, self.residentBytes())
                try? await Task.sleep(for: .milliseconds(1))
            }
            return peak
        }
        defer { sampler.cancel() }
        let store = try trackedStore(root: root)
        let clock = ContinuousClock.now
        try await store.prepare()
        let elapsed = clock.duration(to: .now)
        sampler.cancel()
        let peak = await sampler.value
        let growth = max(0, residentBytes() - before)
        let peakGrowth = max(0, peak - before)
        print("STREAMING_MIGRATION count=20000 bytes=\(size) elapsed=\(elapsed) resident_growth_bytes=\(growth) peak_growth_bytes=\(peakGrowth)")
        XCTAssertLessThan(peakGrowth, 20 * 1024 * 1024)
        for index in [0, 7, 255, 1024, 9999, 19_999] {
            let snapshot = try await store.snapshot(for: ids[index])
            XCTAssertEqual(snapshot, makeSnapshot(uuid: ids[index]))
        }
        let anchor = try await store.anchor(for: "large")
        XCTAssertEqual(anchor, HKQueryAnchor(fromValue: 20_000))
    }

    func testLockDuringStreamingMigrationCleansAndCanRetryWithoutDataLoss() async throws {
        let root = temporaryDirectory()
        let ids = try makeLargeLegacy(root: root, count: 20_000)
        let original = try Data(contentsOf: root.appendingPathComponent("health-state.json"))
        let signal = SyncPauseState()
        let store = try trackedStore(root: root, stopSignal: signal)
        let watcher = Task.detached {
            while !Task.isCancelled {
                let size = (try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("health-state.sqlite.migrating").path)[.size] as? NSNumber)?.intValue ?? 0
                if size > 65_536 { signal.setPaused(true); return }
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
        do { try await store.prepare(); XCTFail("Mid-migration lock must interrupt") }
        catch { XCTAssertEqual(error as? HealthStateStoreError, .protectedDataUnavailable) }
        watcher.cancel()
        await watcher.value
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("health-state.json")), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["health-state.json"])
        signal.setPaused(false)
        try await store.prepare()
        let last = try await store.snapshot(for: ids.last!)
        XCTAssertEqual(last, makeSnapshot(uuid: ids.last!))
    }

    func testStreamingEightyTwoMBMigrationBenchmark() async throws {
        let root = temporaryDirectory()
        let ids = try makeLargeLegacy(root: root, count: 185_000)
        let size = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("health-state.json").path)[.size] as! NSNumber
        let store = try trackedStore(root: root)
        let before = residentBytes()
        let sampler = Task.detached {
            var peak = before
            while !Task.isCancelled {
                peak = max(peak, self.residentBytes())
                try? await Task.sleep(for: .milliseconds(1))
            }
            return peak
        }
        defer { sampler.cancel() }
        let clock = ContinuousClock.now
        try await store.prepare()
        let elapsed = clock.duration(to: .now)
        sampler.cancel()
        let peakGrowth = max(0, await sampler.value - before)
        print("LARGE_STREAMING_MIGRATION count=185000 bytes=\(size) elapsed=\(elapsed) peak_growth_bytes=\(peakGrowth)")
        XCTAssertLessThan(peakGrowth, 20 * 1024 * 1024)
        for index in [0, 65_535, 184_999] {
            let saved = try await store.snapshot(for: ids[index])
            XCTAssertEqual(saved, makeSnapshot(uuid: ids[index]))
        }
        let anchor = try await store.anchor(for: "large")
        XCTAssertEqual(anchor, HKQueryAnchor(fromValue: 185_000))
        await store.close()
    }

    func testExistingDirectoryAndDatabaseHaveStrictPOSIXAndBackupProtection() async throws {
        let root = temporaryDirectory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        XCTAssertEqual(Darwin.chmod(root.path, 0o777), 0)
        try ProtectedFileStore.ensureDirectory(root)
        try ProtectedFileStore.verifySecurity(of: root, permissions: 0o700)
        let store = try trackedStore(root: root)
        try await store.clearAnchors()
        try ProtectedFileStore.verifySecurity(of: root.appendingPathComponent("health-state.sqlite"), permissions: 0o600)
        await store.close()
    }

    func testCloseLockAndTransparentReopenRetainsCommittedState() async throws {
        let root = temporaryDirectory()
        let signal = SyncPauseState()
        let store = try trackedStore(root: root, stopSignal: signal)
        try await store.commit(typeIdentifier: "steps", anchor: HKQueryAnchor(fromValue: 5), snapshots: [])
        await store.close()
        await store.close()
        signal.setPaused(true)
        do { try await store.prepare(); XCTFail("Locked prepare") } catch { XCTAssertEqual(error as? HealthStateStoreError, .protectedDataUnavailable) }
        do { _ = try await store.anchor(for: "steps"); XCTFail("Locked read") } catch { XCTAssertEqual(error as? HealthStateStoreError, .protectedDataUnavailable) }
        do { try await store.clearAnchors(); XCTFail("Locked write") } catch { XCTAssertEqual(error as? HealthStateStoreError, .protectedDataUnavailable) }
        signal.setPaused(false)
        let anchor = try await store.anchor(for: "steps")
        XCTAssertEqual(anchor, HKQueryAnchor(fromValue: 5))
    }

    func testRemoveAllDeletesOnlyOwnedFilesAndFsyncsDirectory() async throws {
        let root = temporaryDirectory()
        let store = try trackedStore(root: root)
        try await store.clearAnchors()
        await store.close()
        let names = ["health-state.sqlite-journal", "health-state.sqlite-wal", "health-state.sqlite-shm", "health-state.sqlite.migrating",
            "health-state.sqlite.migrating-journal", "health-state.sqlite.migrating-wal", "health-state.sqlite.migrating-shm",
            "health-state.json", ".health-state.json.old.tmp", "relay-mode-warehouses.json", "relay-setup.json"]
        for name in names { try Data(name.utf8).write(to: root.appendingPathComponent(name)) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("outbox"), withIntermediateDirectories: true)
        try await store.removeAll()
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)), ["relay-mode-warehouses.json", "relay-setup.json", "outbox"])
        for name in ["relay-mode-warehouses.json", "relay-setup.json"] { XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name)), Data(name.utf8)) }
    }

    private func writeLegacy(_ data: Data, root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try data.write(to: root.appendingPathComponent("health-state.json"))
    }

    private func databaseBlob(_ root: URL, sql: String) throws -> Data {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(root.appendingPathComponent("health-state.sqlite").path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        var query: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &query, nil), SQLITE_OK)
        defer { sqlite3_finalize(query) }
        XCTAssertEqual(sqlite3_step(query), SQLITE_ROW)
        let bytes = try XCTUnwrap(sqlite3_column_blob(query, 0))
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(query, 0)))
    }

    private func makeLargeLegacy(root: URL, count: Int) throws -> [UUID] {
        try writeLegacy(Data("{\"snapshots\":{".utf8), root: root)
        let handle = try FileHandle(forWritingTo: root.appendingPathComponent("health-state.json"))
        defer { try? handle.close() }
        try handle.seekToEnd()
        let encoder = JSONEncoder()
        var ids: [UUID] = []
        for index in 0..<count {
            let id = UUID()
            ids.append(id)
            if index > 0 { try handle.write(contentsOf: Data([44])) }
            try handle.write(contentsOf: Data("\"\(id.uuidString)\":".utf8))
            try handle.write(contentsOf: encoder.encode(makeSnapshot(uuid: id)))
        }
        let data = try NSKeyedArchiver.archivedData(withRootObject: HKQueryAnchor(fromValue: count), requiringSecureCoding: true)
        try handle.write(contentsOf: Data("},\"anchors\":{\"large\":".utf8))
        try handle.write(contentsOf: encoder.encode(data))
        try handle.write(contentsOf: Data("}}".utf8))
        return ids
    }

    private func residentBytes() -> Int {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.resident_size) : 0
    }

    private func assertOldBatchState(
        store: HealthStateStore,
        stepIdentifier: String,
        bodyIdentifier: String,
        oldStep: HealthObjectSnapshot,
        oldBody: HealthObjectSnapshot,
        newStep: HealthObjectSnapshot,
        newBody: HealthObjectSnapshot
    ) async throws {
        let stepAnchor = try await store.anchor(for: stepIdentifier)
        let bodyAnchor = try await store.anchor(for: bodyIdentifier)
        let storedOldStep = try await store.snapshot(for: oldStep.uuid)
        let storedOldBody = try await store.snapshot(for: oldBody.uuid)
        let storedNewStep = try await store.snapshot(for: newStep.uuid)
        let storedNewBody = try await store.snapshot(for: newBody.uuid)
        XCTAssertEqual(stepAnchor, HKQueryAnchor(fromValue: 1))
        XCTAssertEqual(bodyAnchor, HKQueryAnchor(fromValue: 2))
        XCTAssertEqual(storedOldStep, oldStep)
        XCTAssertEqual(storedOldBody, oldBody)
        XCTAssertNil(storedNewStep)
        XCTAssertNil(storedNewBody)
    }

    private func makeSnapshot(
        uuid: UUID,
        typeIdentifier: String = HKQuantityTypeIdentifier.stepCount.rawValue
    ) -> HealthObjectSnapshot {
        HealthObjectSnapshot(
            uuid: uuid,
            typeIdentifier: typeIdentifier,
            payload: .sample(
                HealthSamplePayload(
                    externalUUID: uuid.uuidString,
                    metricType: typeIdentifier == HKQuantityTypeIdentifier.bodyMass.rawValue
                        ? "body_mass_kg"
                        : "steps",
                    originalType: typeIdentifier,
                    operation: .upsert,
                    value: 8,
                    unit: "count",
                    startTime: try! RFC3339Timestamp("2026-07-12T07:00:00+08:00"),
                    endTime: try! RFC3339Timestamp("2026-07-12T08:00:00+08:00"),
                    sourceName: "iPhone",
                    sourceDevice: nil,
                    metadata: nil
                )
            )
        )
    }

    private func temporaryDirectory() -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("HealthStateStoreTests-\(UUID().uuidString)", isDirectory: true)
        fixtureRoots.append(root)
        return root
    }
}

private enum StateSecurityTestError: Error {
    case failed
}

private final class LegacyTimestampDeletionSource: HealthStorePageReading {
    let uuid: UUID
    var deletes = true
    var repeatsExisting = false
    let isHealthDataAvailable = true
    init(uuid: UUID) { self.uuid = uuid }
    func requestReadAuthorization(readTypes: Set<HKObjectType>) async throws {}
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?) async throws -> AnchoredChanges {
        try await anchoredChanges(for: type, anchor: anchor, limit: 100)
    }
    func anchoredChanges(for type: HKSampleType, anchor: HKQueryAnchor?, limit: Int) async throws -> AnchoredChanges {
        if repeatsExisting, type.identifier == HKQuantityTypeIdentifier.stepCount.rawValue {
            let stamp = try RFC3339Timestamp("2026-07-12T10:00:00Z")
            let record = QuantityRecord(uuid: uuid, originalType: type.identifier, value: 8, unit: "count",
                start: stamp, end: stamp, sourceName: "iPhone", sourceDevice: nil)
            return .init(records: [HealthStoreRecord.quantity(record)], deletedUUIDs: [], newAnchor: anchor)
        }
        if deletes, type.identifier == HKQuantityTypeIdentifier.stepCount.rawValue, anchor == HKQueryAnchor(fromValue: 1) {
            return .init(records: [], deletedUUIDs: [uuid], newAnchor: HKQueryAnchor(fromValue: 2))
        }
        return .init(records: [], deletedUUIDs: [], newAnchor: anchor)
    }
}

private final class TimestampTestKeys: PhoneKeyAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    func saveNew(_ data: Data, warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws {
        lock.withLock { values[warehouseID + purpose.rawValue + keyID] = data }
    }
    func load(warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws -> Data {
        try lock.withLock {
            guard let value = values[warehouseID + purpose.rawValue + keyID] else { throw RelayError.unavailableKeychain(errSecItemNotFound) }
            return value
        }
    }
    func delete(warehouseID: String, purpose: RelayKeyPurpose, keyID: String) throws {
        _ = lock.withLock { values.removeValue(forKey: warehouseID + purpose.rawValue + keyID) }
    }
}

private final class SwitchableFileSecurityApplier: FileSecurityApplying {
    var shouldFail = false
    var onApply: (() -> Void)?
    private(set) var applyCount = 0

    func applyCompleteProtection(to file: URL) throws {
        applyCount += 1
        if shouldFail {
            throw StateSecurityTestError.failed
        }
        onApply?()
    }

    func excludeFromBackup(_ file: URL) throws {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableFile = file
        try mutableFile.setResourceValues(values)
    }
}

private final class StateFileFaults: @unchecked Sendable {
    var failSync = false
    var failRemoval: String?
    var events: [String] = []
    func sync(_ directory: URL) throws {
        events.append("sync")
        if failSync { throw POSIXError(.EIO) }
        try ProtectedFileStore.syncDirectory(directory)
    }
    func remove(_ file: URL) throws {
        events.append("remove:" + file.lastPathComponent)
        if file.lastPathComponent == failRemoval { throw POSIXError(.EACCES) }
        try HealthStateStore.unlinkFile(file)
    }
}
