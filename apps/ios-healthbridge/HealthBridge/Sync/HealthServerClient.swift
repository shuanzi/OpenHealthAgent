import Foundation

actor HealthServerClient {
    private static let ingestTarget = "/api/v1/mobile/ingest-batch"
    private static let syncStatusPath = "/api/v1/mobile/sync-status"

    private let configuration: PairingConfiguration
    private let secretStore: SecretStoring
    private let transport: BoundedURLSessionTransport
    private let timestampSource: () -> Int
    private var lastSyncStatusTimestamp: Int?

    init(
        configuration: PairingConfiguration,
        secretStore: SecretStoring,
        protocolClasses: [AnyClass]? = nil,
        timestampSource: @escaping () -> Int = { Int(Date().timeIntervalSince1970) }
    ) {
        self.configuration = configuration
        self.secretStore = secretStore
        transport = BoundedURLSessionTransport(
            protocolClasses: protocolClasses,
            maximumResponseBytes: 64 * 1_024
        )
        self.timestampSource = timestampSource
    }

    func upload(body: Data, batchID: String, timestamp: Int) async throws {
        let request = try signedRequest(
            method: "POST",
            target: Self.ingestTarget,
            body: body,
            includesJSONBody: true,
            timestamp: timestamp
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
        try await fetchSyncStatus(timestamp: timestampSource())
    }

    func fetchSyncStatus(timestamp: Int) async throws -> ServerSyncStatus {
        let target = "\(Self.syncStatusPath)?device_id=\(Self.encodeQueryValue(configuration.deviceID))"
        if let lastSyncStatusTimestamp, timestamp <= lastSyncStatusTimestamp {
            throw failure(.timestampCollision, retryable: true)
        }
        let request = try signedRequest(
            method: "GET",
            target: target,
            body: Data(),
            includesJSONBody: false,
            timestamp: timestamp
        )
        lastSyncStatusTimestamp = timestamp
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
        includesJSONBody: Bool,
        timestamp: Int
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
            switch error.statusCode {
            case 401:
                throw failure(.pairing, retryable: false)
            case 409:
                throw failure(.conflict, retryable: false)
            case let statusCode? where (500...599).contains(statusCode):
                throw failure(.server, retryable: true)
            default:
                throw failure(.contract, retryable: false)
            }
        } catch SecureTransportError.invalidResponse {
            throw failure(.contract, retryable: false)
        } catch let error as HealthServerClientError {
            throw error
        } catch let error as URLError where error.code == .timedOut {
            throw failure(.timeout, retryable: true)
        } catch let error as URLError where error.code == .cancelled && Task.isCancelled {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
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

struct BoundedTransportResponse {
    let data: Data
    let response: HTTPURLResponse
}

private struct ResponseLimitExceeded: Error {
    let statusCode: Int?
}

private enum SecureTransportError: Error {
    case invalidResponse
}

final class BoundedURLSessionTransport {
    private let delegate: RejectRedirectDelegate
    private let session: URLSession

    var pendingRequestCount: Int {
        delegate.pendingRequestCount
    }

    init(protocolClasses: [AnyClass]? = nil, maximumResponseBytes: Int) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = protocolClasses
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
        let cancellation = URLSessionTaskCancellationBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                delegate.register(task: task, continuation: continuation)
                if cancellation.setTask(task) {
                    task.resume()
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }
}

private final class URLSessionTaskCancellationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var cancellationRequested = false

    func setTask(_ task: URLSessionTask) -> Bool {
        lock.lock()
        self.task = task
        let shouldCancel = cancellationRequested
        lock.unlock()
        if shouldCancel {
            task.cancel()
        }
        return !shouldCancel
    }

    func cancel() {
        lock.lock()
        cancellationRequested = true
        let task = task
        lock.unlock()
        task?.cancel()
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

    var pendingRequestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pendingRequests.count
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
