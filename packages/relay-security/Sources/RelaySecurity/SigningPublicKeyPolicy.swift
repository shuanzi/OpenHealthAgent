import Foundation

/// Encoding/small-order checks from RFC 8032 §5.1.3 and RFC 9381 §5.4.5.
/// Library Ed25519 still owns verification. This is not a general subgroup API.
enum SigningPublicKeyPolicy {
    private static let smallOrderY: Set<String> = [
        String(repeating: "00", count: 32), "01" + String(repeating: "00", count: 31),
        "26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc05",
        "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a",
        "ec" + String(repeating: "ff", count: 30) + "7f"
    ]
    static func validate(_ key: Data) throws {
        guard key.count == 32 else { throw RelayError.invalidProtocol }
        var y = Array(key)
        y[31] &= 0x7f
        let p: [UInt8] = [0xed] + Array(repeating: 0xff, count: 30) + [0x7f]
        guard y.reversed().lexicographicallyPrecedes(p.reversed()),
              !smallOrderY.contains(y.map { String(format: "%02x", $0) }.joined()) else {
            throw RelayError.invalidProtocol
        }
    }
}
