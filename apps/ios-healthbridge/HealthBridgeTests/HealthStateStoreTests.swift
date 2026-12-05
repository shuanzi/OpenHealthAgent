import HealthKit
import XCTest
@testable import HealthBridge

final class HealthStateStoreTests: XCTestCase {
    func testLegacyWorkoutSnapshotDecodesAndLoadsPersistedHealthStateWithoutMigration() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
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
        let store = try HealthStateStore(root: root)
        let loaded = try await store.snapshot(for: uuid)
        XCTAssertEqual(loaded, snapshot)
        try await store.clearAnchors()
        let reloaded = try HealthStateStore(root: root)
        let retained = try await reloaded.snapshot(for: uuid)
        XCTAssertEqual(retained, snapshot)
    }

    func testClearAnchorsPreservesEverySnapshotAcrossReload() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HealthStateStore(root: root)
        let snapshots = [makeSnapshot(uuid: UUID(), typeIdentifier: HKQuantityTypeIdentifier.stepCount.rawValue),
                         makeSnapshot(uuid: UUID(), typeIdentifier: HKQuantityTypeIdentifier.bodyMass.rawValue)]
        for snapshot in snapshots {
            try await store.commit(typeIdentifier: snapshot.typeIdentifier, anchor: HKQueryAnchor(fromValue: 42),
                                   snapshots: [snapshot])
        }

        try await store.clearAnchors()

        let reloaded = try HealthStateStore(root: root)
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
        defer { try? FileManager.default.removeItem(at: root) }
        let security = SwitchableFileSecurityApplier()
        let store = try HealthStateStore(root: root, protectedFileStore: ProtectedFileStore(securityApplier: security))
        let snapshot = makeSnapshot(uuid: UUID())
        try await store.commit(typeIdentifier: snapshot.typeIdentifier, anchor: HKQueryAnchor(fromValue: 42), snapshots: [snapshot])
        security.shouldFail = true
        do { try await store.clearAnchors(); XCTFail("protected write must fail") }
        catch { XCTAssertEqual(error as? StateSecurityTestError, .failed) }
        let reloaded = try HealthStateStore(root: root)
        for candidate in [store, reloaded] {
            let anchor = try await candidate.anchor(for: snapshot.typeIdentifier)
            let saved = try await candidate.snapshot(for: snapshot.uuid)
            XCTAssertEqual(anchor, HKQueryAnchor(fromValue: 42))
            XCTAssertEqual(saved, snapshot)
        }
    }

    func testBatchCommitPersistsAllTypeMutationsWithOneProtectedWrite() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let security = SwitchableFileSecurityApplier()
        let store = try HealthStateStore(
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
        let reloaded = try HealthStateStore(root: root)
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
        defer { try? FileManager.default.removeItem(at: root) }
        let security = SwitchableFileSecurityApplier()
        let store = try HealthStateStore(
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
        let reloaded = try HealthStateStore(root: root)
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

    func testCheckpointSecurelyArchivesAnchorAndRepeatedCommitIsIdempotent() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let identifier = HKQuantityTypeIdentifier.stepCount.rawValue
        let anchor = HKQueryAnchor(fromValue: 43)
        let snapshot = makeSnapshot(
            uuid: UUID(uuidString: "30000000-0000-0000-0000-000000000001")!,
            typeIdentifier: identifier
        )
        let store = try HealthStateStore(root: root)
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
        let reloaded = try HealthStateStore(root: root)
        let reloadedAnchor = try await reloaded.anchor(for: identifier)
        let reloadedSnapshot = try await reloaded.snapshot(for: snapshot.uuid)
        XCTAssertEqual(reloadedAnchor, anchor)
        XCTAssertEqual(reloadedSnapshot, snapshot)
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
        FileManager.default.temporaryDirectory
            .appendingPathComponent("HealthStateStoreTests-\(UUID().uuidString)", isDirectory: true)
    }
}

private enum StateSecurityTestError: Error {
    case failed
}

private final class SwitchableFileSecurityApplier: FileSecurityApplying {
    var shouldFail = false
    private(set) var applyCount = 0

    func applyCompleteProtection(to file: URL) throws {
        applyCount += 1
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
