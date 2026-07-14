import Darwin
import Foundation

enum LocalServerURLValidator {
    static func validate(_ rawValue: String) -> URL? {
        guard rawValue == rawValue.trimmingCharacters(in: .whitespacesAndNewlines),
              let rawAuthority = rawAuthority(in: rawValue),
              hasValidRawPort(rawAuthority),
              hasValidRawIPv6Zone(rawAuthority),
              let components = URLComponents(string: rawValue),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.user == nil,
              components.password == nil,
              components.fragment == nil,
              let host = components.host,
              components.url != nil,
              isLocalHost(host, percentEncodedHost: components.percentEncodedHost),
              scheme == "https" || !isTailnetHost(host)
        else {
            return nil
        }
        if let port = components.port, !(1...65_535).contains(port) {
            return nil
        }
        return components.url
    }

    private static func isTailnetHost(_ rawHost: String) -> Bool {
        rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .lowercased()
            .hasSuffix(".ts.net")
    }

    private static func rawAuthority(in rawValue: String) -> Substring? {
        guard let delimiter = rawValue.range(of: "://") else {
            return nil
        }
        let remainder = rawValue[delimiter.upperBound...]
        let end = remainder.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" }
            ?? remainder.endIndex
        let authority = remainder[..<end]
        return authority.isEmpty ? nil : authority
    }

    private static func hasValidRawPort(_ authority: Substring) -> Bool {
        let port: Substring?
        if authority.hasPrefix("[") {
            guard let closingBracket = authority.firstIndex(of: "]") else {
                return false
            }
            let suffix = authority[authority.index(after: closingBracket)...]
            if suffix.isEmpty {
                return true
            }
            guard suffix.first == ":" else {
                return false
            }
            port = suffix.dropFirst()
        } else {
            let separators = authority.indices.filter { authority[$0] == ":" }
            if separators.isEmpty {
                return true
            }
            guard separators.count == 1, let separator = separators.first else {
                return false
            }
            port = authority[authority.index(after: separator)...]
        }
        guard let port,
              !port.isEmpty,
              port.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              let value = UInt64(port),
              (1...65_535).contains(value)
        else {
            return false
        }
        return true
    }

    private static func hasValidRawIPv6Zone(_ authority: Substring) -> Bool {
        guard authority.hasPrefix("["),
              let closingBracket = authority.firstIndex(of: "]")
        else {
            return true
        }
        let host = authority[authority.index(after: authority.startIndex)..<closingBracket]
        let zoneMarkers = host.indices.filter { host[$0] == "%" }
        guard !zoneMarkers.isEmpty else {
            return true
        }
        guard zoneMarkers.count == 1, let marker = zoneMarkers.first else {
            return false
        }
        let encodedZone = host[marker...]
        return encodedZone.hasPrefix("%25") && encodedZone.count > 3
    }

    private static func isLocalHost(_ rawHost: String, percentEncodedHost: String?) -> Bool {
        let bracketlessHost: String
        if rawHost.hasPrefix("[") && rawHost.hasSuffix("]") {
            bracketlessHost = String(rawHost.dropFirst().dropLast())
        } else {
            bracketlessHost = rawHost
        }
        let host = bracketlessHost.lowercased()
        if host == "localhost" {
            return true
        }
        if host.contains(":") {
            return isLocalIPv6(host, percentEncodedHost: percentEncodedHost)
        }
        if host.allSatisfy({ $0.isNumber || $0 == "." }) {
            return isLocalIPv4(host)
        }
        guard percentEncodedHost?.contains("%") != true, isValidDNSName(host) else {
            return false
        }
        return host.hasSuffix(".local") || host.hasSuffix(".ts.net")
    }

    private static func isLocalIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else {
            return false
        }
        var octets: [UInt8] = []
        for part in parts {
            guard !part.isEmpty,
                  !(part.count > 1 && part.first == "0"),
                  let value = UInt8(part)
            else {
                return false
            }
            octets.append(value)
        }
        return octets[0] == 127
            || octets[0] == 10
            || (octets[0] == 172 && (16...31).contains(octets[1]))
            || (octets[0] == 192 && octets[1] == 168)
    }

    private static func isLocalIPv6(_ host: String, percentEncodedHost: String?) -> Bool {
        var addressText = host
        var hasZoneIdentifier = false
        if let separator = host.firstIndex(of: "%") {
            let zone = host[host.index(after: separator)...]
            guard !zone.isEmpty,
                  !zone.contains("%"),
                  zone.utf8.allSatisfy(isZoneIdentifierByte),
                  percentEncodedHost?.lowercased().contains("%25") == true
            else {
                return false
            }
            addressText = String(host[..<separator])
            hasZoneIdentifier = true
        }
        var address = in6_addr()
        guard addressText.withCString({ inet_pton(AF_INET6, $0, &address) }) == 1 else {
            return false
        }
        let bytes = withUnsafeBytes(of: address) { Array($0) }
        let isLoopback = bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last == 1
        let isUniqueLocal = bytes[0] & 0xFE == 0xFC
        let isLinkLocal = bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80
        if hasZoneIdentifier {
            return isLinkLocal
        }
        return isLoopback || isUniqueLocal || isLinkLocal
    }

    private static func isZoneIdentifierByte(_ byte: UInt8) -> Bool {
        (byte >= 48 && byte <= 57)
            || (byte >= 65 && byte <= 90)
            || (byte >= 97 && byte <= 122)
            || byte == 45
            || byte == 46
            || byte == 95
    }

    private static func isValidDNSName(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count > 1 else {
            return false
        }
        return labels.allSatisfy { label in
            guard !label.isEmpty,
                  label.count <= 63,
                  label.first?.isLetter == true || label.first?.isNumber == true,
                  label.last?.isLetter == true || label.last?.isNumber == true
            else {
                return false
            }
            return label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
        }
    }
}
