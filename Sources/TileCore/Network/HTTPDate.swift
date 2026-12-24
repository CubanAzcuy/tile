// Without Foundation there is no DateFormatter. With it, the parser in CacheControl.swift is used.
#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation

/// RFC 9110 HTTP-date parsing (`IMF-fixdate` and the two obsolete formats), in plain Swift. Times are GMT.
enum HTTPDateParser {
    private static let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
    private static let weekdays = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]

    static func parse(_ value: String?) -> Date? {
        guard let value else { return nil }
        // "Sun, 06 Nov 1994 08:49:37 GMT", "Sunday, 06-Nov-94 08:49:37 GMT", "Sun Nov  6 08:49:37 1994"
        let words = value.split { $0 == " " || $0 == "," || $0 == "-" }
        guard words.count == 5 || words.count == 6, weekdays.contains(where: { words[0].lowercased().hasPrefix($0.lowercased()) }) else { return nil }
        let day: Int?, month: Int?, year: Int?, clock: Substring
        if words.count == 6 {
            guard words[5].uppercased() == "GMT" || words[5].uppercased() == "UTC" else { return nil }
            (day, month, clock) = (Int(words[1]), monthNumber(words[2]), words[4])
            year = words[3].count == 2 ? Int(words[3]).map(century) : Int(words[3])
        } else {
            (month, day, clock, year) = (monthNumber(words[1]), Int(words[2]), words[3], Int(words[4]))
        }
        let time = clock.split(separator: ":", omittingEmptySubsequences: false).compactMap { Int($0) }
        guard let day, let month, let year, time.count == 3, (0..<24).contains(time[0]), (0..<60).contains(time[1]), (0..<61).contains(time[2]),
              (1...9999).contains(year), day >= 1 else { return nil }
        let days = days(year, month, day)
        // 31 November is not a date.
        guard civil(days) == (year, month, day) else { return nil }
        return Date(timeIntervalSince1970: Double(days * 86400 + time[0] * 3600 + time[1] * 60 + time[2]))
    }

    /// IMF-fixdate, the form to send.
    static func format(_ date: Date) -> String {
        let seconds = Int(date.timeIntervalSince1970.rounded(.down))
        let days = seconds >= 0 ? seconds / 86400 : (seconds - 86399) / 86400
        let left = seconds - days * 86400
        let (year, month, day) = civil(days)
        func two(_ n: Int) -> String { n < 10 ? "0\(n)" : "\(n)" }
        let name = months[month - 1]
        return "\(weekdays[((days % 7) + 11) % 7]), \(two(day)) \(name.prefix(1).uppercased())\(name.dropFirst()) \(year) \(two(left / 3600)):\(two(left / 60 % 60)):\(two(left % 60)) GMT"
    }

    private static func monthNumber(_ name: Substring) -> Int? { months.firstIndex(of: name.lowercased()).map { $0 + 1 } }

    /// A two-digit year more than 50 years ahead is in the past (RFC 9110).
    private static func century(_ short: Int) -> Int {
        let now = civil(Int(Date().timeIntervalSince1970) / 86400).year
        let year = now - now % 100 + short
        return year > now + 50 ? year - 100 : year <= now - 50 ? year + 100 : year
    }

    /// Days since 1970 of a date (Howard Hinnant's algorithms).
    private static func days(_ year: Int, _ month: Int, _ day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = y / 400, yoe = y - era * 400
        let doy = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        return era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468
    }

    private static func civil(_ days: Int) -> (year: Int, month: Int, day: Int) {
        let z = days + 719468
        let era = (z >= 0 ? z : z - 146096) / 146097, doe = z - era * 146097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100), mp = (5 * doy + 2) / 153
        let month = mp < 10 ? mp + 3 : mp - 9
        return (yoe + era * 400 + (month <= 2 ? 1 : 0), month, doy - (153 * mp + 2) / 5 + 1)
    }
}
#endif
