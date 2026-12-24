#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif

// The disk cache's metadata file is JSON: {"statusCode":200,"headers":{...},"receivedAt":1.0}.
// Android and Linux have no JSONEncoder without Foundation, so it is written and read here.
extension CachedHTTPMetadata {
    #if !TILE_NO_FOUNDATION || !(os(Android) || os(Linux))
    func jsonData() -> Data { (try? JSONEncoder().encode(self)) ?? Data() }
    init?(json: Data) {
        guard let value = try? JSONDecoder().decode(CachedHTTPMetadata.self, from: json) else { return nil }
        self = value
    }
    #else
    func jsonData() -> Data {
        func text(_ s: String) -> String {
            var out = "\""
            for c in s.unicodeScalars {
                switch c {
                case "\"": out += "\\\""
                case "\\": out += "\\\\"
                case "\n": out += "\\n"
                case "\r": out += "\\r"
                case "\t": out += "\\t"
                default:
                    if c.value < 32 { out += "\\u00" + (c.value < 16 ? "0" : "") + String(c.value, radix: 16) } else { out.unicodeScalars.append(c) }
                }
            }
            return out + "\""
        }
        let fields = headers.map { text($0.key) + ":" + text($0.value) }.joined(separator: ",")
        let when = receivedAt.isFinite ? receivedAt : 0
        return Data("{\"statusCode\":\(statusCode),\"headers\":{\(fields)},\"receivedAt\":\(when)}".utf8)
    }

    init?(json: Data) {
        var reader = JSONReader(bytes: json.bytes)
        var status: Int?, headers: [String: String]?, received: Double?
        let read = reader.object { reader, key in
            switch key {
            case "statusCode": status = reader.number().flatMap { Int(exactly: $0) }; return status != nil
            case "headers":
                var found: [String: String] = [:]
                let ok = reader.object { reader, name in
                    guard let value = reader.string() else { return false }
                    found[name] = value
                    return true
                }
                headers = found
                return ok
            case "receivedAt": received = reader.number(); return received != nil
            default: return reader.skip(depth: 0)
            }
        }
        guard read, let status, let headers, let received else { return nil }
        self.init(statusCode: status, headers: headers, receivedAt: received)
    }
    #endif
}

#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
/// Reads as much JSON as the metadata file needs; other fields are passed over.
private struct JSONReader {
    let bytes: [UInt8]
    var at = 0

    mutating func space() { while at < bytes.count, [32, 9, 10, 13].contains(bytes[at]) { at += 1 } }
    mutating func take(_ c: Character) -> Bool {
        space()
        if at < bytes.count, bytes[at] == c.asciiValue { at += 1; return true }
        return false
    }

    mutating func object(_ field: (inout JSONReader, String) -> Bool) -> Bool {
        guard take("{") else { return false }
        if take("}") { return true }
        repeat {
            guard let key = string(), take(":"), field(&self, key) else { return false }
        } while take(",")
        return take("}")
    }

    mutating func number() -> Double? {
        space()
        let start = at
        while at < bytes.count, "+-.eE0123456789".utf8.contains(bytes[at]) { at += 1 }
        return Double(String(decoding: bytes[start..<at], as: UTF8.self))
    }

    private mutating func unit() -> UInt16? {
        guard at + 4 <= bytes.count, let v = UInt16(String(decoding: bytes[at..<at + 4], as: UTF8.self), radix: 16) else { return nil }
        at += 4
        return v
    }

    mutating func string() -> String? {
        guard take("\"") else { return nil }
        var out: [UInt8] = []
        while at < bytes.count {
            let c = bytes[at]; at += 1
            if c == 34 { return String(decoding: out, as: UTF8.self) }
            if c != 92 { out.append(c); continue }
            guard at < bytes.count else { return nil }
            let e = bytes[at]; at += 1
            switch e {
            case 34, 92, 47: out.append(e)
            case 98: out.append(8)
            case 102: out.append(12)
            case 110: out.append(10)
            case 114: out.append(13)
            case 116: out.append(9)
            case 117:
                guard let first = unit() else { return nil }
                var units = [first]
                if UTF16.isLeadSurrogate(first), at + 2 <= bytes.count, bytes[at] == 92, bytes[at + 1] == 117 {
                    at += 2
                    guard let second = unit() else { return nil }
                    units.append(second)
                }
                out += Array(String(decoding: units, as: UTF16.self).utf8)
            default: return nil
            }
        }
        return nil
    }

    /// Passes over any value.
    mutating func skip(depth: Int) -> Bool {
        space()
        guard at < bytes.count, depth < 32 else { return false }
        switch bytes[at] {
        case 34: return string() != nil
        case 123: return object { reader, _ in reader.skip(depth: depth + 1) }
        case 91:
            at += 1
            if take("]") { return true }
            repeat { guard skip(depth: depth + 1) else { return false } } while take(",")
            return take("]")
        default:
            let start = at
            while at < bytes.count, !",}] \n\r\t".utf8.contains(bytes[at]) { at += 1 }
            return at > start
        }
    }
}
#endif
