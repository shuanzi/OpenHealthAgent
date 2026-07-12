import Foundation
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

    func testSameBodyRetryAtSameClockTickUsesFreshTimestampAndSignature() async throws {
        let body = Data(#"{"batch_id":"batch-1"}"#.utf8)
        var requests: [URLRequest] = []
        var bodies: [Data?] = []
        MockURLProtocol.handler = { request in
            requests.append(request)
            bodies.append(MockURLProtocol.body(for: request))
            if requests.count == 1 {
                throw URLError(.networkConnectionLost)
            }
            return Self.response(
                request,
                status: 202,
                body: Self.acceptedBody(batchID: "batch-1")
            )
        }
        let client = makeClient(timestamp: { 1_720_700_100 })

        _ = await captureFailure {
            try await client.upload(body: body, batchID: "batch-1")
        }
        try await client.upload(body: body, batchID: "batch-1")

        XCTAssertEqual(bodies, [body, body])
        XCTAssertEqual(
            requests.compactMap { $0.value(forHTTPHeaderField: "X-Timestamp") },
            ["1720700100", "1720700101"]
        )
        XCTAssertNotEqual(
            requests[0].value(forHTTPHeaderField: "X-Signature"),
            requests[1].value(forHTTPHeaderField: "X-Signature")
        )
    }

    private func makeClient(
        configuration: PairingConfiguration? = nil,
        timestamp: @escaping () -> Int = { 1_720_700_000 }
    ) -> HealthServerClient {
        HealthServerClient(
            configuration: configuration ?? PairingConfiguration(
                serverURL: URL(string: "https://health-mac.local:8443")!,
                deviceID: "iphone-1"
            ),
            secretStore: StubSecretStore(secret: secret),
            session: MockURLProtocol.makeSession(),
            timestampSource: timestamp
        )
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
        body: Data
    ) -> (HTTPURLResponse, Data) {
        (
            HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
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
