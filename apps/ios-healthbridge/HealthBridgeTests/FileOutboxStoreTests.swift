import HealthKit
import XCTest
@testable import HealthBridge

final class FileOutboxStoreTests: XCTestCase {
    func testLocalPendingCountIncludesFailedAndManualRetryRequeuesTerminalFailure() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try FileOutboxStore(root: root)
        let sentID = try await store.enqueue(makeBatch())
        let failedID = try await store.enqueue(makeBatch(batchID: "batch-2"))
        try await store.markFailed(failedID, category: .conflict, retryAt: nil)

        var pendingCount = await store.localPendingCount()
        XCTAssertEqual(pendingCount, 2)
        try await store.markSent(sentID)
        pendingCount = await store.localPendingCount()
        XCTAssertEqual(pendingCount, 1)

        try await store.retryAllFailed()

        let retried = try await store.item(failedID)
        XCTAssertEqual(retried.state, .pending)
        XCTAssertNil(retried.failureCategory)
        XCTAssertNil(retried.nextRetryAt)
        pendingCount = await store.localPendingCount()
        XCTAssertEqual(pendingCount, 1)
    }

    func testFailedItemCategoriesReloadInStableCreatedOrder() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try FileOutboxStore(root: root)
        let later = try await store.enqueue(
            makeBatch(batchID: "batch-later"),
            now: Date(timeIntervalSince1970: 2)
        )
        let earlier = try await store.enqueue(
            makeBatch(batchID: "batch-earlier"),
            now: Date(timeIntervalSince1970: 1)
        )
        let terminal = try await store.enqueue(
            makeBatch(batchID: "batch-terminal"),
            now: Date(timeIntervalSince1970: 3)
        )
        let sent = try await store.enqueue(
            makeBatch(batchID: "batch-sent"),
            now: Date(timeIntervalSince1970: 0)
        )
        try await store.markFailed(later, category: .network, retryAt: Date.distantFuture)
        try await store.markFailed(earlier, category: .timeout, retryAt: Date.distantFuture)
        try await store.markFailed(terminal, category: .conflict, retryAt: nil)
        try await store.markSent(sent)

        let reloaded = try FileOutboxStore(root: root)
        let categories = try await reloaded.failedItemCategories()

        XCTAssertEqual(categories, [.timeout, .network, .conflict])
    }

    func testRetryScheduledFailuresRequeuesOnlyRetryableCategoriesWithSchedules() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try FileOutboxStore(root: root)
        var retryableIDs: [UUID] = []
        for (index, category) in [
            OutboxFailureCategory.network,
            .timeout,
            .server,
            .timestampCollision,
        ].enumerated() {
            let id = try await store.enqueue(
                makeBatch(batchID: "retryable-\(index)")
            )
            try await store.markFailed(id, category: category, retryAt: .distantFuture)
            retryableIDs.append(id)
        }
        var terminalIDs: [UUID] = []
        for (index, category) in [
            OutboxFailureCategory.contract,
            .pairing,
            .conflict,
        ].enumerated() {
            let id = try await store.enqueue(
                makeBatch(batchID: "terminal-\(index)")
            )
            try await store.markFailed(id, category: category, retryAt: nil)
            terminalIDs.append(id)
        }

        try await store.retryScheduledFailures()

        for id in retryableIDs {
            let item = try await store.item(id)
            XCTAssertEqual(item.state, .pending)
            XCTAssertNil(item.failureCategory)
            XCTAssertNil(item.nextRetryAt)
        }
        for id in terminalIDs {
            let item = try await store.item(id)
            XCTAssertEqual(item.state, .failed)
            XCTAssertNil(item.nextRetryAt)
        }
    }

    func testReloadedFailedItemWithoutCategoryFailsCategoryQuery() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try FileOutboxStore(root: root)
        let id = try await store.enqueue(makeBatch())
        var invalid = try await store.item(id)
        invalid.state = .failed
        invalid.failureCategory = nil
        let file = outboxFile(root: root, id: id)
        try JSONEncoder().encode(invalid).write(to: file)
        let reloaded = try FileOutboxStore(root: root)

        do {
            _ = try await reloaded.failedItemCategories()
            XCTFail("Expected invalid persisted failed item to be rejected")
        } catch {
            XCTAssertEqual(error as? OutboxStoreError, .missingFailureCategory(id))
        }
    }

    func testEnqueuePersistsPendingItemAndReloads() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let batch = makeBatch()
        let store = try FileOutboxStore(root: root)

        let id = try await store.enqueue(batch, now: Date(timeIntervalSince1970: 1))
        let item = try await store.item(id)

        XCTAssertEqual(item.id, id)
        XCTAssertEqual(item.batch, batch)
        XCTAssertEqual(item.state, .pending)
        XCTAssertEqual(item.attemptCount, 0)
        XCTAssertNil(item.lastAttemptTimestamp)
        XCTAssertNil(item.nextRetryAt)
        XCTAssertNil(item.failureCategory)

        let reloaded = try FileOutboxStore(root: root)
        let reloadedItem = try await reloaded.item(id)
        let reloadedBody = try await reloaded.body(for: id)
        let originalBody = try await store.body(for: id)
        XCTAssertEqual(reloadedItem, item)
        XCTAssertEqual(reloadedBody, originalBody)
    }

    func testRetryKeepsStableBatchAndBody() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let batch = makeBatch()
        let store = try FileOutboxStore(root: root)
        let id = try await store.enqueue(batch)
        let original = try await store.body(for: id)

        try await store.markFailed(
            id,
            category: .network,
            retryAt: Date(timeIntervalSince1970: 10)
        )
        var failed = try await store.item(id)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.attemptCount, 1)
        XCTAssertEqual(failed.nextRetryAt, Date(timeIntervalSince1970: 10))
        XCTAssertEqual(failed.failureCategory, .network)

        let failedReload = try FileOutboxStore(root: root)
        failed = try await failedReload.item(id)
        let failedBody = try await failedReload.body(for: id)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failedBody, original)

        try await failedReload.retry(id, now: Date(timeIntervalSince1970: 11))
        let retried = try await failedReload.item(id)
        let retriedBody = try await failedReload.body(for: id)
        XCTAssertEqual(retried.state, .pending)
        XCTAssertEqual(retried.attemptCount, 1)
        XCTAssertNil(retried.nextRetryAt)
        XCTAssertNil(retried.failureCategory)
        XCTAssertEqual(retriedBody, original)
        XCTAssertEqual(retried.batch.batchID, batch.batchID)

        try await failedReload.markSent(id, at: Date(timeIntervalSince1970: 12))
        let sent = try await failedReload.item(id)
        XCTAssertEqual(sent.state, .sent)
    }

    func testPrepareUploadPersistsTimestampBeforeReturningStableBody() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try FileOutboxStore(root: root)
        let id = try await store.enqueue(makeBatch())
        let originalBody = try await store.body(for: id)

        let prepared = try await store.prepareUpload(id, nowTimestamp: 100)

        XCTAssertEqual(prepared.body, originalBody)
        XCTAssertEqual(prepared.batchID, "batch-1")
        XCTAssertEqual(prepared.timestamp, 100)
        let reloaded = try FileOutboxStore(root: root)
        let reloadedItem = try await reloaded.item(id)
        XCTAssertEqual(reloadedItem.lastAttemptTimestamp, 100)
    }

    func testPrepareUploadAfterCrashRejectsSameSecondAndRecoversAtNextRealSecond() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try FileOutboxStore(root: root)
        let id = try await store.enqueue(makeBatch())
        let first = try await store.prepareUpload(id, nowTimestamp: 100)

        let reloaded = try FileOutboxStore(root: root)
        do {
            _ = try await reloaded.prepareUpload(id, nowTimestamp: 100)
            XCTFail("Expected timestamp collision")
        } catch {
            XCTAssertEqual(
                error as? OutboxStoreError,
                .timestampCollision(now: 100, lastAttempt: 100)
            )
        }
        let unchanged = try await reloaded.item(id)
        let nextSecond = try await reloaded.prepareUpload(id, nowTimestamp: 101)

        XCTAssertEqual(unchanged.state, .pending)
        XCTAssertEqual(unchanged.lastAttemptTimestamp, 100)
        XCTAssertEqual([first.timestamp, nextSecond.timestamp], [100, 101])
        XCTAssertEqual(first.body, nextSecond.body)
        XCTAssertEqual(first.batchID, nextSecond.batchID)
    }

    func testMoreThan512OtherAttemptsCannotEvictPersistedReplayProtection() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try FileOutboxStore(root: root)
        let primary = try await store.enqueue(makeBatch())
        _ = try await store.prepareUpload(primary, nowTimestamp: 100)
        for _ in 0..<513 {
            let other = try await store.enqueue(makeBatch())
            _ = try await store.prepareUpload(other, nowTimestamp: 100)
        }

        let reloaded = try FileOutboxStore(root: root)
        do {
            _ = try await reloaded.prepareUpload(primary, nowTimestamp: 100)
            XCTFail("Expected timestamp collision")
        } catch {
            XCTAssertEqual(
                error as? OutboxStoreError,
                .timestampCollision(now: 100, lastAttempt: 100)
            )
        }
        let retried = try await reloaded.prepareUpload(primary, nowTimestamp: 101)

        XCTAssertEqual(retried.timestamp, 101)
    }

    func testPrepareUploadRejectsClockRollbackWithoutChangingPersistedTimestamp() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try FileOutboxStore(root: root)
        let id = try await store.enqueue(makeBatch())
        _ = try await store.prepareUpload(id, nowTimestamp: 1_000)

        do {
            _ = try await store.prepareUpload(id, nowTimestamp: 701)
            XCTFail("Expected timestamp collision")
        } catch {
            XCTAssertEqual(
                error as? OutboxStoreError,
                .timestampCollision(now: 701, lastAttempt: 1_000)
            )
        }
        let unchanged = try await store.item(id)
        XCTAssertEqual(unchanged.state, .pending)
        XCTAssertEqual(unchanged.lastAttemptTimestamp, 1_000)
    }

    func testReloadsExplicitLegacyJSONWithoutLastAttemptTimestamp() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let outboxRoot = root.appendingPathComponent("outbox", isDirectory: true)
        try FileManager.default.createDirectory(
            at: outboxRoot,
            withIntermediateDirectories: true
        )
        let id = UUID(uuidString: "00000000-0000-0000-0000-000000000099")!
        let fixture = Data(
            #"""
            {
              "id": "00000000-0000-0000-0000-000000000099",
              "batch": {
                "device_id": "legacy-device",
                "batch_id": "legacy-batch",
                "sent_at": "2026-07-12T08:00:00+08:00",
                "source": "healthkit",
                "samples": [],
                "workouts": [],
                "sleep_segments": []
              },
              "state": "pending",
              "createdAt": 0,
              "attemptCount": 0
            }
            """#.utf8
        )
        try fixture.write(to: outboxRoot.appendingPathComponent("\(id.uuidString).json"))

        let store = try FileOutboxStore(root: root)
        let item = try await store.item(id)

        XCTAssertEqual(item.batch.batchID, "legacy-batch")
        XCTAssertEqual(item.state, .pending)
        XCTAssertNil(item.lastAttemptTimestamp)
        XCTAssertNil(item.checkpoint)
    }

    func testCheckpointedItemsReloadInCreatedOrderAndClearAtomically() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try FileOutboxStore(root: root)
        let laterID = try await store.enqueue(
            batch: makeBatch(),
            checkpoint: makeCheckpoint(anchor: 2),
            now: Date(timeIntervalSince1970: 2)
        )
        let earlierID = try await store.enqueue(
            batch: makeBatch(),
            checkpoint: makeCheckpoint(anchor: 1),
            now: Date(timeIntervalSince1970: 1)
        )
        _ = try await store.enqueue(makeBatch(), now: Date(timeIntervalSince1970: 0))

        let reloaded = try FileOutboxStore(root: root)
        let ids = await reloaded.checkpointedItemIDs()

        XCTAssertEqual(ids, [earlierID, laterID])
        let earlierCheckpoint = try await reloaded.checkpoint(for: earlierID)
        XCTAssertEqual(earlierCheckpoint, makeCheckpoint(anchor: 1))
        try await reloaded.markCheckpointCommitted(earlierID)
        let clearedItem = try await reloaded.item(earlierID)
        let remainingIDs = await reloaded.checkpointedItemIDs()
        XCTAssertNil(clearedItem.checkpoint)
        XCTAssertEqual(clearedItem.batch.samples.count, 1)
        XCTAssertEqual(remainingIDs, [laterID])
    }

    func testMarkSentRetainsRecoveryDataUntilCheckpointClearsThenRemovesHealthPayload() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let batch = makeBatch()
        let store = try FileOutboxStore(root: root)
        let id = try await store.enqueue(
            batch: batch,
            checkpoint: makeCheckpoint(anchor: 7)
        )

        try await store.markSent(id, at: Date(timeIntervalSince1970: 20))

        var sent = try await store.item(id)
        XCTAssertEqual(sent.state, .sent)
        XCTAssertEqual(sent.batch.samples, batch.samples)
        XCTAssertNotNil(sent.checkpoint)

        try await store.markCheckpointCommitted(id)

        sent = try await store.item(id)
        XCTAssertNil(sent.checkpoint)
        XCTAssertTrue(sent.batch.samples.isEmpty)
        XCTAssertTrue(sent.batch.workouts.isEmpty)
        XCTAssertTrue(sent.batch.sleepSegments.isEmpty)
        let persisted = try String(contentsOf: outboxFile(root: root, id: id), encoding: .utf8)
        XCTAssertFalse(persisted.contains(batch.samples[0].externalUUID))
        XCTAssertFalse(persisted.contains("sensitive-source"))
    }

    func testMarkSentPersistsStateAndRemovesHealthPayload() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let batch = makeBatch()
        let store = try FileOutboxStore(root: root)
        let id = try await store.enqueue(batch)

        try await store.markSent(id, at: Date(timeIntervalSince1970: 20))

        let sent = try await store.item(id)
        XCTAssertEqual(sent.state, .sent)
        XCTAssertEqual(sent.sentAt, Date(timeIntervalSince1970: 20))
        XCTAssertEqual(sent.batch.batchID, batch.batchID)
        XCTAssertEqual(sent.batch.deviceID, batch.deviceID)
        XCTAssertTrue(sent.batch.samples.isEmpty)
        XCTAssertTrue(sent.batch.workouts.isEmpty)
        XCTAssertTrue(sent.batch.sleepSegments.isEmpty)

        let file = outboxFile(root: root, id: id)
        let persisted = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(persisted.contains(batch.samples[0].externalUUID))
        XCTAssertFalse(persisted.contains("sensitive-source"))

        let reloaded = try FileOutboxStore(root: root)
        let reloadedItem = try await reloaded.item(id)
        XCTAssertEqual(reloadedItem, sent)
    }

    func testReloadPreservesExactDateRepresentation() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let createdAt = Date(
            timeIntervalSinceReferenceDate: Double(bitPattern: 4_740_040_550_422_733_019)
        )
        let store = try FileOutboxStore(root: root)
        let id = try await store.enqueue(makeBatch(), now: createdAt)

        let reloaded = try FileOutboxStore(root: root)
        let reloadedItem = try await reloaded.item(id)

        XCTAssertEqual(reloadedItem.createdAt, createdAt)
    }

    func testReloadDoesNotDecodeHealthStateFileWhenStoresShareRoot() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let outbox = try FileOutboxStore(root: root)
        let id = try await outbox.enqueue(makeBatch())
        let state = try HealthStateStore(root: root)
        try await state.commit(
            typeIdentifier: HKQuantityTypeIdentifier.stepCount.rawValue,
            anchor: HKQueryAnchor(fromValue: 1),
            snapshots: []
        )

        let reloaded = try FileOutboxStore(root: root)
        let reloadedItem = try await reloaded.item(id)

        XCTAssertEqual(reloadedItem.batch.batchID, "batch-1")
    }

    func testOutboxFileIsExcludedFromBackup() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try FileOutboxStore(root: root)
        let id = try await store.enqueue(makeBatch())
        let file = outboxFile(root: root, id: id)

        let values = try file.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    func testProtectedWriteStagesAndSecuresBeforePublishing() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("protected.json")
        let data = Data("stable-body".utf8)
        let applier = RecordingSecurityApplier(destination: file, expectedData: data)
        let store = ProtectedFileStore(securityApplier: applier)

        try store.write(data, to: file)

        XCTAssertEqual(applier.steps, [.protection, .backup])
        XCTAssertEqual(try Data(contentsOf: file), data)
        let values = try file.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    func testProtectionFailureLeavesNoPublishedOrStagedPayload() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("protected.json")
        let store = ProtectedFileStore(
            securityApplier: FailingSecurityApplier(failure: .protection)
        )

        XCTAssertThrowsError(try store.write(Data("body".utf8), to: file)) { error in
            XCTAssertEqual(error as? FileSecurityTestError, .protection)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testBackupExclusionFailurePreservesExistingDestinationAndCleansStage() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("protected.json")
        let original = Data("original".utf8)
        try original.write(to: file)
        let store = ProtectedFileStore(
            securityApplier: FailingSecurityApplier(failure: .backup)
        )

        XCTAssertThrowsError(try store.write(Data("body".utf8), to: file)) { error in
            XCTAssertEqual(error as? FileSecurityTestError, .backup)
        }
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: root.path),
            [file.lastPathComponent]
        )
    }

    func testReplacementFailurePreservesExistingDestinationAndCleansStage() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("protected.json")
        let original = Data("original".utf8)
        try original.write(to: file)
        let store = ProtectedFileStore(
            securityApplier: RecordingSecurityApplier(
                destination: file,
                expectedData: Data("replacement".utf8),
                expectsExistingDestination: true
            ),
            publisher: ThrowingFilePublisher()
        )

        XCTAssertThrowsError(try store.write(Data("replacement".utf8), to: file)) { error in
            XCTAssertEqual(error as? FileSecurityTestError, .publish)
        }
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: root.path),
            [file.lastPathComponent]
        )
    }

    func testSuccessfulReplacementPublishesStagedSecurityMetadata() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("protected.json")
        try Data("original".utf8).write(to: file)
        var oldValues = URLResourceValues()
        oldValues.isExcludedFromBackup = false
        var mutableFile = file
        try mutableFile.setResourceValues(oldValues)
        XCTAssertEqual(
            try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup,
            false
        )

        try ProtectedFileStore().write(Data("replacement".utf8), to: file)

        XCTAssertEqual(try Data(contentsOf: file), Data("replacement".utf8))
        XCTAssertEqual(
            try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup,
            true
        )
    }

    func testAtomicPublisherUsesNewMetadataOnlyForReplacement() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let destination = root.appendingPathComponent("destination.json")
        let staged = root.appendingPathComponent("staged.json")
        try Data("old".utf8).write(to: destination)
        try Data("new".utf8).write(to: staged)
        let replacer = RecordingFileReplacer()
        let publisher = AtomicFilePublisher(replacer: replacer)

        try publisher.publish(staged, to: destination)

        XCTAssertEqual(replacer.options, [.usingNewMetadataOnly])
        XCTAssertEqual(replacer.destinations, [destination])
        XCTAssertEqual(replacer.stagedFiles, [staged])
    }

    private func makeBatch(batchID: String = "batch-1") -> IngestBatch {
        IngestBatch(
            deviceID: "device-1",
            batchID: batchID,
            sentAt: try! RFC3339Timestamp("2026-07-12T08:00:00+08:00"),
            source: .healthkit,
            samples: [
                HealthSamplePayload(
                    externalUUID: "00000000-0000-0000-0000-000000000001",
                    metricType: "steps",
                    originalType: "HKQuantityTypeIdentifierStepCount",
                    operation: .upsert,
                    value: 42,
                    unit: "count",
                    startTime: try! RFC3339Timestamp("2026-07-12T07:00:00+08:00"),
                    endTime: try! RFC3339Timestamp("2026-07-12T08:00:00+08:00"),
                    sourceName: "sensitive-source",
                    sourceDevice: nil,
                    metadata: nil
                ),
            ],
            workouts: [],
            sleepSegments: []
        )
    }

    private func makeCheckpoint(anchor: Int) -> HealthStateCheckpoint {
        HealthStateCheckpoint(
            changes: [
                HealthStateCheckpoint.Change(
                    typeIdentifier: HKQuantityTypeIdentifier.stepCount.rawValue,
                    anchorData: try! NSKeyedArchiver.archivedData(
                        withRootObject: HKQueryAnchor(fromValue: anchor),
                        requiringSecureCoding: true
                    ),
                    snapshots: [],
                    removedUUIDs: []
                ),
            ]
        )
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("FileOutboxStoreTests-\(UUID().uuidString)", isDirectory: true)
    }

    private func outboxFile(root: URL, id: UUID) -> URL {
        root.appendingPathComponent("outbox", isDirectory: true)
            .appendingPathComponent("\(id.uuidString).json")
    }
}

private enum FileSecurityStep: Equatable {
    case protection
    case backup
}

private final class RecordingSecurityApplier: FileSecurityApplying {
    private let destination: URL
    private let expectedData: Data
    private let expectsExistingDestination: Bool
    private(set) var steps: [FileSecurityStep] = []

    init(
        destination: URL,
        expectedData: Data,
        expectsExistingDestination: Bool = false
    ) {
        self.destination = destination
        self.expectedData = expectedData
        self.expectsExistingDestination = expectsExistingDestination
    }

    func applyCompleteProtection(to file: URL) throws {
        try verifyStage(file)
        steps.append(.protection)
    }

    func excludeFromBackup(_ file: URL) throws {
        try verifyStage(file)
        steps.append(.backup)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableFile = file
        try mutableFile.setResourceValues(values)
    }

    private func verifyStage(_ file: URL) throws {
        XCTAssertNotEqual(file, destination)
        XCTAssertEqual(try Data(contentsOf: file), expectedData)
        XCTAssertEqual(
            FileManager.default.fileExists(atPath: destination.path),
            expectsExistingDestination
        )
    }
}

private enum FileSecurityTestError: Error {
    case protection
    case backup
    case publish
}

private struct FailingSecurityApplier: FileSecurityApplying {
    let failure: FileSecurityTestError

    func applyCompleteProtection(to file: URL) throws {
        if failure == .protection {
            throw failure
        }
    }

    func excludeFromBackup(_ file: URL) throws {
        if failure == .backup {
            throw failure
        }
    }
}

private struct ThrowingFilePublisher: FilePublishing {
    func publish(_ stagedFile: URL, to destination: URL) throws {
        throw FileSecurityTestError.publish
    }
}

private final class RecordingFileReplacer: FileReplacing {
    private(set) var options: [FileManager.ItemReplacementOptions] = []
    private(set) var destinations: [URL] = []
    private(set) var stagedFiles: [URL] = []

    func replaceItem(
        at destination: URL,
        with stagedFile: URL,
        options: FileManager.ItemReplacementOptions
    ) throws {
        self.options.append(options)
        destinations.append(destination)
        stagedFiles.append(stagedFile)
    }
}
