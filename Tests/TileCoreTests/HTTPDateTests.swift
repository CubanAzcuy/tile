#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
import class Foundation.DateFormatter
import class Foundation.JSONDecoder
import class Foundation.JSONEncoder
import struct Foundation.Locale
import struct Foundation.TimeZone
import struct Foundation.Date
#else
import Foundation
#endif
@testable import TileCore
import XCTest

final class HTTPDateTests: XCTestCase {
    private let known = 784_111_777.0     // the example of RFC 9110

    func testTheThreeForms() {
        for text in ["Sun, 06 Nov 1994 08:49:37 GMT", "Sunday, 06-Nov-94 08:49:37 GMT", "Sun Nov  6 08:49:37 1994"] {
            XCTAssertEqual(HTTPDateParser.parse(text)?.timeIntervalSince1970, known, text)
        }
        XCTAssertNil(HTTPDateParser.parse(nil))
        XCTAssertNil(HTTPDateParser.parse("tomorrow"))
    }

    /// Both parsers refuse these.
    func testWhatIsNotADate() {
        for text in ["", "0", "-1", "Sun, 31 Nov 1994 08:49:37 GMT", "Sun, 06 Nov 1994 24:00:00 GMT",
                     "Sun, 06 Nov 1994 08:49 GMT", "Sun, 06 Xyz 1994 08:49:37 GMT", "Sun, 06 Nov 1994 08:49:37 CET",
                     "Sun, 00 Nov 1994 08:49:37 GMT", "Sun, 29 Feb 1900 08:49:37 GMT"] {
            XCTAssertNil(HTTPDateParser.parse(text), text)
        }
    }

    #if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
    private typealias Moment = SwiftMultiplatformFoundation.Date

    /// Any moment comes back from what `format` wrote, to the second.
    func testRoundTrip() {
        for _ in 0..<20_000 {
            let seconds = Double(Int.random(in: -2_000_000_000...10_000_000_000))
            let text = HTTPDateParser.format(Moment(timeIntervalSince1970: seconds))
            XCTAssertEqual(HTTPDateParser.parse(text)?.timeIntervalSince1970, seconds, text)
        }
    }

    /// The same answers as Foundation's DateFormatter, which it stands in for, in all three forms.
    func testAgainstDateFormatter() {
        let forms = ["EEE, dd MMM yyyy HH:mm:ss 'GMT'", "EEEE, dd-MMM-yy HH:mm:ss 'GMT'", "EEE MMM d HH:mm:ss yyyy"].map { form in
            let f = DateFormatter()
            f.locale = Foundation.Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone(identifier: "GMT")
            f.dateFormat = form
            return f
        }
        for _ in 0..<3_000 {
            // From 1980 to 2049: a two-digit year means the same to both there.
            let seconds = Double(Int.random(in: 315_532_800...2_500_000_000))
            let date = Foundation.Date(timeIntervalSince1970: seconds)
            XCTAssertEqual(HTTPDateParser.format(Moment(timeIntervalSince1970: seconds)), forms[0].string(from: date))
            for f in forms {
                let text = f.string(from: date)
                XCTAssertEqual(HTTPDateParser.parse(text)?.timeIntervalSince1970, seconds, text)
            }
        }
    }

    /// The metadata file is the same either way: each reads what the other wrote.
    func testMetadataAgainstFoundation() throws {
        let letters = ["a", "Z", "0", " ", "\"", "\\", "/", "\n", "\t", "\u{1}", "é", "€", "😀", "{", "}", ":", ","]
        func word() -> String { (0..<Int.random(in: 0...12)).map { _ in letters.randomElement()! }.joined() }
        for _ in 0..<500 {
            let headers = Dictionary((0..<Int.random(in: 0...5)).map { _ in (word(), word()) }) { a, _ in a }
            let value = CachedHTTPMetadata(statusCode: Int.random(in: 100...599), headers: headers, receivedAt: Double.random(in: 0...4e9))
            for read in [CachedHTTPMetadata(json: SwiftMultiplatformFoundation.Data(try JSONEncoder().encode(value).map { $0 })),
                         try JSONDecoder().decode(CachedHTTPMetadata.self, from: Foundation.Data(value.jsonData().bytes))] {
                XCTAssertEqual(read?.statusCode, value.statusCode)
                XCTAssertEqual(read?.headers, value.headers)
                XCTAssertEqual(read?.receivedAt, value.receivedAt)
            }
        }
        for bad in ["", "{", "[]", #"{"statusCode":200}"#, #"{"statusCode":"x","headers":{},"receivedAt":1}"#] {
            XCTAssertNil(CachedHTTPMetadata(json: SwiftMultiplatformFoundation.Data(bad.utf8)), bad)
        }
    }
    #endif
}
