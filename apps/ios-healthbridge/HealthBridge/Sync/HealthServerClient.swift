import CryptoKit
import Foundation

actor HealthServerClient {
    private static let ingestTarget = "/api/v1/mobile/ingest-batch"
    private static let syncStatusPath = "/api/v1/mobile/sync-status"

    private let configuration: PairingConfiguration
    private let secretStore: SecretStoring
    private let transport: BoundedURLSessionTransport
    private let timestampSource: () -> Int
    private var recentRequestTuples = RecentRequestTuples(capacity: 512)

    init(
        configuration: PairingConfiguration,
        secretStore: SecretStoring,
        sessionConfiguration: URLSessionConfiguration = .ephemeral,
        timestampSource: @escaping () -> Int = { Int(Date().timeIntervalSince1970) }
    ) {
        self.configuration = configuration
        self.secretStore = secretStore
        transport = BoundedURLSessionTransport(
            configuration: sessionConfiguration,
            maximumResponseBytes: 64 * 1_024
        )
        self.timestampSource = timestampSource
    }

    func upload(body: Data, batchID: String) async throws {
        let request = try signedRequest(
            method: "POST",
            target: Self.ingestTarget,
            body: body,
            includesJSONBody: true
        )
        let (responseBody, response) = try await send(request)
        switch response.statusCode {
        case 202:
            guard let accepted = try? JSONDecoder().decode(IngestAcceptedResponse.self, from: responseBody),
                  accepted.status == "accepted",
                  accepted.batchID == batchID
            else {
                throw failure(.contract, retryable: false)
            }
        case 400:
            throw failure(.contract, retryable: false)
        case 401:
            throw failure(.pairing, retryable: false)
        case 409:
            throw failure(.conflict, retryable: false)
        case 500...599:
            throw failure(.server, retryable: true)
        default:
            throw failure(.contract, retryable: false)
        }
    }

    func fetchSyncStatus() async throws -> ServerSyncStatus {
        let target = "\(Self.syncStatusPath)?device_id=\(Self.encodeQueryValue(configuration.deviceID))"
        let request = try signedRequest(
            method: "GET",
            target: target,
            body: Data(),
            includesJSONBody: false
        )
        let (responseBody, response) = try await send(request)
        switch response.statusCode {
        case 200:
            guard let status = try? JSONDecoder().decode(ServerSyncStatus.self, from: responseBody),
                  status.deviceID == configuration.deviceID
            else {
                throw failure(.contract, retryable: false)
            }
            return status
        case 401:
            throw failure(.pairing, retryable: false)
        case 500...599:
            throw failure(.server, retryable: true)
        default:
            throw failure(.contract, retryable: false)
        }
    }

    private func signedRequest(
        method: String,
        target: String,
        body: Data,
        includesJSONBody: Bool
    ) throws -> URLRequest {
        guard let url = requestURL(target: target) else {
            throw failure(.contract, retryable: false)
        }
        let secret: Data
        do {
            guard let storedSecret = try secretStore.load(for: configuration.deviceID) else {
                throw failure(.pairing, retryable: false)
            }
            secret = storedSecret
        } catch let error as HealthServerClientError {
            throw error
        } catch {
            throw failure(.pairing, retryable: false)
        }

        let timestamp = timestampSource()
        let requestTuple = SignedRequestTuple(
            method: method.uppercased(),
            target: target,
            bodyHash: SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined(),
            timestamp: timestamp
        )
        guard recentRequestTuples.insert(requestTuple) else {
            throw failure(.timestampCollision, retryable: true)
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if includesJSONBody {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.setValue(configuration.deviceID, forHTTPHeaderField: "X-Device-Id")
        request.setValue(String(timestamp), forHTTPHeaderField: "X-Timestamp")
        request.setValue(
            HMACSigner.sign(
                method: method,
                requestTarget: target,
                timestamp: timestamp,
                body: body,
                secret: secret
            ),
            forHTTPHeaderField: "X-Signature"
        )
        return request
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let response = try await transport.send(request)
            return (response.data, response.response)
        } catch let error as ResponseLimitExceeded {
            if let statusCode = error.statusCode, (500...599).contains(statusCode) {
                throw failure(.server, retryable: true)
            }
            throw failure(.contract, retryable: false)
        } catch SecureTransportError.invalidResponse {
            throw failure(.contract, retryable: false)
        } catch let error as HealthServerClientError {
            throw error
        } catch let error as URLError where error.code == .timedOut {
            throw failure(.timeout, retryable: true)
        } catch {
            throw failure(.network, retryable: true)
        }
    }

    private func requestURL(target: String) -> URL? {
        guard var components = URLComponents(
            url: configuration.serverURL,
            resolvingAgainstBaseURL: false
        ) else {
            return nil
        }
        let parts = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        components.percentEncodedPath = String(parts[0])
        components.percentEncodedQuery = parts.count == 2 ? String(parts[1]) : nil
        components.fragment = nil
        return components.url
    }

    private func failure(
        _ category: ClientFailureCategory,
        retryable: Bool
    ) -> HealthServerClientError {
        HealthServerClientError(category: category, isRetryable: retryable)
    }

    private static func encodeQueryValue(_ value: String) -> String {
        let unreserved = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
        )
        return value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }
}

private struct IngestAcceptedResponse: Decodable {
    let status: String
    let batchID: String
    let affectedDates: [String]
    let serverTime: String

    enum CodingKeys: String, CodingKey {
        case status
        case batchID = "batch_id"
        case affectedDates = "affected_dates"
        case serverTime = "server_time"
    }
}

private struct SignedRequestTuple: Hashable {
    let method: String
    let target: String
    let bodyHash: String
    let timestamp: Int
}

private struct RecentRequestTuples {
    private let capacity: Int
    private var members: Set<SignedRequestTuple> = []
    private var insertionOrder: [SignedRequestTuple] = []

    init(capacity: Int) {
        self.capacity = capacity
    }

    mutating func insert(_ tuple: SignedRequestTuple) -> Bool {
        guard members.insert(tuple).inserted else {
            return false
        }
        insertionOrder.append(tuple)
        if insertionOrder.count > capacity {
            members.remove(insertionOrder.removeFirst())
        }
        return true
    }
}

private struct BoundedTransportResponse {
    let data: Data
    let response: HTTPURLResponse
}

private struct ResponseLimitExceeded: Error {
    let statusCode: Int?
}

private enum SecureTransportError: Error {
    case invalidResponse
}

private final class BoundedURLSessionTransport {
    private let delegate: RejectRedirectDelegate
    private let session: URLSession

    init(configuration: URLSessionConfiguration, maximumResponseBytes: Int) {
        let delegate = RejectRedirectDelegate(maximumResponseBytes: maximumResponseBytes)
        self.delegate = delegate
        session = URLSession(
            configuration: configuration,
            delegate: delegate,
            delegateQueue: nil
        )
    }

    deinit {
        session.invalidateAndCancel()
    }

    func send(_ request: URLRequest) async throws -> BoundedTransportResponse {
        try await withCheckedThrowingContinuation { continuation in
            let task = session.dataTask(with: request)
            delegate.register(task: task, continuation: continuation)
            task.resume()
        }
    }
}

private final class RejectRedirectDelegate: NSObject, URLSessionDataDelegate {
    private struct PendingRequest {
        let continuation: CheckedContinuation<BoundedTransportResponse, Error>
        var response: HTTPURLResponse?
        var data = Data()
        var terminalError: Error?
    }

    private let maximumResponseBytes: Int
    private let lock = NSLock()
    private var pendingRequests: [Int: PendingRequest] = [:]

    init(maximumResponseBytes: Int) {
        self.maximumResponseBytes = maximumResponseBytes
    }

    func register(
        task: URLSessionDataTask,
        continuation: CheckedContinuation<BoundedTransportResponse, Error>
    ) {
        lock.lock()
        pendingRequests[task.taskIdentifier] = PendingRequest(continuation: continuation)
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let httpResponse = response as? HTTPURLResponse
        var disposition = URLSession.ResponseDisposition.allow
        lock.lock()
        if var pending = pendingRequests[dataTask.taskIdentifier] {
            pending.response = httpResponse
            if let httpResponse,
               response.expectedContentLength > Int64(maximumResponseBytes) {
                pending.terminalError = ResponseLimitExceeded(
                    statusCode: httpResponse.statusCode
                )
                disposition = .cancel
            } else if httpResponse == nil {
                pending.terminalError = SecureTransportError.invalidResponse
                disposition = .cancel
            }
            pendingRequests[dataTask.taskIdentifier] = pending
        }
        lock.unlock()
        completionHandler(disposition)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        var shouldCancel = false
        lock.lock()
        if var pending = pendingRequests[dataTask.taskIdentifier], pending.terminalError == nil {
            if data.count > maximumResponseBytes - pending.data.count {
                pending.terminalError = ResponseLimitExceeded(
                    statusCode: pending.response?.statusCode
                )
                shouldCancel = true
            } else {
                pending.data.append(data)
            }
            pendingRequests[dataTask.taskIdentifier] = pending
        }
        lock.unlock()
        if shouldCancel {
            dataTask.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        lock.lock()
        let pending = pendingRequests.removeValue(forKey: task.taskIdentifier)
        lock.unlock()

        guard let pending else {
            return
        }
        if let terminalError = pending.terminalError {
            pending.continuation.resume(throwing: terminalError)
        } else if let error {
            pending.continuation.resume(throwing: error)
        } else if let response = pending.response {
            pending.continuation.resume(
                returning: BoundedTransportResponse(data: pending.data, response: response)
            )
        } else {
            pending.continuation.resume(throwing: SecureTransportError.invalidResponse)
        }
    }
}
