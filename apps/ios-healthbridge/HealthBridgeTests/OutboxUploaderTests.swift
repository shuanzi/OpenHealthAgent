import Foundation
import XCTest
@testable import HealthBridge

final class OutboxUploaderTests: XCTestCase {
    override func tearDown() {
        MockURLProtocol.handler = nil
        super.tearDown()
    }

    func testOutcomePrioritizesTerminalFailureOverEarlierRetryableFailure() {
        let outcome = OutboxUploadOutcome(
            attemptedCount: 2,
            sentCount: 0,
            failureCategories: [.network, .conflict]
        )
        XCTAssertEqual(outcome.firstFailure, .conflict)
    }

    func testSuccessfulUploadMarksPendingItemSentAtProvidedTime() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        MockURLProtocol.handler = { request in
            Self.response(request, status: 202, batchID: fixture.batch.batchID)
        }

        try await fixture.uploader.uploadEligible(now: date(10))

        let item = try await fixture.store.item(fixture.id)
        XCTAssertEqual(item.state, .sent)
        XCTAssertEqual(item.sentAt, date(10))
        XCTAssertTrue(item.batch.samples.isEmpty)
    }

    func testUploadTimestampIsPersistedBeforeNetworkStarts() async throws {
        let fixture = try await makeFixture(timestamp: { 1_720_700_123 })
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        MockURLProtocol.handler = { request in
            let file = fixture.root.appendingPathComponent("outbox", isDirectory: true)
                .appendingPathComponent("\(fixture.id.uuidString).json")
            let persisted = try JSONDecoder().decode(
                OutboxItem.self,
                from: Data(contentsOf: file)
            )
            let timestamp = try XCTUnwrap(
                request.value(forHTTPHeaderField: "X-Timestamp")
            )
            XCTAssertEqual(
                persisted.lastAttemptTimestamp,
                Int(timestamp)
            )
            return Self.response(request, status: 202, batchID: fixture.batch.batchID)
        }

        try await fixture.uploader.uploadEligible(now: date(10))

        let sent = try await fixture.store.item(fixture.id)
        XCTAssertEqual(sent.state, .sent)
    }

    func testTerminalFailuresStayFailedWithoutAutomaticRetry() async throws {
        for (status, category) in [
            (400, OutboxFailureCategory.contract),
            (401, OutboxFailureCategory.pairing),
            (409, OutboxFailureCategory.conflict),
        ] {
            let fixture = try await makeFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            var requestCount = 0
            MockURLProtocol.handler = { request in
                requestCount += 1
                return Self.response(request, status: status, batchID: fixture.batch.batchID)
            }

            let firstOutcome = try await fixture.uploader.uploadEligible(now: date(10))
            try await fixture.uploader.uploadEligible(now: date(10_000))

            let item = try await fixture.store.item(fixture.id)
            XCTAssertEqual(requestCount, 1)
            XCTAssertEqual(item.state, .failed)
            XCTAssertEqual(item.attemptCount, 1)
            XCTAssertNil(item.nextRetryAt)
            XCTAssertEqual(item.failureCategory, category)
            XCTAssertEqual(firstOutcome.failureCategories, [category])
        }
    }

    func testRetryableFailuresUseCappedExponentialScheduleAndCategories() async throws {
        let cases: [(OutboxFailureCategory, Error?)] = [
            (.server, nil),
            (.network, URLError(.networkConnectionLost)),
            (.timeout, URLError(.timedOut)),
        ]
        for (category, transportError) in cases {
            let fixture = try await makeFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            MockURLProtocol.handler = { request in
                if let transportError {
                    throw transportError
                }
                return Self.response(request, status: 503, batchID: fixture.batch.batchID)
            }

            try await fixture.uploader.uploadEligible(now: date(20))

            let item = try await fixture.store.item(fixture.id)
            XCTAssertEqual(item.state, .failed)
            XCTAssertEqual(item.failureCategory, category)
            XCTAssertEqual(item.nextRetryAt, date(21))
        }

        let retryClock = UploaderTimestampSequence(
            (0..<11).map { 1_720_700_000 + $0 }
        )
        let capped = try await makeFixture(timestamp: retryClock.next)
        defer { try? FileManager.default.removeItem(at: capped.root) }
        MockURLProtocol.handler = { request in
            Self.response(request, status: 503, batchID: capped.batch.batchID)
        }
        var now = date(0)
        for expectedDelay in [1, 2, 4, 8, 16, 32, 64, 128, 256, 300, 300] {
            try await capped.uploader.uploadEligible(now: now)
            let item = try await capped.store.item(capped.id)
            let retryAt = try XCTUnwrap(item.nextRetryAt)
            XCTAssertEqual(retryAt.timeIntervalSince(now), TimeInterval(expectedDelay))
            now = retryAt
        }
    }

    func testDeviceClockAtServerPlus300WaitsForNextRealSecondBeforeRetry() async throws {
        let serverTimestamp = 1_720_700_200
        let deviceTimestamp = serverTimestamp + 300
        let fixture = try await makeFixture(timestamp: { deviceTimestamp })
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let originalBody = try await fixture.store.body(for: fixture.id)
        var requests: [URLRequest] = []
        var bodies: [Data?] = []
        MockURLProtocol.handler = { request in
            requests.append(request)
            bodies.append(MockURLProtocol.body(for: request))
            if requests.count == 1 {
                throw URLError(.networkConnectionLost)
            }
            return Self.response(request, status: 202, batchID: fixture.batch.batchID)
        }

        try await fixture.uploader.uploadEligible(now: date(30))
        let failed = try await fixture.store.item(fixture.id)
        let firstRetryAt = try XCTUnwrap(failed.nextRetryAt)
        let reloadedStore = try FileOutboxStore(root: fixture.root)
        let clock = UploaderTimestampSequence([deviceTimestamp, deviceTimestamp + 1])
        let reloadedUploader = makeUploader(
            store: reloadedStore,
            deviceID: fixture.batch.deviceID,
            timestamp: clock.next
        )
        try await reloadedUploader.uploadEligible(now: firstRetryAt)
        let collision = try await reloadedStore.item(fixture.id)
        let collisionRetryAt = try XCTUnwrap(collision.nextRetryAt)

        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(collision.state, .failed)
        XCTAssertEqual(collision.failureCategory, .timestampCollision)
        XCTAssertEqual(collision.lastAttemptTimestamp, deviceTimestamp)
        XCTAssertEqual(collisionRetryAt.timeIntervalSince(firstRetryAt), 1)

        try await reloadedUploader.uploadEligible(now: collisionRetryAt)

        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(bodies, [originalBody, originalBody])
        XCTAssertEqual(
            bodies.compactMap { $0 }.compactMap(Self.batchID),
            [fixture.batch.batchID, fixture.batch.batchID]
        )
        XCTAssertEqual(
            requests.compactMap { $0.value(forHTTPHeaderField: "X-Timestamp") },
            [String(deviceTimestamp), String(deviceTimestamp + 1)]
        )
        XCTAssertNotEqual(
            requests[0].value(forHTTPHeaderField: "X-Signature"),
            requests[1].value(forHTTPHeaderField: "X-Signature")
        )
        let originalStoreView = try await fixture.store.item(fixture.id)
        let reloadedSent = try await reloadedStore.item(fixture.id)
        XCTAssertEqual(reloadedSent.state, .sent)
        XCTAssertEqual(reloadedSent.attemptCount, 2)
        XCTAssertEqual(reloadedSent.lastAttemptTimestamp, deviceTimestamp + 1)
        XCTAssertEqual(originalStoreView.state, .failed)
    }

    func testCancellationStopsRemainingPayloadKeepsPendingAndReleasesSingleFlight() async throws {
        let clock = UploaderTimestampSequence([100, 101, 100])
        let fixture = try await makeFixture(timestamp: clock.next)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let secondID = try await fixture.store.enqueue(
            makeBatch(id: "batch-2"),
            now: date(1)
        )
        let requestStarted = expectation(description: "request started")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let counter = LockedCounter()
        MockURLProtocol.handler = { request in
            counter.increment()
            requestStarted.fulfill()
            _ = release.wait(timeout: .now() + 5)
            return Self.response(request, status: 202, batchID: fixture.batch.batchID)
        }
        let task = Task {
            _ = try await fixture.uploader.uploadEligible(now: self.date(40))
        }
        await fulfillment(of: [requestStarted], timeout: 2)

        task.cancel()
        release.signal()
        do {
            try await task.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }

        let first = try await fixture.store.item(fixture.id)
        let second = try await fixture.store.item(secondID)
        XCTAssertEqual(counter.value, 1)
        XCTAssertEqual(first.state, .pending)
        XCTAssertEqual(first.lastAttemptTimestamp, 100)
        XCTAssertEqual(second.state, .pending)
        XCTAssertNil(second.lastAttemptTimestamp)

        MockURLProtocol.handler = { request in
            counter.increment()
            let body = try XCTUnwrap(MockURLProtocol.body(for: request))
            return Self.response(
                request,
                status: 202,
                batchID: try XCTUnwrap(Self.batchID(from: body))
            )
        }
        try await fixture.uploader.uploadEligible(now: date(41))

        let retriedFirst = try await fixture.store.item(fixture.id)
        let retriedSecond = try await fixture.store.item(secondID)
        XCTAssertEqual(retriedFirst.state, .sent)
        XCTAssertEqual(retriedSecond.state, .sent)
        XCTAssertEqual(counter.value, 3)
    }

    func testPauseAfterCurrentRequestStopsBeforeNextBatchAndResumeContinues() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try FileOutboxStore(root: root)
        let firstID = try await store.enqueue(makeBatch(id: "pause-first"), now: date(0))
        let secondID = try await store.enqueue(makeBatch(id: "pause-second"), now: date(1))
        let pauseState = SyncPauseState()
        let requestStarted = expectation(description: "first request started")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let counter = LockedCounter()
        MockURLProtocol.handler = { request in
            let count = counter.increment()
            if count == 1 {
                requestStarted.fulfill()
                _ = release.wait(timeout: .now() + 5)
            }
            let body = try XCTUnwrap(MockURLProtocol.body(for: request))
            return Self.response(
                request,
                status: 202,
                batchID: try XCTUnwrap(Self.batchID(from: body))
            )
        }
        let client = HealthServerClient(
            configuration: PairingConfiguration(
                serverURL: URL(string: "https://health-mac.local:8443")!,
                deviceID: "iphone-1"
            ),
            secretStore: StubUploaderSecretStore(secret: Data("device-secret".utf8)),
            protocolClasses: MockURLProtocol.protocolClasses
        )
        let timestamps = UploaderTimestampSequence([100, 101])
        let uploader = OutboxUploader(
            store: store,
            client: client,
            timestampSource: timestamps.next,
            shouldContinue: { !pauseState.isPaused() }
        )

        let uploading = Task { try await uploader.uploadEligible(now: self.date(40)) }
        await fulfillment(of: [requestStarted], timeout: 2)
        pauseState.setPaused(true)
        release.signal()
        let pausedOutcome = try await uploading.value
        let firstAfterPause = try await store.item(firstID)
        let secondAfterPause = try await store.item(secondID)

        XCTAssertTrue(pausedOutcome.stoppedEarly)
        XCTAssertEqual(counter.value, 1)
        XCTAssertEqual(firstAfterPause.state, .sent)
        XCTAssertEqual(secondAfterPause.state, .pending)
        XCTAssertNil(secondAfterPause.lastAttemptTimestamp)

        pauseState.setPaused(false)
        let resumedOutcome = try await uploader.uploadEligible(now: date(41))
        let secondAfterResume = try await store.item(secondID)

        XCTAssertFalse(resumedOutcome.stoppedEarly)
        XCTAssertEqual(counter.value, 2)
        XCTAssertEqual(secondAfterResume.state, .sent)
    }

    func testConcurrentUploadEligibleCallsAreSingleFlight() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let requestStarted = expectation(description: "first request started")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let counter = LockedCounter()
        MockURLProtocol.handler = { request in
            let count = counter.increment()
            if count == 1 {
                requestStarted.fulfill()
                _ = release.wait(timeout: .now() + 5)
            }
            return Self.response(request, status: 202, batchID: fixture.batch.batchID)
        }

        let first = Task {
            _ = try await fixture.uploader.uploadEligible(now: self.date(40))
        }
        await fulfillment(of: [requestStarted], timeout: 2)
        let second = Task {
            _ = try await fixture.uploader.uploadEligible(now: self.date(40))
        }

        try await second.value
        XCTAssertEqual(counter.value, 1)
        release.signal()
        try await first.value

        let item = try await fixture.store.item(fixture.id)
        XCTAssertEqual(item.state, .sent)
        XCTAssertEqual(item.attemptCount, 0)
    }

    func testEligibleSelectionIsDeterministicAndSkipsFutureTerminalAndSentItems() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try FileOutboxStore(root: root)
        let first = try await store.enqueue(makeBatch(id: "batch-first"), now: date(1))
        let second = try await store.enqueue(makeBatch(id: "batch-second"), now: date(2))
        let future = try await store.enqueue(makeBatch(id: "batch-future"), now: date(3))
        let terminal = try await store.enqueue(makeBatch(id: "batch-terminal"), now: date(4))
        let sent = try await store.enqueue(makeBatch(id: "batch-sent"), now: date(5))
        try await store.markFailed(future, category: .network, retryAt: date(100))
        try await store.markFailed(terminal, category: .contract, retryAt: nil)
        try await store.markSent(sent, at: date(6))

        var eligible = await store.eligibleItemIDs(now: date(10))
        XCTAssertEqual(eligible, [first, second])

        try await store.markFailed(first, category: .network, retryAt: date(10))
        eligible = await store.eligibleItemIDs(now: date(10))
        XCTAssertEqual(eligible, [first, second])

        try await store.retry(terminal, now: date(10))
        eligible = await store.eligibleItemIDs(now: date(10))
        XCTAssertEqual(eligible, [first, second, terminal])
    }

    private func makeFixture(
        timestamp: @escaping () -> Int = { 1_720_700_000 }
    ) async throws -> Fixture {
        let root = temporaryDirectory()
        let store = try FileOutboxStore(root: root)
        let batch = makeBatch(id: "batch-1")
        let id = try await store.enqueue(batch, now: date(0))
        let client = HealthServerClient(
            configuration: PairingConfiguration(
                serverURL: URL(string: "https://health-mac.local:8443")!,
                deviceID: batch.deviceID
            ),
            secretStore: StubUploaderSecretStore(secret: Data("device-secret".utf8)),
            protocolClasses: MockURLProtocol.protocolClasses
        )
        return Fixture(
            root: root,
            store: store,
            uploader: OutboxUploader(
                store: store,
                client: client,
                timestampSource: timestamp
            ),
            batch: batch,
            id: id
        )
    }

    private func makeUploader(
        store: FileOutboxStore,
        deviceID: String,
        timestamp: @escaping () -> Int
    ) -> OutboxUploader {
        let client = HealthServerClient(
            configuration: PairingConfiguration(
                serverURL: URL(string: "https://health-mac.local:8443")!,
                deviceID: deviceID
            ),
            secretStore: StubUploaderSecretStore(secret: Data("device-secret".utf8)),
            protocolClasses: MockURLProtocol.protocolClasses
        )
        return OutboxUploader(
            store: store,
            client: client,
            timestampSource: timestamp
        )
    }

    private func makeBatch(id: String) -> IngestBatch {
        IngestBatch(
            deviceID: "iphone-1",
            batchID: id,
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

    private static func response(
        _ request: URLRequest,
        status: Int,
        batchID: String
    ) -> (HTTPURLResponse, Data) {
        let body: Data
        if status == 202 {
            body = Data(
                #"{"status":"accepted","batch_id":"\#(batchID)","affected_dates":["2026-07-12"],"server_time":"2026-07-12T00:10:01+00:00"}"#.utf8
            )
        } else {
            body = Data(#"{"detail":"sanitized-mock-error"}"#.utf8)
        }
        return (
            HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!,
            body
        )
    }

    private static func batchID(from body: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["batch_id"] as? String
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("OutboxUploaderTests-\(UUID().uuidString)", isDirectory: true)
    }

    private func date(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSince1970: seconds)
    }
}

private final class UploaderTimestampSequence {
    private let values: [Int]
    private var index = 0

    init(_ values: [Int]) {
        self.values = values
    }

    func next() -> Int {
        defer { index += 1 }
        return values[min(index, values.count - 1)]
    }
}

private final class LockedCounter {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    @discardableResult
    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}

private struct Fixture {
    let root: URL
    let store: FileOutboxStore
    let uploader: OutboxUploader
    let batch: IngestBatch
    let id: UUID
}

private final class StubUploaderSecretStore: SecretStoring {
    private let secret: Data?

    init(secret: Data?) {
        self.secret = secret
    }

    func save(_ secret: Data, for deviceID: String) throws {}

    func load(for deviceID: String) throws -> Data? {
        secret
    }

    func delete(for deviceID: String) throws {}
}
