import Foundation

actor HealthServerClient {
    private static let ingestTarget = "/api/v1/mobile/ingest-batch"
    private static let syncStatusPath = "/api/v1/mobile/sync-status"

    private let configuration: PairingConfiguration
    private let secretStore: SecretStoring
    private let session: URLSession
    private let timestampSource: () -> Int
    private var lastTimestamp: Int?

    init(
        configuration: PairingConfiguration,
        secretStore: SecretStoring,
        session: URLSession = .shared,
        timestampSource: @escaping () -> Int = { Int(Date().timeIntervalSince1970) }
    ) {
        self.configuration = configuration
        self.secretStore = secretStore
        self.session = session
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

        let timestamp = nextTimestamp()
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
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw failure(.contract, retryable: false)
            }
            return (data, httpResponse)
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

    private func nextTimestamp() -> Int {
        let candidate = timestampSource()
        let timestamp = max(candidate, (lastTimestamp ?? (candidate - 1)) + 1)
        lastTimestamp = timestamp
        return timestamp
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
