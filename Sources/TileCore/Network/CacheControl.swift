#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif

/// RFC 9111 `Cache-Control` directive subset relevant to Tile.
public struct CacheControl: Sendable, Equatable {
    public var noCache: Bool
    public var noStore: Bool
    public var maxAge: TimeInterval?
    public var mustRevalidate: Bool
    public var staleWhileRevalidate: TimeInterval?

    public init(
        noCache: Bool = false,
        noStore: Bool = false,
        maxAge: TimeInterval? = nil,
        mustRevalidate: Bool = false,
        staleWhileRevalidate: TimeInterval? = nil
    ) {
        self.noCache = noCache
        self.noStore = noStore
        self.maxAge = maxAge
        self.mustRevalidate = mustRevalidate
        self.staleWhileRevalidate = staleWhileRevalidate
    }

    private static func trim(_ s: Substring, _ drop: (Character) -> Bool) -> String {
        var s = s
        while let first = s.first, drop(first) { s.removeFirst() }
        while let last = s.last, drop(last) { s.removeLast() }
        return String(s)
    }

    /// Parses a `Cache-Control` header value; unknown directives are ignored.
    public static func parse(_ headerValue: String?) -> CacheControl {
        guard let headerValue else { return CacheControl() }
        var result = CacheControl()
        for rawDirective in headerValue.split(separator: ",") {
            let directive = trim(rawDirective) { $0.isWhitespace }
            guard !directive.isEmpty else { continue }
            let parts = directive.split(separator: "=", maxSplits: 1)
            let name = trim(parts[0]) { $0.isWhitespace }.lowercased()
            let value = parts.count > 1
                ? trim(parts[1]) { $0 == " " || $0 == "\"" }
                : nil
            switch name {
            case "no-cache":
                result.noCache = true
            case "no-store":
                result.noStore = true
            case "max-age":
                if let value, let seconds = TimeInterval(value), seconds >= 0 {
                    result.maxAge = seconds
                }
            case "must-revalidate":
                result.mustRevalidate = true
            case "stale-while-revalidate":
                if let value, let seconds = TimeInterval(value), seconds >= 0 {
                    result.staleWhileRevalidate = seconds
                }
            default:
                break
            }
        }
        return result
    }
}

#if !TILE_NO_FOUNDATION || !(os(Android) || os(Linux))
// MARK: - HTTP-date parsing

/// Strict-ish RFC 9110 HTTP-date parsing (`IMF-fixdate` plus the two
/// obsolete formats) without `DateFormatter` locale pitfalls.
enum HTTPDateParser {
    /// Made once: a formatter is costly, and parsing with one is safe from any thread.
    private nonisolated(unsafe) static let formatters: [DateFormatter] = [
        "EEE, dd MMM yyyy HH:mm:ss zzz", // IMF-fixdate
        "EEEE, dd-MMM-yy HH:mm:ss zzz", // obsolete RFC 850
        "EEE MMM d HH:mm:ss yyyy",      // asctime
    ].map { format in
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = format
        return formatter
    }

    static func parse(_ value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        for formatter in formatters { if let date = formatter.date(from: value) { return date } }
        return nil
    }

    static func format(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.string(from: date)
    }
}
#endif

// MARK: - CachedHTTPMetadata

/// JSON-serialized alongside the payload bytes in the disk cache; carries the
/// response headers needed for freshness and conditional revalidation.
public struct CachedHTTPMetadata: Codable, Sendable {
    public var statusCode: Int
    public var headers: [String: String]
    public var receivedAt: TimeInterval

    public init(statusCode: Int, headers: [String: String], receivedAt: TimeInterval) {
        self.statusCode = statusCode
        self.headers = headers
        self.receivedAt = receivedAt
    }

    public init(statusCode: Int, headers: [String: String], receivedAt: Date) {
        self.init(statusCode: statusCode, headers: headers, receivedAt: receivedAt.timeIntervalSince1970)
    }

    /// Case-insensitive header lookup.
    public func header(_ name: String) -> String? {
        for (key, value) in headers where key.lowercased() == name.lowercased() {
            return value
        }
        return nil
    }

    /// Whether the server said nothing about keeping it: no rule to follow, and nothing to revalidate with.
    var hasNoCacheRules: Bool {
        header("Cache-Control") == nil && header("Expires") == nil && header("ETag") == nil && header("Last-Modified") == nil
    }

    /// `true` when the entry is still fresh per `Cache-Control: max-age` (or
    /// `Expires`, when no max-age is present).
    public func isFresh(now: Date = Date()) -> Bool {
        let control = CacheControl.parse(header("Cache-Control"))
        if control.noCache { return false }     // the server is asked every time, however long it may be kept
        if let maxAge = control.maxAge {
            return now.timeIntervalSince1970 - receivedAt < maxAge
        }
        if let expires = HTTPDateParser.parse(header("Expires")) {
            return now < expires
        }
        // Heuristic: without any freshness directives treat the entry as
        // stale so conditional revalidation can still happen.
        return false
    }

    /// `If-None-Match` (from `ETag`) and `If-Modified-Since` (from
    /// `Last-Modified`) for conditional revalidation requests.
    public func conditionalHeaders() -> [String: String] {
        var result: [String: String] = [:]
        if let etag = header("ETag") {
            result["If-None-Match"] = etag
        } else if let lastModified = header("Last-Modified") {
            result["If-Modified-Since"] = lastModified
        }
        return result
    }

    /// Produces updated metadata after a `304 Not Modified`: cached headers
    /// merge with the 304 response headers (304 wins), and the entry becomes
    /// fresh again from the new received date.
    public func merged(with304Headers: [String: String], receivedAt: Date) -> CachedHTTPMetadata {
        var merged = headers
        for (key, value) in with304Headers {
            // Header names ignore case: the old value must not stay next to the new one.
            for old in merged.keys where old.lowercased() == key.lowercased() { merged[old] = nil }
            merged[key] = value
        }
        return CachedHTTPMetadata(
            statusCode: statusCode,
            headers: merged,
            receivedAt: receivedAt.timeIntervalSince1970
        )
    }

    // MARK: Coding

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        statusCode = try container.decode(Int.self, forKey: .statusCode)
        headers = try container.decode([String: String].self, forKey: .headers)
        receivedAt = try container.decode(TimeInterval.self, forKey: .receivedAt)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(statusCode, forKey: .statusCode)
        try container.encode(headers, forKey: .headers)
        try container.encode(receivedAt, forKey: .receivedAt)
    }

    private enum CodingKeys: String, CodingKey {
        case statusCode, headers, receivedAt
    }
}
