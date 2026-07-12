import XCTest
@testable import HealthBridge

final class FileOutboxStoreTests: XCTestCase {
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

        let file = root.appendingPathComponent("\(id.uuidString).json")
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

    func testOutboxFileIsExcludedFromBackup() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try FileOutboxStore(root: root)
        let id = try await store.enqueue(makeBatch())
        let file = root.appendingPathComponent("\(id.uuidString).json")

        let values = try file.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    func testProtectedWriteCompletesBeforeRequestingCompleteProtection() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("protected.json")
        let data = Data("stable-body".utf8)
        let applier = RecordingProtectionApplier(expectedData: data)
        let store = ProtectedFileStore(protectionApplier: applier)

        try store.write(data, to: file)

        XCTAssertEqual(applier.protections, [.complete])
        XCTAssertEqual(applier.files, [file])
        XCTAssertEqual(try Data(contentsOf: file), data)
        let values = try file.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    func testProtectedWritePropagatesProtectionFailure() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("protected.json")
        let store = ProtectedFileStore(protectionApplier: ThrowingProtectionApplier())

        XCTAssertThrowsError(try store.write(Data("body".utf8), to: file)) { error in
            XCTAssertEqual(error as? ProtectionTestError, .failed)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    private func makeBatch() -> IngestBatch {
        IngestBatch(
            deviceID: "device-1",
            batchID: "batch-1",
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

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("FileOutboxStoreTests-\(UUID().uuidString)", isDirectory: true)
    }
}

private final class RecordingProtectionApplier: FileProtectionApplying {
    private let expectedData: Data
    private(set) var protections: [FileProtectionType] = []
    private(set) var files: [URL] = []

    init(expectedData: Data) {
        self.expectedData = expectedData
    }

    func apply(_ protection: FileProtectionType, to file: URL) throws {
        XCTAssertEqual(try Data(contentsOf: file), expectedData)
        protections.append(protection)
        files.append(file)
    }
}

private enum ProtectionTestError: Error {
    case failed
}

private struct ThrowingProtectionApplier: FileProtectionApplying {
    func apply(_ protection: FileProtectionType, to file: URL) throws {
        throw ProtectionTestError.failed
    }
}
