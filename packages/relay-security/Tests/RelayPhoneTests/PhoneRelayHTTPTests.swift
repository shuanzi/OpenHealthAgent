import Foundation
import Network
import XCTest
@testable import RelayPhone

final class PhoneRelayHTTPTests: XCTestCase {
    func testStatusAllowsOrdinaryJSONButRejectsDuplicateKeysAndNonIntegerTimes() throws {
        let id = UUID().uuidString.lowercased()
        let raw = Data("synthetic-envelope".utf8)
        let hash = PhoneRelayHTTP.digest(raw)
        let valid = """
        { "status": "leased", "expires_at": 1900259200,
          "first_accepted_at": 1900000000, "envelope_sha256": "\(hash)",
          "envelope_id": "\(id)", "protocol": "oha-relay-status-v1" }
        """
        let status = try PhoneRelayStatus.decode(
            PhoneHTTPResult(status: 200, body: Data(valid.utf8)), envelopeID: id, envelope: raw, polling: true
        )
        guard case .accepted = status else { return XCTFail("Expected A1 state") }
        let malformed = [
            valid.replacingOccurrences(of: "\"status\":", with: "\"status\": \"leased\", \"status\":"),
            valid.replacingOccurrences(of: "1900000000", with: "1900000000.0"),
            valid.replacingOccurrences(of: "1900000000", with: "true"),
            valid.replacingOccurrences(of: hash, with: String(repeating: "0", count: 64)),
            valid.replacingOccurrences(of: "\"status\":", with: "\"receipt\": {}, \"status\":")
        ]
        for invalid in malformed {
            XCTAssertThrowsError(try PhoneRelayStatus.decode(
                PhoneHTTPResult(status: 200, body: Data(invalid.utf8)), envelopeID: id, envelope: raw, polling: true
            ))
        }
    }

    func testOriginPinsSchemeHostAndPort() throws {
        let normalized = try PhonePairing.normalizedOrigin(XCTUnwrap(URL(string: "https://RELAY.Example:443/")))
        XCTAssertEqual(normalized.absoluteString, "https://relay.example")
        for origin in [
            "https://relay.example/relay/v1", "https://relay.example/?other",
            "https://user@relay.example", "https://relay.example/#other", "https://relay.example:0",
            "http://relay.example", "http://127.0.0.1:8080"
        ] {
            XCTAssertThrowsError(try PhonePairing.normalizedOrigin(XCTUnwrap(URL(string: origin))))
        }
        let local = try XCTUnwrap(URL(string: "http://127.0.0.1:8080"))
        XCTAssertEqual(try PhonePairing.normalizedOrigin(local, allowLoopbackHTTP: true), local)
        XCTAssertThrowsError(try PhonePairing.normalizedOrigin(XCTUnwrap(URL(string: "http://192.168.0.1:8080")),
                                                             allowLoopbackHTTP: true))
    }

    func testURLSessionDoesNotFollowRedirect() async throws {
        let sink = try LoopbackHTTP(reply: Data("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".utf8))
        defer { sink.stop() }
        let sinkURL = try await start(sink)
        let redirect = try LoopbackHTTP(reply: Data(
            "HTTP/1.1 307 Temporary Redirect\r\nLocation: \(sinkURL.absoluteString)\r\nContent-Length: 0\r\n\r\n".utf8
        ))
        defer { redirect.stop() }
        let redirectURL = try await start(redirect)
        var request = URLRequest(url: redirectURL)
        request.httpMethod = "POST"
        request.httpBody = Data("synthetic ciphertext".utf8)
        let response = try await PhoneRelayHTTP().send(request)
        XCTAssertEqual(response.status, 307)
        XCTAssertEqual(sink.connectionCount, 0)
    }

    func testURLSessionRejectsOversizedResponseWithoutDeclaredLength() async throws {
        let reply = Data("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n".utf8)
            + Data(repeating: 120, count: PhoneRelayHTTP.responseLimit + 1)
        let server = try LoopbackHTTP(reply: reply)
        defer { server.stop() }
        let url = try await start(server)
        do {
            _ = try await PhoneRelayHTTP().send(URLRequest(url: url))
            XCTFail("Expected response byte limit")
        } catch let error as PhoneOutboxError {
            XCTAssertEqual(error, .invalidRelayResponse)
        }
    }

    func testURLSessionResourceTimeoutBoundsMissingBody() async throws {
        let reply = Data("HTTP/1.1 200 OK\r\nContent-Length: 16\r\n\r\n".utf8)
        let server = try LoopbackHTTP(reply: reply, endStream: false)
        defer { server.stop() }
        let url = try await start(server)
        let clock = ContinuousClock()
        let began = clock.now
        do {
            _ = try await PhoneRelayHTTP(resourceTimeout: 0.5).send(URLRequest(url: url))
            XCTFail("Expected resource deadline")
        } catch let error as PhoneOutboxError {
            XCTAssertEqual(error, .transportUnavailable)
        }
        XCTAssertLessThan(began.duration(to: clock.now), .seconds(4))
    }

    private func start(_ server: LoopbackHTTP) async throws -> URL {
        let ready = expectation(description: "ephemeral loopback listener")
        server.start { ready.fulfill() }
        await fulfillment(of: [ready], timeout: 4)
        return try XCTUnwrap(server.url)
    }
}

private final class LoopbackHTTP: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "openhealthagent.rm4.unit.http")
    private let lock = NSLock()
    private var connections: [NWConnection] = []

    init(reply: Data, endStream: Bool = true) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.lock.withLock { self.connections.append(connection) }
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                guard data?.isEmpty == false else { return }
                connection.send(content: reply, contentContext: endStream ? .finalMessage : .defaultMessage,
                                isComplete: endStream, completion: .contentProcessed { _ in })
            }
        }
    }

    var url: URL? { listener.port.flatMap { URL(string: "http://127.0.0.1:\($0.rawValue)/") } }
    var connectionCount: Int { lock.withLock { connections.count } }

    func start(ready: @escaping @Sendable () -> Void) {
        listener.stateUpdateHandler = { state in if case .ready = state { ready() } }
        listener.start(queue: queue)
    }

    func stop() {
        listener.cancel()
        lock.withLock { connections.forEach { $0.cancel() } }
    }
}
