import CryptoKit
import Foundation

enum HMACSigner {
    static func sign(
        method: String,
        requestTarget: String,
        timestamp: Int,
        body: Data,
        secret: Data
    ) -> String {
        let bodyHash = SHA256.hash(data: body).hex
        let canonical = "\(method.uppercased())\n\(requestTarget)\n\(timestamp)\n\(bodyHash)"
        let authenticationCode = HMAC<SHA256>.authenticationCode(
            for: Data(canonical.utf8),
            using: SymmetricKey(data: secret)
        )
        return authenticationCode.hex
    }
}

private extension Sequence where Element == UInt8 {
    var hex: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
