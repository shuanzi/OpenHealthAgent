import HealthKit
import XCTest
@testable import HealthBridge

final class HealthStateStoreTests: XCTestCase {
    func testCommitSecurelyArchivesAnchorAndReloadsIt() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let typeIdentifier = HKQuantityTypeIdentifier.stepCount.rawValue
        let anchor = HKQueryAnchor(fromValue: 42)
        let store = try HealthStateStore(root: root)

        try await store.commit(typeIdentifier: typeIdentifier, anchor: anchor, snapshots: [])

        let reloaded = try HealthStateStore(root: root)
        let loadedAnchor = try await reloaded.anchor(for: typeIdentifier)
        let restored = try XCTUnwrap(loadedAnchor)
        XCTAssertEqual(restored, anchor)

        let stateFile = root.appendingPathComponent("health-state.json")
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: stateFile)) as? [String: Any]
        )
        let anchors = try XCTUnwrap(object["anchors"] as? [String: String])
        let archivedData = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(anchors[typeIdentifier])))
        XCTAssertNotNil(
            try NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: archivedData)
        )
    }

    func testDeleteIndexReturnsKnownSnapshotAndNilForUnknownUUID() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let knownUUID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let snapshot = makeSnapshot(uuid: knownUUID)
        let store = try HealthStateStore(root: root)

        try await store.commit(
            typeIdentifier: snapshot.typeIdentifier,
            anchor: HKQueryAnchor(fromValue: 1),
            snapshots: [snapshot]
        )

        let known = try await store.snapshot(for: knownUUID)
        let unknown = try await store.snapshot(for: UUID())
        XCTAssertEqual(known, snapshot)
        XCTAssertNil(unknown)

        let reloaded = try HealthStateStore(root: root)
        let reloadedKnown = try await reloaded.snapshot(for: knownUUID)
        let reloadedUnknown = try await reloaded.snapshot(for: UUID())
        XCTAssertEqual(reloadedKnown, snapshot)
        XCTAssertNil(reloadedUnknown)
    }

    func testCommitRemovesKnownSnapshotAndPersistsRemoval() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let knownUUID = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
        let snapshot = makeSnapshot(uuid: knownUUID)
        let store = try HealthStateStore(root: root)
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
        let reloaded = try HealthStateStore(root: root)
        let reloadedRemoved = try await reloaded.snapshot(for: knownUUID)
        XCTAssertNil(reloadedRemoved)
    }

    func testCommitWriteFailureDoesNotAdvanceAnchorOrSnapshotIndex() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = makeSnapshot(
            uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000004")!
        )
        let added = makeSnapshot(
            uuid: UUID(uuidString: "00000000-0000-0000-0000-000000000005")!
        )
        let firstAnchor = HKQueryAnchor(fromValue: 1)
        let secondAnchor = HKQueryAnchor(fromValue: 2)
        let security = SwitchableFileSecurityApplier()
        let store = try HealthStateStore(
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

        let reloaded = try HealthStateStore(root: root)
        let persistedAnchor = try await reloaded.anchor(for: original.typeIdentifier)
        let persistedOriginal = try await reloaded.snapshot(for: original.uuid)
        let persistedAdded = try await reloaded.snapshot(for: added.uuid)
        XCTAssertEqual(persistedAnchor, firstAnchor)
        XCTAssertEqual(persistedOriginal, original)
        XCTAssertNil(persistedAdded)
    }

    func testStateFileIsExcludedFromBackup() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HealthStateStore(root: root)
        try await store.commit(
            typeIdentifier: HKQuantityTypeIdentifier.stepCount.rawValue,
            anchor: HKQueryAnchor(fromValue: 1),
            snapshots: []
        )
        let file = root.appendingPathComponent("health-state.json")

        let values = try file.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    private func makeSnapshot(uuid: UUID) -> HealthObjectSnapshot {
        HealthObjectSnapshot(
            uuid: uuid,
            typeIdentifier: HKQuantityTypeIdentifier.stepCount.rawValue,
            payload: .sample(
                HealthSamplePayload(
                    externalUUID: uuid.uuidString,
                    metricType: "steps",
                    originalType: HKQuantityTypeIdentifier.stepCount.rawValue,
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
        FileManager.default.temporaryDirectory
            .appendingPathComponent("HealthStateStoreTests-\(UUID().uuidString)", isDirectory: true)
    }
}

private enum StateSecurityTestError: Error {
    case failed
}

private final class SwitchableFileSecurityApplier: FileSecurityApplying {
    var shouldFail = false

    func applyCompleteProtection(to file: URL) throws {
        if shouldFail {
            throw StateSecurityTestError.failed
        }
    }

    func excludeFromBackup(_ file: URL) throws {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableFile = file
        try mutableFile.setResourceValues(values)
    }
}
