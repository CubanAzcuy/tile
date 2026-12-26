import XCTest
@testable import TileCore

final class AuditFindingsTests: XCTestCase {
    func testReplacedAndClearedEntriesAreNotCountedTwice() throws {
        let cache = RealDiskCache(directory: FileManager.default.temporaryDirectory.appendingPathComponent("TileAudit-\(UInt64.random(in: 0 ... .max))"))
        defer { try? cache.clear() }
        for bytes in [100, 40] {
            let editor = try XCTUnwrap(cache.openEditor(key: "a"))
            try editor.writeData(Data(count: bytes))
            try editor.commit()
        }
        XCTAssertEqual(cache.size, 40)
        let editor = try XCTUnwrap(cache.openEditor(key: "a"))
        try editor.writeMetadata(Data(count: 5))
        try editor.commit()
        XCTAssertEqual(cache.size, 45)
        try cache.clear()
        XCTAssertEqual(cache.size, 0)
    }

    func testResizeWithBothSidesKeepsTheShapeAndAPictureIsNotEnlargedUnasked() async throws {
        let image = BitmapImage(width: 4, height: 2, format: .rgba8Premultiplied, colorSpace: .sRGB, density: 1,
                                hasAlpha: false, pixels: Data(count: 32))
        let fitted = try await ResizeTransformation(width: 2, height: 2).transform(image, size: .original)
        XCTAssertEqual([fitted.width, fitted.height], [2, 1])
        let larger = BitmapResampler.resample(image, targetSize: ImageSize(width: .pixels(40), height: .pixels(20)), scale: .fit, precision: .inexact)
        XCTAssertEqual(larger.0.width, 4)
    }

    private func freshCache() -> RealDiskCache {
        RealDiskCache(directory: FileManager.default.temporaryDirectory.appendingPathComponent("TileAudit-\(UInt64.random(in: 0 ... .max))"))
    }

    func testAnEditorThatIsLetGoUnlocksItsKey() throws {
        let cache = freshCache()
        defer { try? cache.clear() }
        do { _ = try XCTUnwrap(cache.openEditor(key: "a")) }
        XCTAssertNotNil(try cache.openEditor(key: "a"))
    }

    func testClearKeepsWhatIsBeingReadUntilItsReaderCloses() throws {
        let cache = freshCache()
        defer { try? cache.clear() }
        for key in ["a", "b"] {
            let editor = try XCTUnwrap(cache.openEditor(key: key))
            try editor.writeData(Data(count: 10))
            try editor.commit()
        }
        let snapshot = try XCTUnwrap(cache.openSnapshot(key: "a"))
        try cache.clear()
        XCTAssertTrue(FileManager.default.fileExists(atPath: snapshot.dataURL.path))
        XCTAssertNil(try cache.openSnapshot(key: "a"))
        XCTAssertNil(try cache.openSnapshot(key: "b"))
        XCTAssertEqual(cache.size, 10)
        snapshot.close()
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.dataURL.path))
        XCTAssertEqual(cache.size, 0)
    }

    func testADataURIKeepsItsPercentEncodedBytes() throws {
        let fetcher = try XCTUnwrap(DataURIFetcherFactory.parse("data:image/png,%89PNG%0D%0A"))
        XCTAssertEqual([UInt8](fetcher.payload), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A])
    }

    func testAGIFWithoutALoopExtensionPlaysOnce() throws {
        // One white pixel.
        let gif: [UInt8] = Array("GIF89a".utf8) + [1, 0, 1, 0, 0x80, 0, 0, 255, 255, 255, 0, 0, 0,
                                                   0x2C, 0, 0, 0, 0, 1, 0, 1, 0, 0, 2, 2, 0x44, 0x01, 0, 0x3B]
        XCTAssertEqual(try GIFDecoder.decodeGIF(Data(gif)).loopCount, 1)
        // Cut off in a second frame: the first is shown.
        XCTAssertEqual(try GIFDecoder.decodeGIF(Data(gif.dropLast() + [0x2C, 0, 0])).frames.count, 1)
    }

    func testALargeReductionAveragesEveryPixel() {
        // Black and white columns in turn: sampled at four points this comes out black or white, not grey.
        var pixels = Data(count: 8 * 8 * 4)
        for y in 0..<8 { for x in 0..<8 { for c in 0..<4 { pixels[(y * 8 + x) * 4 + c] = x % 2 == 0 || c == 3 ? 255 : 0 } } }
        let image = BitmapImage(width: 8, height: 8, hasAlpha: false, pixels: pixels)
        let small = BitmapResampler.resample(image, targetSize: .fixed(2, 2), scale: .fit, precision: .inexact).0
        XCTAssertEqual(small.pixels[0], 128)
    }
}
