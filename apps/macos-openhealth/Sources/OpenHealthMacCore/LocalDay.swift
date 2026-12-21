import Foundation
import os

/// Wire dates use the proleptic Gregorian calendar, even before October 1582.
public enum LocalDay {
    public static let earliest = "0001-01-01"
    private static let earliestDate = utcMidnight(earliest)!
    private static let latestDate = utcMidnight("9999-12-31")!

    public static func string(_ date: Date = Date()) -> String {
        DesktopDateFormats.string(date, timeZone: .current, format: "yyyy-MM-dd")
    }

    public static func adding(_ days: Int, to day: String) -> String? {
        guard let date = utcMidnight(day) else { return nil }
        let result = date.addingTimeInterval(Double(days) * 86_400)
        guard (earliestDate...latestDate).contains(result) else { return nil }
        return DesktopDateFormats.string(result, timeZone: .gmt, format: "yyyy-MM-dd")
    }

    public static func isValid(_ day: String) -> Bool { ordinal(day) != nil }

    public static func distance(_ from: String, _ to: String) -> Int? {
        guard let a = ordinal(from), let b = ordinal(to) else { return nil }
        return b - a
    }

    static func utcMidnight(_ day: String) -> Date? {
        guard let days = ordinal(day) else { return nil }
        return Date(timeIntervalSinceReferenceDate: Double(days - daysBeforeYear(2001)) * 86_400)
    }

    private static func daysBeforeYear(_ year: Int) -> Int {
        let years = year - 1
        return 365 * years + years / 4 - years / 100 + years / 400
    }

    /// Days since 0001-01-01. No formatter, time zone or historical calendar cutover.
    static func ordinal(_ day: String) -> Int? {
        guard day.utf8.count == 10 else { return nil }
        let parts = day.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              parts.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let year = Int(parts[0]), year > 0, let month = Int(parts[1]), (1...12).contains(month),
              let dayOfMonth = Int(parts[2]) else { return nil }

        let start = daysBeforeYear(year)
        let leap = daysBeforeYear(year + 1) - start == 366
        let lengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard (1...lengths[month - 1]).contains(dayOfMonth) else { return nil }
        return start + lengths.prefix(month - 1).reduce(0, +) + dayOfMonth - 1
    }
}

/// Only display needs ICU. Capture the current zone when caching a formatter.
enum DesktopDateFormats {
    private static let formatters = OSAllocatedUnfairLock(initialState: [String: DateFormatter]())

    static func string(_ date: Date, timeZone: TimeZone, format: String) -> String {
        let zoneID = timeZone.identifier
        let key = zoneID + ":" + format
        return formatters.withLock { cache in
            if let formatter = cache[key] { return formatter.string(from: date) }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.gregorianStartDate = Date.distantPast.addingTimeInterval(-366 * 86_400)
            formatter.timeZone = TimeZone(identifier: zoneID) ?? timeZone
            formatter.dateFormat = format
            cache[key] = formatter
            return formatter.string(from: date)
        }
    }
}
