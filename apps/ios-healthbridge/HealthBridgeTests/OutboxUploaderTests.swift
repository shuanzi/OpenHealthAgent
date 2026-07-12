import Foundation
import XCTest
@testable import HealthBridge

final class OutboxUploaderTests: XCTestCase {
    override func tearDown() {
        MockURLProtocol.handler = nil
        super.tearDown()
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

            try await fixture.uploader.uploadEligible(now: date(10))
            try await fixture.uploader.uploadEligible(now: date(10_000))

            let item = try await fixture.store.item(fixture.id)
            XCTAssertEqual(requestCount, 1)
            XCTAssertEqual(item.state, .failed)
            XCTAssertEqual(item.attemptCount, 1)
            XCTAssertNil(item.nextRetryAt)
            XCTAssertEqual(item.failureCategory, category)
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

        let capped = try await makeFixture()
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

    func testLostResponseRetryPreservesBodyAndBatchButRefreshesSignature() async throws {
        let clock = UploaderTimestampSequence([1_720_700_200, 1_720_700_200, 1_720_700_201])
        let fixture = try await makeFixture(timestamp: clock.next)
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
        try await fixture.uploader.uploadEligible(now: firstRetryAt)
        let collided = try await fixture.store.item(fixture.id)
        let secondRetryAt = try XCTUnwrap(collided.nextRetryAt)
        try await fixture.uploader.uploadEligible(now: secondRetryAt)

        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(bodies, [originalBody, originalBody])
        XCTAssertEqual(
            bodies.compactMap { $0 }.compactMap(Self.batchID),
            [fixture.batch.batchID, fixture.batch.batchID]
        )
        XCTAssertNotEqual(
            requests[0].value(forHTTPHeaderField: "X-Timestamp"),
            requests[1].value(forHTTPHeaderField: "X-Timestamp")
        )
        XCTAssertNotEqual(
            requests[0].value(forHTTPHeaderField: "X-Signature"),
            requests[1].value(forHTTPHeaderField: "X-Signature")
        )
        let sent = try await fixture.store.item(fixture.id)
        XCTAssertEqual(sent.state, .sent)
        XCTAssertEqual(collided.failureCategory, .timestampCollision)
        XCTAssertEqual(collided.attemptCount, 2)
        XCTAssertEqual(secondRetryAt.timeIntervalSince(firstRetryAt), 2)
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
            try await fixture.uploader.uploadEligible(now: self.date(40))
        }
        await fulfillment(of: [requestStarted], timeout: 2)
        let second = Task {
            try await fixture.uploader.uploadEligible(now: self.date(40))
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
            sessionConfiguration: MockURLProtocol.makeConfiguration(),
            timestampSource: timestamp
        )
        return Fixture(
            root: root,
            store: store,
            uploader: OutboxUploader(store: store, client: client),
            batch: batch,
            id: id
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
