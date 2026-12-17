import CryptoKit
import Foundation
import RelaySecurity

struct PhoneHTTPResult: Sendable {
    let status: Int
    let body: Data
    var retryAfter: TimeInterval? = nil
}

struct PhoneRelayHTTP: Sendable {
    static let responseLimit = 16_384
    private let session: URLSession

    init(resourceTimeout: TimeInterval = 35) {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 35
        config.timeoutIntervalForResource = resourceTimeout
        config.waitsForConnectivity = false
        session = URLSession(configuration: config, delegate: RejectRedirect(), delegateQueue: nil)
    }

    func send(_ request: URLRequest, limit: Int = responseLimit) async throws -> PhoneHTTPResult {
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse,
                  http.url == request.url,
                  http.expectedContentLength <= limit else {
                bytes.task.cancel()
                throw PhoneOutboxError.invalidRelayResponse
            }
            var body = Data()
            for try await byte in bytes {
                guard body.count < limit else {
                    bytes.task.cancel()
                    throw PhoneOutboxError.invalidRelayResponse
                }
                body.append(byte)
            }
            let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
            return PhoneHTTPResult(status: http.statusCode, body: body, retryAfter: retryAfter)
        } catch let error as PhoneOutboxError {
            throw error
        } catch {
            try Task.checkCancellation()
            throw PhoneOutboxError.transportUnavailable
        }
    }

    static func request(
        pairing: PhonePairing, uploadKey: Data, envelopeID: String, envelope: Data?,
        now: Date, nonce: String = UUID().uuidString.lowercased(), readResult: Bool = false, dailySlot: String? = nil
    ) throws -> URLRequest {
        let time = now.timeIntervalSince1970
        guard uploadKey.count == 32, RelayEnvelope.validUUID(envelopeID),
              !readResult || (envelope == nil && pairing.resultKeys != nil),
              RelayEnvelope.validUUID(nonce), (0..<9_007_199_254_740_992).contains(time),
              var parts = URLComponents(url: pairing.origin, resolvingAgainstBaseURL: false) else {
            throw PhoneOutboxError.invalidPairing
        }
        let method = envelope == nil ? "GET" : "POST"
        let path = "/relay/v1/envelopes" + (envelope == nil ? "/" + envelopeID : "") + (readResult ? "/result" : "")
        let requestPath: String
        if let dailySlot {
            guard pairing.family != nil, !readResult, envelope == nil,
                  ["current","history"].contains(dailySlot) else { throw PhoneOutboxError.invalidPairing }
            requestPath = "/relay/v1/daily/" + dailySlot
        } else { requestPath = path }
        parts.path = requestPath
        guard let url = parts.url else { throw PhoneOutboxError.invalidPairing }
        let timestamp = String(Int64(time))
        let message = [
            "OHA-RELAY-HTTP-v1", method, requestPath, pairing.uploadPrincipalID, pairing.uploadKeyID,
            timestamp, nonce, digest(envelope ?? Data())
        ].joined(separator: "\n")
        let signature = HMAC<SHA256>.authenticationCode(
            for: Data(message.utf8), using: SymmetricKey(data: uploadKey)
        )
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = envelope
        if envelope != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue(pairing.uploadPrincipalID, forHTTPHeaderField: "X-Relay-Principal-Id")
        request.setValue(pairing.uploadKeyID, forHTTPHeaderField: "X-Relay-Key-Id")
        request.setValue(timestamp, forHTTPHeaderField: "X-Relay-Timestamp")
        request.setValue(nonce, forHTTPHeaderField: "X-Relay-Nonce")
        request.setValue(RelayEnvelope.base64(Data(signature)), forHTTPHeaderField: "X-Relay-Signature")
        return request
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private final class RejectRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

enum PhoneRelayStatus {
    case accepted
    case quarantined
    case committed(Data)

    static func decode(
        _ response: PhoneHTTPResult, envelopeID: String, envelope: Data, polling: Bool, resultEnabled: Bool = false
    ) throws -> Self {
        var reader = try StatusJSON(response.body)
        let object = try reader.parse()
        let baseFields = Set(["protocol", "envelope_id", "envelope_sha256", "status", "first_accepted_at", "expires_at"])
        guard object["protocol"]?.string == "oha-relay-status-v1",
              object["envelope_id"]?.string == envelopeID,
              object["envelope_sha256"]?.string == PhoneRelayHTTP.digest(envelope),
              let accepted = object["first_accepted_at"]?.integer,
              let expires = object["expires_at"]?.integer,
              expires >= accepted, expires - accepted == 72 * 60 * 60,
              let state = object["status"]?.string else {
            throw PhoneOutboxError.invalidRelayResponse
        }
        if state == "committed" {
            var fields = baseFields.union(["receipt"])
            if resultEnabled, let receiptExpiry = object["receipt_expires_at"] {
                guard let cutoff = receiptExpiry.integer,
                      cutoff >= accepted, cutoff <= 9_007_199_254_740_991 else {
                    throw PhoneOutboxError.invalidRelayResponse
                }
                fields.insert("receipt_expires_at")
            }
            guard response.status == 200, Set(object.keys) == fields,
                  let receiptObject = object["receipt"]?.object else {
                throw PhoneOutboxError.invalidRelayResponse
            }
            var receipt: [String: String] = [:]
            for (key, value) in receiptObject {
                guard let string = value.string else { throw PhoneOutboxError.invalidRelayResponse }
                receipt[key] = string
            }
            let raw = try CanonicalJSON.encode(receipt)
            guard raw.count <= 8_192 else { throw PhoneOutboxError.invalidRelayResponse }
            return .committed(raw)
        }
        guard response.status == (polling ? 200 : 202), Set(object.keys) == baseFields else {
            throw PhoneOutboxError.invalidRelayResponse
        }
        switch state {
        case "queued", "leased": return .accepted
        case "quarantined": return .quarantined
        default: throw PhoneOutboxError.invalidRelayResponse
        }
    }

    static func isRelayRejection(_ body: Data) -> Bool {
        guard var reader = try? StatusJSON(body), let object = try? reader.parse() else { return false }
        return object.count == 1 && object["error"]?.string == "relay_request_rejected"
    }
}

/// The wire status is ordinary JSON with a small, fixed shape. Parse keys before
/// constructing a dictionary so duplicate keys and non-integer timestamps fail closed.
struct StatusJSON {
    enum Value {
        case text(String), whole(Int64), map([String: Value]), null
        var string: String? { if case .text(let value) = self { return value }; return nil }
        var integer: Int64? { if case .whole(let value) = self { return value }; return nil }
        var object: [String: Value]? { if case .map(let value) = self { return value }; return nil }
    }

    private let bytes: [UInt8]
    private let allowNull: Bool
    private var offset = 0

    init(_ data: Data, allowNull: Bool = false) throws {
        guard data.count <= PhoneRelayHTTP.responseLimit else { throw PhoneOutboxError.invalidRelayResponse }
        bytes = Array(data)
        self.allowNull = allowNull
    }

    mutating func parse() throws -> [String: Value] {
        let result = try object(allowNested: true)
        skipWhitespace()
        guard offset == bytes.count else { throw PhoneOutboxError.invalidRelayResponse }
        return result
    }

    private mutating func object(allowNested: Bool) throws -> [String: Value] {
        guard consume(123) else { throw PhoneOutboxError.invalidRelayResponse } // {
        var result: [String: Value] = [:]
        if consume(125) { return result } // }
        repeat {
            let key = try string()
            guard result[key] == nil, consume(58) else { throw PhoneOutboxError.invalidRelayResponse } // :
            skipWhitespace()
            switch peek {
            case 34: result[key] = .text(try string()) // "
            case 123 where allowNested: result[key] = .map(try object(allowNested: false))
            case 48...57: result[key] = .whole(try integer())
            case 110 where allowNull && bytes[offset...].starts(with: [110, 117, 108, 108]):
                offset += 4
                result[key] = .null
            default: throw PhoneOutboxError.invalidRelayResponse
            }
        } while consume(44) // ,
        guard consume(125) else { throw PhoneOutboxError.invalidRelayResponse }
        return result
    }

    private mutating func integer() throws -> Int64 {
        let start = offset
        while (48...57).contains(peek) { offset += 1 }
        guard offset - start == 1 || bytes[start] != 48,
              let result = Int64(String(decoding: bytes[start..<offset], as: UTF8.self)) else {
            throw PhoneOutboxError.invalidRelayResponse
        }
        return result
    }

    private mutating func string() throws -> String {
        skipWhitespace()
        let start = offset
        guard peek == 34 else { throw PhoneOutboxError.invalidRelayResponse }
        offset += 1
        while offset < bytes.count {
            let byte = peek
            offset += 1
            if byte == 92 { // \
                guard offset < bytes.count else { break }
                offset += 1
            } else if byte == 34 {
                guard let value = try? JSONDecoder().decode(String.self, from: Data(bytes[start..<offset])) else {
                    throw PhoneOutboxError.invalidRelayResponse
                }
                return value
            }
        }
        throw PhoneOutboxError.invalidRelayResponse
    }

    private var peek: UInt8 { offset < bytes.count ? bytes[offset] : 0 }

    private mutating func skipWhitespace() {
        while [9, 10, 13, 32].contains(peek) { offset += 1 }
    }

    private mutating func consume(_ byte: UInt8) -> Bool {
        skipWhitespace()
        guard peek == byte else { return false }
        offset += 1
        return true
    }
}
