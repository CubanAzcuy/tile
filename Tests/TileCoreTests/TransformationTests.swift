#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif
import XCTest

@testable import TileCore

private func makeBitmap(
    width: Int,
    height: Int,
    pixel: (Int, Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8)
) -> BitmapImage {
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let value = pixel(x, y)
            let offset = (y * width + x) * 4
            pixels[offset] = value.r
            pixels[offset + 1] = value.g
            pixels[offset + 2] = value.b
            pixels[offset + 3] = value.a
        }
    }
    return BitmapImage(width: width, height: height, hasAlpha: true, pixels: Data(pixels))
}

private func pixel(_ image: BitmapImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
    let offset = y * image.bytesPerRow + x * 4
    let bytes = [UInt8](image.pixels)
    return (bytes[offset], bytes[offset + 1], bytes[offset + 2], bytes[offset + 3])
}

private func assertPixel(
    _ image: BitmapImage,
    x: Int,
    y: Int,
    equals expected: (r: UInt8, g: UInt8, b: UInt8, a: UInt8),
    file: StaticString = #filePath,
    line: UInt = #line
) {
    let value = pixel(image, x: x, y: y)
    XCTAssertEqual([value.r, value.g, value.b, value.a], [expected.r, expected.g, expected.b, expected.a], file: file, line: line)
}

final class TransformationTests: XCTestCase {
    // MARK: ResizeTransformation

    func testResizeToFixedDimensions() async throws {
        let image = makeBitmap(width: 4, height: 4) { _, _ in (255, 0, 0, 255) }
        let transformation = ResizeTransformation(width: 2, height: 2)
        let resized = try await transformation.transform(image, size: .original)
        XCTAssertEqual(resized.width, 2)
        XCTAssertEqual(resized.height, 2)
        // A uniform image must stay uniform after bilinear scaling.
        assertPixel(resized, x: 0, y: 0, equals: (255, 0, 0, 255))
        assertPixel(resized, x: 1, y: 1, equals: (255, 0, 0, 255))
    }

    func testResizeKeepsAspectRatioWhenOneAxisIsNil() async throws {
        let image = makeBitmap(width: 4, height: 2) { _, _ in (0, 0, 255, 255) }
        let transformation = ResizeTransformation(width: 8)
        let resized = try await transformation.transform(image, size: .original)
        XCTAssertEqual(resized.width, 8)
        XCTAssertEqual(resized.height, 4)
        XCTAssertEqual(transformation.cacheKey, "resize(w=8,h=auto,scale=fit)")
    }

    // MARK: CircleCropTransformation

    func testCircleCropMasksCornersAndKeepsCenter() async throws {
        let image = makeBitmap(width: 8, height: 8) { _, _ in (255, 0, 0, 255) }
        let cropped = try await CircleCropTransformation().transform(image, size: .original)
        XCTAssertEqual(cropped.width, 8)
        XCTAssertEqual(cropped.height, 8)
        XCTAssertTrue(cropped.hasAlpha)
        // The exact center is fully inside the circle.
        assertPixel(cropped, x: 3, y: 3, equals: (255, 0, 0, 255))
        assertPixel(cropped, x: 4, y: 4, equals: (255, 0, 0, 255))
        // Corners are far outside the circle and fully transparent.
        assertPixel(cropped, x: 0, y: 0, equals: (0, 0, 0, 0))
        assertPixel(cropped, x: 7, y: 7, equals: (0, 0, 0, 0))
        assertPixel(cropped, x: 7, y: 0, equals: (0, 0, 0, 0))
        assertPixel(cropped, x: 0, y: 7, equals: (0, 0, 0, 0))
    }

    func testCircleCropOfNonSquareCropsToSquare() async throws {
        // The middle half green, the sides red: what is left is the middle.
        let image = makeBitmap(width: 16, height: 8) { x, _ in (4..<12).contains(x) ? (0, 255, 0, 255) : (255, 0, 0, 255) }
        let cropped = try await CircleCropTransformation().transform(image, size: .original)
        XCTAssertEqual(cropped.width, 8)
        XCTAssertEqual(cropped.height, 8)
        assertPixel(cropped, x: 1, y: 4, equals: (0, 255, 0, 255))
        assertPixel(cropped, x: 6, y: 4, equals: (0, 255, 0, 255))
    }

    // MARK: RoundedCornersTransformation

    func testRoundedCornersClearsCornersAndKeepsCenter() async throws {
        let image = makeBitmap(width: 8, height: 8) { _, _ in (0, 0, 255, 255) }
        let transformation = RoundedCornersTransformation(radius: 2)
        let rounded = try await transformation.transform(image, size: .original)
        XCTAssertEqual(rounded.width, 8)
        XCTAssertEqual(rounded.height, 8)
        XCTAssertTrue(rounded.hasAlpha)
        assertPixel(rounded, x: 3, y: 3, equals: (0, 0, 255, 255))
        assertPixel(rounded, x: 4, y: 4, equals: (0, 0, 255, 255))
        assertPixel(rounded, x: 0, y: 0, equals: (0, 0, 0, 0))
        assertPixel(rounded, x: 7, y: 7, equals: (0, 0, 0, 0))
        assertPixel(rounded, x: 7, y: 0, equals: (0, 0, 0, 0))
        assertPixel(rounded, x: 0, y: 7, equals: (0, 0, 0, 0))
        // Points clear of every rounded corner stay fully opaque.
        assertPixel(rounded, x: 4, y: 2, equals: (0, 0, 255, 255))
        assertPixel(rounded, x: 2, y: 4, equals: (0, 0, 255, 255))
        XCTAssertEqual(transformation.cacheKey, "roundedCorners(tl=2.0,tr=2.0,br=2.0,bl=2.0)")
    }

    func testRoundedCornersSupportsPerCornerRadii() async throws {
        let image = makeBitmap(width: 8, height: 8) { _, _ in (255, 255, 0, 255) }
        let rounded = try await RoundedCornersTransformation(
            topLeft: 0,
            topRight: 4,
            bottomRight: 0,
            bottomLeft: 4
        ).transform(image, size: .original)
        // The zero-radius corners keep their pixels; a radius of half the side
        // clears the opposite corners entirely.
        XCTAssertGreaterThan(pixel(rounded, x: 0, y: 0).a, 0)
        XCTAssertGreaterThan(pixel(rounded, x: 7, y: 7).a, 0)
        assertPixel(rounded, x: 7, y: 0, equals: (0, 0, 0, 0))
        assertPixel(rounded, x: 0, y: 7, equals: (0, 0, 0, 0))
        // Well inside the shape everything stays fully opaque.
        assertPixel(rounded, x: 1, y: 1, equals: (255, 255, 0, 255))
        assertPixel(rounded, x: 6, y: 6, equals: (255, 255, 0, 255))
    }

    // MARK: BoxBlurTransformation

    func testBoxBlurUniformImageIsUnchanged() async throws {
        let image = makeBitmap(width: 4, height: 4) { _, _ in (200, 100, 50, 255) }
        let blur = BoxBlurTransformation(radius: 1)
        let blurred = try await blur.transform(image, size: .original)
        XCTAssertEqual(blurred.width, 4)
        XCTAssertEqual(blurred.height, 4)
        assertPixel(blurred, x: 1, y: 1, equals: (200, 100, 50, 255))
        assertPixel(blurred, x: 3, y: 3, equals: (200, 100, 50, 255))
    }

    func testBoxBlurSpreadsEdgeIntoNeighbors() async throws {
        // Left half black, right half white.
        let image = makeBitmap(width: 4, height: 1) { x, _ in
            x < 2 ? (0, 0, 0, 255) : (255, 255, 255, 255)
        }
        let blur = BoxBlurTransformation(radius: 1)
        let blurred = try await blur.transform(image, size: .original)
        let left = pixel(blurred, x: 0, y: 0)
        let nearEdge = pixel(blurred, x: 1, y: 0)
        let farEdge = pixel(blurred, x: 3, y: 0)
        XCTAssertGreaterThan(nearEdge.r, 0)
        XCTAssertLessThan(nearEdge.r, 255)
        XCTAssertGreaterThan(nearEdge.r, left.r)
        XCTAssertEqual(farEdge.r, 255)
        XCTAssertEqual(blur.cacheKey, "boxBlur(r=1)")
    }
}
