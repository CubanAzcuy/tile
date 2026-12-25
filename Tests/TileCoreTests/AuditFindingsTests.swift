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
}
