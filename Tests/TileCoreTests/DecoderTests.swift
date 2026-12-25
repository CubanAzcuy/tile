#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif
import XCTest

@testable import TileCore

#if canImport(ImageIO)
import ImageIO
import CoreGraphics
#endif

// Byte-level builders for the minimal images the pure-Swift decoders accept.

private func le16(_ value: Int) -> [UInt8] {
    [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)]
}

private func le32(_ value: Int) -> [UInt8] {
    [
        UInt8(value & 0xFF),
        UInt8((value >> 8) & 0xFF),
        UInt8((value >> 16) & 0xFF),
        UInt8((value >> 24) & 0xFF),
    ]
}

private func be32(_ value: Int) -> [UInt8] {
    [
        UInt8((value >> 24) & 0xFF),
        UInt8((value >> 16) & 0xFF),
        UInt8((value >> 8) & 0xFF),
        UInt8(value & 0xFF),
    ]
}

// MARK: - BMP

private func makeBMP(width: Int, height: Int, bitsPerPixel: Int, topDownRows: [[UInt8]]) -> Data {
    // `topDownRows[0]` is the visually top row.
    let bytesPerPixel = bitsPerPixel / 8
    let rowSize = (width * bytesPerPixel + 3) & ~3
    let dataOffset = 14 + 40
    var pixels: [UInt8] = []
    // BMP is stored bottom-up by default.
    for row in topDownRows.reversed() {
        pixels.append(contentsOf: row)
        pixels.append(contentsOf: [UInt8](repeating: 0, count: rowSize - row.count))
    }
    var data: [UInt8] = [0x42, 0x4D]
    data.append(contentsOf: le32(dataOffset + pixels.count))
    data.append(contentsOf: [0, 0, 0, 0])
    data.append(contentsOf: le32(dataOffset))
    data.append(contentsOf: le32(40))
    data.append(contentsOf: le32(width))
    data.append(contentsOf: le32(height))
    data.append(contentsOf: le16(1))
    data.append(contentsOf: le16(bitsPerPixel))
    data.append(contentsOf: le32(0))
    data.append(contentsOf: le32(pixels.count))
    data.append(contentsOf: le32(2835))
    data.append(contentsOf: le32(2835))
    data.append(contentsOf: le32(0))
    data.append(contentsOf: le32(0))
    data.append(contentsOf: pixels)
    return Data(data)
}

// MARK: - PNG

private final class BitWriter {
    private var bytes: [UInt8] = []
    private var bitPosition = 0

    /// Writes `count` bits of `value`, least significant bit first.
    func writeBits(_ value: Int, _ count: Int) {
        for offset in 0..<count {
            let bit = (value >> offset) & 1
            if bitPosition % 8 == 0 { bytes.append(0) }
            if bit != 0 {
                bytes[bitPosition / 8] |= UInt8(1 << (bitPosition % 8))
            }
            bitPosition += 1
        }
    }

    /// Writes a Huffman code, most significant bit first (deflate convention).
    func writeCode(_ value: Int, _ count: Int) {
        for offset in stride(from: count - 1, through: 0, by: -1) {
            writeBits((value >> offset) & 1, 1)
        }
    }

    func alignToByte() {
        bitPosition = (bitPosition + 7) & ~7
    }

    var data: [UInt8] { bytes }
}

private func fixedHuffmanLiteral(_ value: Int, into writer: BitWriter) {
    let literal = value
    if literal < 144 {
        writer.writeCode(0x30 + literal, 8)
    } else {
        writer.writeCode(0x190 + (literal - 144), 9)
    }
}

/// Wraps `literals` in a single fixed-Huffman deflate block inside a zlib
/// container (literal-only; block end symbol terminates each block).
private func zlibFixedHuffman(_ literals: [UInt8]) -> [UInt8] {
    var writer = BitWriter()
    writer.writeBits(1, 1) // BFINAL
    writer.writeBits(1, 2) // BTYPE = fixed Huffman
    for literal in literals {
        fixedHuffmanLiteral(Int(literal), into: writer)
    }
    fixedHuffmanLiteral(256, into: writer) // end of block
    writer.alignToByte()
    var stream: [UInt8] = [0x78, 0x01]
    stream.append(contentsOf: writer.data)
    var s1: UInt32 = 1
    var s2: UInt32 = 0
    for byte in literals {
        s1 = (s1 + UInt32(byte)) % 65_521
        s2 = (s2 + s1) % 65_521
    }
    let adler = Int(s2 << 16 | s1)
    stream.append(contentsOf: be32(adler))
    return stream
}

/// Wraps `payload` in a single stored (uncompressed) deflate block inside a
/// zlib container.
private func zlibStored(_ payload: [UInt8]) -> [UInt8] {
    var stream: [UInt8] = [0x78, 0x01, 0x01]
    stream.append(contentsOf: le16(payload.count))
    stream.append(contentsOf: le16(~payload.count & 0xFFFF))
    stream.append(contentsOf: payload)
    var s1: UInt32 = 1
    var s2: UInt32 = 0
    for byte in payload {
        s1 = (s1 + UInt32(byte)) % 65_521
        s2 = (s2 + s1) % 65_521
    }
    stream.append(contentsOf: be32(Int(s2 << 16 | s1)))
    return stream
}

private let crcTable: [UInt32] = {
    (0..<256).map { index -> UInt32 in
        var value = UInt32(index)
        for _ in 0..<8 {
            value = (value & 1) != 0 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1
        }
        return value
    }
}()

private func crc32(_ bytes: [UInt8]) -> UInt32 {
    var crc: UInt32 = 0xFFFF_FFFF
    for byte in bytes {
        crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
    }
    return crc ^ 0xFFFF_FFFF
}

private func pngChunk(_ type: String, _ payload: [UInt8]) -> [UInt8] {
    var chunk: [UInt8] = be32(payload.count)
    chunk.append(contentsOf: Array(type.utf8))
    chunk.append(contentsOf: payload)
    let crc = crc32(Array(type.utf8) + payload)
    chunk.append(contentsOf: be32(Int(crc)))
    return chunk
}

private func makePNG(
    width: Int,
    height: Int,
    colorType: Int,
    palette: [UInt8] = [],
    paletteAlpha: [UInt8] = [],
    idat: [UInt8]
) -> Data {
    var ihdr: [UInt8] = be32(width) + be32(height)
    ihdr.append(contentsOf: [8, UInt8(colorType), 0, 0, 0])
    var data: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    data.append(contentsOf: pngChunk("IHDR", ihdr))
    if !palette.isEmpty {
        data.append(contentsOf: pngChunk("PLTE", palette))
    }
    if !paletteAlpha.isEmpty {
        data.append(contentsOf: pngChunk("tRNS", paletteAlpha))
    }
    data.append(contentsOf: pngChunk("IDAT", idat))
    data.append(contentsOf: pngChunk("IEND", []))
    return Data(data)
}

// MARK: - GIF

/// Literal-only LZW encoding: a clear code, then every pixel index as a
/// literal code at the initial code width, then the end code. The decoder
/// accepts this stream because it only grows the code width after emitting a
/// dictionary code, which never happens here.
private func gifLZW(indices: [UInt8], minCodeSize: Int) -> [UInt8] {
    let clear = 1 << minCodeSize
    let end = clear + 1
    let writer = BitWriter()
    var codeSize = minCodeSize + 1
    var nextCode = end + 1
    writer.writeBits(clear, codeSize)
    for (idx, index) in indices.enumerated() {
        writer.writeBits(Int(index), codeSize)
        if idx > 0 {
            nextCode += 1
            if nextCode == (1 << codeSize), codeSize < 12 {
                codeSize += 1
            }
        }
    }
    writer.writeBits(end, codeSize)
    writer.alignToByte()
    return writer.data
}

private func subBlocks(_ data: [UInt8]) -> [UInt8] {
    var out: [UInt8] = []
    var offset = 0
    while offset < data.count {
        let chunk = data[offset..<min(offset + 255, data.count)]
        out.append(UInt8(chunk.count))
        out.append(contentsOf: chunk)
        offset += 255
    }
    out.append(0)
    return out
}

private func makeGIF(
    width: Int,
    height: Int,
    loopCount: Int? = nil,
    frameDelay: Int = 5,
    frames: [[UInt8]]
) -> Data {
    var data: [UInt8] = Array("GIF89a".utf8)
    data.append(contentsOf: le16(width))
    data.append(contentsOf: le16(height))
    data.append(0x81) // global color table present, 4 entries
    data.append(0)
    data.append(0)
    data.append(contentsOf: [
        255, 0, 0, // 0: red
        0, 255, 0, // 1: green
        0, 0, 255, // 2: blue
        255, 255, 255, // 3: white
    ])
    if let loopCount {
        data.append(contentsOf: [0x21, 0xFF])
        data.append(0x0B)
        data.append(contentsOf: Array("NETSCAPE2.0".utf8))
        data.append(0x03)
        data.append(0x01)
        data.append(contentsOf: le16(loopCount))
        data.append(0)
    }
    for indices in frames {
        data.append(contentsOf: [0x21, 0xF9, 0x04])
        data.append(0x00) // no disposal, no transparency
        data.append(contentsOf: le16(frameDelay))
        data.append(0)
        data.append(0)
        data.append(0x2C)
        data.append(contentsOf: le16(0) + le16(0) + le16(width) + le16(height))
        data.append(0)
        data.append(2) // minimum code size
        data.append(contentsOf: subBlocks(gifLZW(indices: indices, minCodeSize: 2)))
    }
    data.append(0x3B)
    return Data(data)
}

// MARK: - Tests

private func pixel(_ image: BitmapImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
    let offset = y * image.bytesPerRow + x * 4
    let bytes = [UInt8](image.pixels)
    return (bytes[offset], bytes[offset + 1], bytes[offset + 2], bytes[offset + 3])
}

private func decode(
    _ factory: ImageDecoderFactory,
    _ data: Data,
    options: DecodeOptions = DecodeOptions()
) async throws -> DecodeResult {
    try await factory.create(source: .memory(data, mimeType: nil), options: options)!
        .decode()
}

final class DecoderTests: XCTestCase {
    // MARK: BMP

    func testBMP24Bit() async throws {
        let topRow: [UInt8] = [0, 0, 255, 0, 255, 0] // BGR: red, green
        let bottomRow: [UInt8] = [255, 0, 0, 255, 255, 255] // BGR: blue, white
        let data = makeBMP(width: 2, height: 2, bitsPerPixel: 24, topDownRows: [topRow, bottomRow])
        let result = try await decode(BMPDecoderFactory(), data)
        let image = try XCTUnwrap(result.image as? BitmapImage)
        XCTAssertEqual(image.width, 2)
        XCTAssertEqual(image.height, 2)
        XCTAssertEqual(image.format, .rgba8Premultiplied)
        XCTAssertFalse(image.hasAlpha)
        XCTAssertEqual(pixel(image, x: 0, y: 0).r, 255)
        XCTAssertEqual(pixel(image, x: 0, y: 0).g, 0)
        XCTAssertEqual(pixel(image, x: 0, y: 0).b, 0)
        XCTAssertEqual(pixel(image, x: 1, y: 0).g, 255)
        XCTAssertEqual(pixel(image, x: 0, y: 1).b, 255)
        XCTAssertEqual(pixel(image, x: 1, y: 1).r, 255)
        XCTAssertEqual(pixel(image, x: 1, y: 1).a, 255)
    }

    func testBMP32BitWithAlpha() async throws {
        let row: [UInt8] = [255, 0, 0, 128, 0, 0, 255, 255] // BGRA: half-alpha blue, opaque red
        let data = makeBMP(width: 2, height: 1, bitsPerPixel: 32, topDownRows: [row])
        let result = try await decode(BMPDecoderFactory(), data)
        let image = try XCTUnwrap(result.image as? BitmapImage)
        XCTAssertTrue(image.hasAlpha)
        let translucent = pixel(image, x: 0, y: 0)
        XCTAssertEqual(translucent.b, 128) // premultiplied
        XCTAssertEqual(translucent.a, 128)
        let opaque = pixel(image, x: 1, y: 0)
        XCTAssertEqual(opaque.r, 255)
        XCTAssertEqual(opaque.a, 255)
    }

    // MARK: PPM

    func testPPMBinaryP6() async throws {
        var data = Data("P6\n2 1\n255\n".utf8)
        data.append(contentsOf: [255, 0, 0, 10, 20, 30])
        let result = try await decode(PPMDecoderFactory(), data)
        let image = try XCTUnwrap(result.image as? BitmapImage)
        XCTAssertEqual(image.width, 2)
        XCTAssertEqual(image.height, 1)
        XCTAssertFalse(image.hasAlpha)
        XCTAssertEqual(pixel(image, x: 0, y: 0).r, 255)
        XCTAssertEqual(pixel(image, x: 1, y: 0).r, 10)
        XCTAssertEqual(pixel(image, x: 1, y: 0).g, 20)
        XCTAssertEqual(pixel(image, x: 1, y: 0).b, 30)
        XCTAssertEqual(pixel(image, x: 0, y: 0).a, 255)
    }

    func testPPMAsciiP3WithMaxval() async throws {
        let data = Data("P3\n# a comment\n2 1 100\n100 0 0  50 50 50\n".utf8)
        let result = try await decode(PPMDecoderFactory(), data)
        let image = try XCTUnwrap(result.image as? BitmapImage)
        XCTAssertEqual(pixel(image, x: 0, y: 0).r, 255) // 100/100 scaled to 255
        XCTAssertEqual(pixel(image, x: 1, y: 0).r, 128) // 50/100 rounds to 128
        XCTAssertEqual(pixel(image, x: 1, y: 0).g, 128)
    }

    // MARK: PNG

    func testPNGRGBStoredBlock() async throws {
        let raw: [UInt8] = [0] + [255, 0, 0, 0, 255, 0] // filter 0, one red + one green pixel
        let data = makePNG(width: 2, height: 1, colorType: 2, idat: zlibStored(raw))
        let result = try await decode(PNGDecoderFactory(), data)
        let image = try XCTUnwrap(result.image as? BitmapImage)
        XCTAssertEqual(image.width, 2)
        XCTAssertEqual(image.height, 1)
        XCTAssertFalse(image.hasAlpha)
        XCTAssertEqual(pixel(image, x: 0, y: 0).r, 255)
        XCTAssertEqual(pixel(image, x: 1, y: 0).g, 255)
    }

    func testPNGRGBAFixedHuffmanWithFilters() async throws {
        // Row 0 uses the Sub filter, row 1 the Up filter.
        let raw: [UInt8] = [
            1, // Sub
            255, 0, 0, 255, // first pixel raw -> (255, 0, 0, 255)
            0, 128, 0, 0, // second pixel delta -> (255, 128, 0, 255)
            2, // Up
            1, 0, 255, 0, // (0, 0, 255, 255) - (255, 0, 0, 255) mod 256
            1, 127, 0, 0, // (0, 255, 0, 255) - (255, 128, 0, 255) mod 256
        ]
        let data = makePNG(width: 2, height: 2, colorType: 6, idat: zlibFixedHuffman(raw))
        let result = try await decode(PNGDecoderFactory(), data)
        let image = try XCTUnwrap(result.image as? BitmapImage)
        XCTAssertEqual(image.width, 2)
        XCTAssertEqual(image.height, 2)
        XCTAssertTrue(image.hasAlpha)
        let first = pixel(image, x: 0, y: 0)
        XCTAssertEqual([first.r, first.g, first.b, first.a], [255, 0, 0, 255])
        let second = pixel(image, x: 1, y: 0)
        XCTAssertEqual([second.r, second.g, second.b, second.a], [255, 128, 0, 255])
        let third = pixel(image, x: 0, y: 1)
        XCTAssertEqual([third.r, third.g, third.b, third.a], [0, 0, 255, 255])
        let fourth = pixel(image, x: 1, y: 1)
        XCTAssertEqual([fourth.r, fourth.g, fourth.b, fourth.a], [0, 255, 0, 255])
    }

    func testPNGIndexedWithPaletteAlpha() async throws {
        // Two indexed pixels; the second palette entry is half transparent.
        let raw: [UInt8] = [0, 0, 1]
        let data = makePNG(
            width: 2,
            height: 1,
            colorType: 3,
            palette: [255, 0, 0, 255, 0, 0],
            paletteAlpha: [255, 128],
            idat: zlibStored(raw)
        )
        let result = try await decode(PNGDecoderFactory(), data)
        let image = try XCTUnwrap(result.image as? BitmapImage)
        XCTAssertTrue(image.hasAlpha)
        let opaque = pixel(image, x: 0, y: 0)
        XCTAssertEqual([opaque.r, opaque.g, opaque.b, opaque.a], [255, 0, 0, 255])
        let translucent = pixel(image, x: 1, y: 0)
        XCTAssertEqual([translucent.r, translucent.g, translucent.b, translucent.a], [128, 0, 0, 128])
    }

    func testPPMSamplesOutsideTheirRange() async throws {
        let high = try await decode(PPMDecoderFactory(), Data(Array("P6 1 1 1\n".utf8) + [255, 255, 255]))
        XCTAssertEqual(pixel(try XCTUnwrap(high.image as? BitmapImage), x: 0, y: 0).r, 255)
        let low = try await decode(PPMDecoderFactory(), Data(Array("P3 1 1 255 -1 0 0".utf8)))
        XCTAssertEqual(pixel(try XCTUnwrap(low.image as? BitmapImage), x: 0, y: 0).r, 0)
    }

    // MARK: GIF

    /// A small file whose frames would take gigabytes.
    func testAGIFStopsWhereItsFramesNoLongerFit() async throws {
        var bytes: [UInt8] = Array("GIF89a".utf8) + le16(4000) + le16(4000) + [0x81, 0, 0] + [255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255]
        for _ in 0..<20 { bytes += [0x2C] + le16(0) + le16(0) + le16(1) + le16(1) + [0, 2] + subBlocks(gifLZW(indices: [1], minCodeSize: 2)) }
        let whole = try await decode(GIFDecoderFactory(), Data(bytes + [0x3B]))
        XCTAssertEqual((whole.image as? AnimatedTileImage)?.frames.count, 4, "4 of 16 megapixels fit in 64")
        let small = try await decode(GIFDecoderFactory(), Data(bytes + [0x3B]), options: DecodeOptions(size: ImageSize(width: .pixels(40), height: .pixels(40))))
        let frames = try XCTUnwrap(small.image as? AnimatedTileImage).frames
        XCTAssertEqual(frames.count, 20)
        XCTAssertEqual(frames.map(\.image.width), Array(repeating: 40, count: 20))
        XCTAssertTrue(small.isSampled)
    }

    func testGIFSingleFrame() async throws {
        let data = makeGIF(
            width: 2,
            height: 2,
            frameDelay: 5,
            frames: [[0, 1, 2, 3]]
        )
        let result = try await decode(GIFDecoderFactory(), data)
        let image = try XCTUnwrap(result.image as? BitmapImage)
        XCTAssertEqual(image.width, 2)
        XCTAssertEqual(image.height, 2)
        XCTAssertEqual(pixel(image, x: 0, y: 0).r, 255)
        XCTAssertEqual(pixel(image, x: 1, y: 0).g, 255)
        XCTAssertEqual(pixel(image, x: 0, y: 1).b, 255)
        let white = pixel(image, x: 1, y: 1)
        XCTAssertEqual([white.r, white.g, white.b], [255, 255, 255])
    }

    func testGIFTwoFrameAnimated() async throws {
        let data = makeGIF(
            width: 2,
            height: 2,
            loopCount: 3,
            frameDelay: 10,
            frames: [
                [0, 1, 2, 3],
                [3, 3, 3, 3],
            ]
        )
        let result = try await decode(GIFDecoderFactory(), data)
        let animated = try XCTUnwrap(result.image as? AnimatedTileImage)
        XCTAssertEqual(animated.frames.count, 2)
        XCTAssertEqual(animated.loopCount, 3)
        XCTAssertEqual(animated.frames[0].duration, 0.1, accuracy: 0.001)
        // The second frame repaints the whole canvas white.
        let second = animated.frames[1].image
        let white = pixel(second, x: 1, y: 1)
        XCTAssertEqual([white.r, white.g, white.b], [255, 255, 255])
        XCTAssertEqual(white.a, 255)
    }

    // MARK: Resampling

    func testBitmapResamplerDownsample() async throws {
        var pixels = [UInt8](repeating: 0, count: 2 * 2 * 4)
        for index in 0..<(2 * 2) {
            pixels[index * 4 + 0] = 255
            pixels[index * 4 + 3] = 255
        }
        let image = BitmapImage(width: 2, height: 2, hasAlpha: false, pixels: Data(pixels))
        let (downsampled, isSampled) = BitmapResampler.resample(
            image,
            targetSize: .fixed(1, 1),
            scale: .fit,
            precision: .exact
        )
        XCTAssertEqual(downsampled.width, 1)
        XCTAssertEqual(downsampled.height, 1)
        XCTAssertTrue(isSampled)
        XCTAssertEqual(pixel(downsampled, x: 0, y: 0).r, 255)

        XCTAssertEqual(
            BitmapResampler.resolvedSize(
                for: ImageSize(width: .pixels(4), height: .undefined),
                sourceWidth: 2,
                sourceHeight: 1,
                scale: .fit,
                precision: .automatic
            )?.height.pixelValue,
            2
        )

        let unchanged = BitmapResampler.resample(
            image,
            targetSize: .original,
            scale: .fit,
            precision: .automatic
        )
        XCTAssertEqual(unchanged.0.width, 2)
        XCTAssertFalse(unchanged.isSampled)
    }

    func testDecodersResampleToRequestedSize() async throws {
        let topRow: [UInt8] = [255, 255, 255, 255, 255, 255]
        let data = makeBMP(width: 2, height: 1, bitsPerPixel: 24, topDownRows: [topRow])
        let result = try await decode(
            BMPDecoderFactory(),
            data,
            options: DecodeOptions(size: .fixed(1, 1), precision: .exact)
        )
        let image = try XCTUnwrap(result.image as? BitmapImage)
        XCTAssertEqual(image.width, 1)
        XCTAssertEqual(image.height, 1)
        XCTAssertTrue(result.isSampled)
    }

    // MARK: ImageIO

    #if canImport(ImageIO)
    func testImageIODecoderDecodesPNG() async throws {
        let raw: [UInt8] = [0, 255, 0, 0, 0, 255, 0]
        let data = makePNG(width: 2, height: 1, colorType: 2, idat: zlibStored(raw))
        let source = ImageSource.memory(data, mimeType: "image/png")
        let decoder = try XCTUnwrap(ImageIODecoderFactory().create(source: source, options: DecodeOptions()))
        let result = try await decoder.decode()
        let image = try XCTUnwrap(result.image as? BitmapImage)
        XCTAssertEqual(image.width, 2)
        XCTAssertEqual(image.height, 1)
    }

    func testImageIODecoderFactoryRejectsPPM() throws {
        let source = ImageSource.memory(Data("P6\n1 1\n255\n".utf8), mimeType: nil)
        XCTAssertNil(ImageIODecoderFactory().create(source: source, options: DecodeOptions()))
    }
    #endif
}
