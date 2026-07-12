import Foundation
import Network
import XCTest
@testable import HealthBridge

final class HealthServerClientTests: XCTestCase {
    private let secret = Data("device-secret".utf8)

    override func tearDown() {
        MockURLProtocol.handler = nil
        super.tearDown()
    }

    func testUploadSignsExactTargetBodyAndRequiredHeaders() async throws {
        let timestamp = 1_720_700_000
        let body = Data(#"{"batch_id":"batch-1","samples":[]}"#.utf8)
        MockURLProtocol.handler = { [secret] request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.absoluteString, "https://health-mac.local:8443/api/v1/mobile/ingest-batch")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Device-Id"), "iphone-1")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Timestamp"), String(timestamp))
            XCTAssertEqual(MockURLProtocol.body(for: request), body)
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "X-Signature"),
                HMACSigner.sign(
                    method: "POST",
                    requestTarget: "/api/v1/mobile/ingest-batch",
                    timestamp: timestamp,
                    body: body,
                    secret: secret
                )
            )
            return Self.response(
                request,
                status: 202,
                body: Self.acceptedBody(batchID: "batch-1")
            )
        }
        let client = makeClient(timestamp: { timestamp })

        try await client.upload(body: body, batchID: "batch-1")
    }

    func testFetchSyncStatusSignsExactPercentEncodedRawQueryAndMirrorsServerFields() async throws {
        let timestamp = 1_720_700_001
        let configuration = PairingConfiguration(
            serverURL: try XCTUnwrap(URL(string: "https://health-mac.local:8443")),
            deviceID: "iphone +/?"
        )
        let expectedTarget = "/api/v1/mobile/sync-status?device_id=iphone%20%2B%2F%3F"
        MockURLProtocol.handler = { [secret] request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(
                request.url?.absoluteString,
                "https://health-mac.local:8443\(expectedTarget)"
            )
            XCTAssertEqual(request.httpBody ?? Data(), Data())
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "X-Signature"),
                HMACSigner.sign(
                    method: "GET",
                    requestTarget: expectedTarget,
                    timestamp: timestamp,
                    body: Data(),
                    secret: secret
                )
            )
            return Self.response(
                request,
                status: 200,
                body: Data(
                    #"{"device_id":"iphone +/?","last_batch_at":"2026-07-12T00:10:00+00:00","last_success_at":"2026-07-12T00:10:01+00:00","pending_outbox_count":7,"server_status":"ok"}"#.utf8
                )
            )
        }
        let client = makeClient(configuration: configuration, timestamp: { timestamp })

        let status = try await client.fetchSyncStatus()

        XCTAssertEqual(status.deviceID, "iphone +/?")
        XCTAssertEqual(status.lastBatchAt, "2026-07-12T00:10:00+00:00")
        XCTAssertEqual(status.lastSuccessAt, "2026-07-12T00:10:01+00:00")
        XCTAssertEqual(status.serverProcessingBacklogCount, 7)
        XCTAssertEqual(status.serverStatus, "ok")
    }

    func testUploadRejectsSameAndCrossOriginRedirectsWithoutForwardingBody() async throws {
        let body = Data(#"{"batch_id":"batch-redirect","health":"sensitive-health-body"}"#.utf8)
        try await verifyRedirectIsRejected(status: 307, crossOrigin: false, body: body)
        try await verifyRedirectIsRejected(status: 308, crossOrigin: true, body: body)
    }

    func testUploadRejectsMismatchedAcceptedBatchAsTerminalContractFailure() async throws {
        let requestBody = Data(#"{"batch_id":"batch-1","sensitive":"request-secret"}"#.utf8)
        MockURLProtocol.handler = { request in
            Self.response(
                request,
                status: 202,
                body: Self.acceptedBody(batchID: "another-batch")
            )
        }

        let error = await captureFailure {
            try await self.makeClient().upload(body: requestBody, batchID: "batch-1")
        }

        assertFailure(error, category: .contract, retryable: false)
        assertSanitized(error, forbidden: ["batch-1", "another-batch", "request-secret"])
    }

    func testTerminalHTTPFailuresAreCategorizedWithoutExposingSensitiveValues() async throws {
        for (status, category) in [
            (400, ClientFailureCategory.contract),
            (401, ClientFailureCategory.pairing),
            (409, ClientFailureCategory.conflict),
        ] {
            MockURLProtocol.handler = { request in
                Self.response(
                    request,
                    status: status,
                    body: Data(#"{"detail":"response-sensitive"}"#.utf8)
                )
            }

            let error = await captureFailure {
                try await self.makeClient().upload(
                    body: Data(#"{"source_name":"request-sensitive"}"#.utf8),
                    batchID: "sensitive-batch"
                )
            }

            assertFailure(error, category: category, retryable: false)
            assertSanitized(
                error,
                forbidden: [
                    "response-sensitive",
                    "request-sensitive",
                    "sensitive-batch",
                    "device-secret",
                ]
            )
        }
    }

    func testServerNetworkAndTimeoutFailuresAreRetryableAndSanitized() async throws {
        let cases: [(ClientFailureCategory, Error?)] = [
            (.server, nil),
            (.network, URLError(.networkConnectionLost)),
            (.timeout, URLError(.timedOut)),
        ]

        for (category, transportError) in cases {
            MockURLProtocol.handler = { request in
                if let transportError {
                    throw transportError
                }
                return Self.response(
                    request,
                    status: 503,
                    body: Data(#"{"detail":"server-sensitive"}"#.utf8)
                )
            }

            let error = await captureFailure {
                try await self.makeClient().upload(
                    body: Data(#"{"source_name":"request-sensitive"}"#.utf8),
                    batchID: "sensitive-batch"
                )
            }

            assertFailure(error, category: category, retryable: true)
            assertSanitized(
                error,
                forbidden: [
                    "server-sensitive",
                    "request-sensitive",
                    "sensitive-batch",
                    "device-secret",
                ]
            )
        }
    }

    func testSameCanonicalAndTimestampCollisionIsRetryableWithoutNetworkReplay() async throws {
        let body = Data(#"{"batch_id":"batch-1"}"#.utf8)
        var requests: [URLRequest] = []
        MockURLProtocol.handler = { request in
            requests.append(request)
            return Self.response(
                request,
                status: 202,
                body: Self.acceptedBody(batchID: "batch-1")
            )
        }
        let client = makeClient(timestamp: { 1_720_700_100 })

        try await client.upload(body: body, batchID: "batch-1")
        let error = await captureFailure {
            try await client.upload(body: body, batchID: "batch-1")
        }

        assertFailure(error, category: .timestampCollision, retryable: true)
        XCTAssertEqual(requests.count, 1)
    }

    func testDifferentCanonicalsReuseFixedClockWithoutTimestampDrift() async throws {
        var timestamps: [String] = []
        MockURLProtocol.handler = { request in
            timestamps.append(request.value(forHTTPHeaderField: "X-Timestamp")!)
            let body = try XCTUnwrap(MockURLProtocol.body(for: request))
            let object = try XCTUnwrap(
                JSONSerialization.jsonObject(with: body) as? [String: String]
            )
            let batchID = try XCTUnwrap(object["batch_id"])
            return Self.response(
                request,
                status: 202,
                body: Self.acceptedBody(batchID: batchID)
            )
        }
        let client = makeClient(timestamp: { 1_720_700_300 })

        for index in 0...300 {
            let batchID = "batch-\(index)"
            try await client.upload(
                body: Data(#"{"batch_id":"\#(batchID)"}"#.utf8),
                batchID: batchID
            )
        }

        XCTAssertEqual(timestamps.count, 301)
        XCTAssertEqual(Set(timestamps), ["1720700300"])
    }

    func testClockRollbackIsNotForcedIntoFutureForDifferentCanonical() async throws {
        let clock = TimestampSequence([1_720_700_500, 1_720_700_100])
        var timestamps: [String] = []
        MockURLProtocol.handler = { request in
            timestamps.append(request.value(forHTTPHeaderField: "X-Timestamp")!)
            let body = try XCTUnwrap(MockURLProtocol.body(for: request))
            let object = try XCTUnwrap(
                JSONSerialization.jsonObject(with: body) as? [String: String]
            )
            return Self.response(
                request,
                status: 202,
                body: Self.acceptedBody(batchID: try XCTUnwrap(object["batch_id"]))
            )
        }
        let client = makeClient(timestamp: clock.next)

        try await client.upload(
            body: Data(#"{"batch_id":"batch-newer"}"#.utf8),
            batchID: "batch-newer"
        )
        try await client.upload(
            body: Data(#"{"batch_id":"batch-rollback"}"#.utf8),
            batchID: "batch-rollback"
        )

        XCTAssertEqual(timestamps, ["1720700500", "1720700100"])
    }

    func testOversized202ContentLengthAndOversized5xxStreamAreBoundedAndSanitized() async throws {
        let oversized = Data(repeating: Character("x").asciiValue!, count: 65_537)
        let cases = [
            (202, ClientFailureCategory.contract, false, ["Content-Length": "65537"]),
            (503, ClientFailureCategory.server, true, [String: String]()),
        ]

        for (status, category, retryable, headers) in cases {
            MockURLProtocol.handler = { request in
                Self.response(request, status: status, body: oversized, headers: headers)
            }

            let error = await captureFailure {
                try await self.makeClient().upload(
                    body: Data(#"{"batch_id":"bounded-response"}"#.utf8),
                    batchID: "bounded-response"
                )
            }

            assertFailure(error, category: category, retryable: retryable)
            assertSanitized(error, forbidden: ["bounded-response", String(repeating: "x", count: 32)])
        }
    }

    private func makeClient(
        configuration: PairingConfiguration? = nil,
        sessionConfiguration: URLSessionConfiguration? = nil,
        timestamp: @escaping () -> Int = { 1_720_700_000 }
    ) -> HealthServerClient {
        HealthServerClient(
            configuration: configuration ?? PairingConfiguration(
                serverURL: URL(string: "https://health-mac.local:8443")!,
                deviceID: "iphone-1"
            ),
            secretStore: StubSecretStore(secret: secret),
            sessionConfiguration: sessionConfiguration ?? MockURLProtocol.makeConfiguration(),
            timestampSource: timestamp
        )
    }

    private func verifyRedirectIsRejected(
        status: Int,
        crossOrigin: Bool,
        body: Data
    ) async throws {
        let targetRequests = LockedLoopbackRequests()
        let targetServer: LoopbackHTTPServer?
        if crossOrigin {
            targetServer = try LoopbackHTTPServer { request in
                targetRequests.record(request)
                return .accepted(batchID: "batch-redirect")
            }
        } else {
            targetServer = nil
        }
        defer { targetServer?.stop() }

        var originPort: UInt16 = 0
        let originServer = try LoopbackHTTPServer { request in
            if request.path == "/api/v1/mobile/ingest-batch" {
                let redirectPort = targetServer?.port ?? originPort
                return .redirect(
                    status: status,
                    location: "http://127.0.0.1:\(redirectPort)/redirect-target"
                )
            }
            targetRequests.record(request)
            return .accepted(batchID: "batch-redirect")
        }
        originPort = originServer.port
        defer { originServer.stop() }
        let pairing = PairingConfiguration(
            serverURL: URL(string: "http://127.0.0.1:\(originPort)")!,
            deviceID: "iphone-1"
        )
        let transportConfiguration = URLSessionConfiguration.ephemeral
        transportConfiguration.timeoutIntervalForRequest = 2
        transportConfiguration.timeoutIntervalForResource = 2
        let client = makeClient(
            configuration: pairing,
            sessionConfiguration: transportConfiguration
        )

        let error = await captureFailure {
            try await client.upload(body: body, batchID: "batch-redirect")
        }

        assertFailure(error, category: .contract, retryable: false)
        XCTAssertEqual(targetRequests.count, 0)
        XCTAssertEqual(targetRequests.totalBodyBytes, 0)
        XCTAssertEqual(originServer.requestCount, 1)
    }

    private func captureFailure(
        _ operation: () async throws -> Void
    ) async -> HealthServerClientError? {
        do {
            try await operation()
            XCTFail("Expected HealthServerClientError")
            return nil
        } catch let error as HealthServerClientError {
            return error
        } catch {
            XCTFail("Unexpected error type: \(type(of: error))")
            return nil
        }
    }

    private func assertFailure(
        _ error: HealthServerClientError?,
        category: ClientFailureCategory,
        retryable: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(error?.category, category, file: file, line: line)
        XCTAssertEqual(error?.isRetryable, retryable, file: file, line: line)
    }

    private func assertSanitized(
        _ error: HealthServerClientError?,
        forbidden: [String],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let description = String(describing: error)
        for value in forbidden {
            XCTAssertFalse(description.contains(value), file: file, line: line)
        }
        XCTAssertFalse(description.lowercased().contains("signature"), file: file, line: line)
    }

    private static func response(
        _ request: URLRequest,
        status: Int,
        body: Data,
        headers: [String: String] = ["Content-Type": "application/json"]
    ) -> (HTTPURLResponse, Data) {
        (
            HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!,
            body
        )
    }

    private static func acceptedBody(batchID: String) -> Data {
        Data(
            #"{"status":"accepted","batch_id":"\#(batchID)","affected_dates":["2026-07-12"],"server_time":"2026-07-12T00:10:01+00:00"}"#.utf8
        )
    }
}

private final class TimestampSequence {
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

private final class StubSecretStore: SecretStoring {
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

private struct LoopbackRequest {
    let path: String
    let body: Data
}

private struct LoopbackResponse {
    let status: Int
    let headers: [String: String]
    let body: Data

    static func redirect(status: Int, location: String) -> LoopbackResponse {
        LoopbackResponse(status: status, headers: ["Location": location], body: Data())
    }

    static func accepted(batchID: String) -> LoopbackResponse {
        LoopbackResponse(
            status: 202,
            headers: ["Content-Type": "application/json"],
            body: Data(
                #"{"status":"accepted","batch_id":"\#(batchID)","affected_dates":["2026-07-12"],"server_time":"2026-07-12T00:10:01+00:00"}"#.utf8
            )
        )
    }
}

private enum LoopbackServerError: Error {
    case startupFailed
    case startupTimedOut
}

private final class LoopbackHTTPServer {
    let port: UInt16

    private let listener: NWListener
    private let queue = DispatchQueue(
        label: "HealthServerClientTests.LoopbackHTTPServer",
        qos: .userInitiated
    )
    private let handler: (LoopbackRequest) -> LoopbackResponse
    private let connectionHandlerBox = LoopbackConnectionHandlerBox()
    private let lock = NSLock()
    private var requests = 0

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    init(handler: @escaping (LoopbackRequest) -> LoopbackResponse) throws {
        self.handler = handler
        listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        let stateLock = NSLock()
        var startupError: Error?
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                ready.signal()
            case let .failed(error):
                stateLock.lock()
                startupError = error
                stateLock.unlock()
                ready.signal()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak connectionHandlerBox] connection in
            connectionHandlerBox?.handle(connection)
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 2) == .success else {
            listener.cancel()
            throw LoopbackServerError.startupTimedOut
        }
        stateLock.lock()
        let error = startupError
        stateLock.unlock()
        guard error == nil, let boundPort = listener.port else {
            listener.cancel()
            throw LoopbackServerError.startupFailed
        }
        port = boundPort.rawValue
        listener.stateUpdateHandler = nil
        connectionHandlerBox.handler = { [weak self] connection in
            self?.handle(connection)
        }
    }

    func stop() {
        listener.cancel()
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(on: connection, accumulated: Data())
    }

    private func receive(on connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) {
            [weak self] content, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var data = accumulated
            if let content {
                data.append(content)
            }
            if let request = Self.parseRequest(data) {
                self.lock.lock()
                self.requests += 1
                self.lock.unlock()
                self.send(self.handler(request), on: connection)
            } else if error != nil || isComplete {
                connection.cancel()
            } else {
                self.receive(on: connection, accumulated: data)
            }
        }
    }

    private func send(_ response: LoopbackResponse, on connection: NWConnection) {
        let reason = response.status == 202 ? "Accepted" : "Temporary Redirect"
        var headers = response.headers
        headers["Content-Length"] = String(response.body.count)
        headers["Connection"] = "close"
        let headerText = (["HTTP/1.1 \(response.status) \(reason)"]
            + headers.map { "\($0.key): \($0.value)" }
            + ["", ""]).joined(separator: "\r\n")
        var data = Data(headerText.utf8)
        data.append(response.body)
        connection.send(content: data, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private static func parseRequest(_ data: Data) -> LoopbackRequest? {
        let delimiter = Data([13, 10, 13, 10])
        guard let headerRange = data.range(of: delimiter),
              let headerText = String(data: data[..<headerRange.lowerBound], encoding: .utf8)
        else {
            return nil
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            return nil
        }
        let requestParts = requestLine.split(separator: " ")
        guard requestParts.count >= 2 else {
            return nil
        }
        let contentLength = lines.dropFirst().compactMap { line -> Int? in
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2,
                  parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length"
            else {
                return nil
            }
            return Int(parts[1].trimmingCharacters(in: .whitespaces))
        }.first ?? 0
        let bodyStart = headerRange.upperBound
        guard data.count >= bodyStart + contentLength else {
            return nil
        }
        return LoopbackRequest(
            path: String(requestParts[1]),
            body: data.subdata(in: bodyStart..<(bodyStart + contentLength))
        )
    }
}

private final class LoopbackConnectionHandlerBox {
    var handler: ((NWConnection) -> Void)?

    func handle(_ connection: NWConnection) {
        handler?(connection)
    }
}

private final class LockedLoopbackRequests {
    private let lock = NSLock()
    private var requests: [LoopbackRequest] = []

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests.count
    }

    var totalBodyBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests.reduce(0) { $0 + $1.body.count }
    }

    func record(_ request: LoopbackRequest) {
        lock.lock()
        requests.append(request)
        lock.unlock()
    }
}
