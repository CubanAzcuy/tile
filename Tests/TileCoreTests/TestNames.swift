// Without Foundation: XCTest brings it in all the same on Linux, so say which of each the tests mean.
#if TILE_NO_FOUNDATION && os(Linux)
import SwiftMultiplatformFoundation
import TileCore

typealias Data = SwiftMultiplatformFoundation.Data
typealias URL = SwiftMultiplatformFoundation.URL
typealias Date = SwiftMultiplatformFoundation.Date
typealias UUID = SwiftMultiplatformFoundation.UUID
typealias TimeInterval = SwiftMultiplatformFoundation.TimeInterval
typealias FileManager = TileCore.FileManager

extension Data {
    func base64EncodedString() -> String {
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
        var out: [UInt8] = []
        for i in stride(from: 0, to: count, by: 3) {
            let n = Swift.min(3, count - i)
            var bits: UInt32 = 0
            for j in 0..<3 { bits = bits << 8 | UInt32(j < n ? self[i + j] : 0) }
            for j in 0..<4 { out.append(j <= n ? letters[Int(bits >> UInt32(18 - 6 * j) & 63)] : 61) }
        }
        return String(decoding: out, as: UTF8.self)
    }
}
#endif

#if os(Linux)
func autoreleasepool<T>(_ body: () throws -> T) rethrows -> T { try body() }    // Linux's Foundation has none
#endif
