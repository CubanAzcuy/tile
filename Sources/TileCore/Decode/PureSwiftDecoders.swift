#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif

// Pure-Swift decoders for formats ImageIO does not cover on every platform:
// BMP, PPM (Netpbm), PNG (full inflate + unfilter) and GIF (LZW + frames).
// All of them output premultiplied RGBA8 `BitmapImage`s and apply
// `BitmapResampler.resample` when `DecodeOptions.size` constrains dimensions.

/// Upper bound on decoded pixel counts; protects against malformed headers
/// requesting absurd allocations.
let maxDecodedPixels = 64_000_000

// MARK: - Format sniffing

enum PureImageFormat: Sendable {
    case bmp
    case ppm
    case png
    case gif

    /// Detects a pure-Swift-decodable format from the leading bytes.
    static func detect(_ header: Data) -> PureImageFormat? {
        let bytes = [UInt8](header.prefix(16))
        // "BM"
        if bytes.count >= 2, bytes[0] == 0x42, bytes[1] == 0x4D { return .bmp }
        // "P1"–"P6" followed by whitespace (Netpbm family)
        if bytes.count >= 3,
           bytes[0] == 0x50, bytes[1] >= 0x31, bytes[1] <= 0x36,
           isWhitespace(bytes[2]) {
            return .ppm
        }
        // PNG signature: 137 80 78 71 13 10 26 10
        if bytes.count >= 8,
           bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47,
           bytes[4] == 0x0D, bytes[5] == 0x0A, bytes[6] == 0x1A, bytes[7] == 0x0A {
            return .png
        }
        // "GIF8" (GIF87a / GIF89a)
        if bytes.count >= 4,
           bytes[0] == 0x47, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x38 {
            return .gif
        }
        return nil
    }

    static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0B || byte == 0x0C
    }
}

// MARK: - Byte helpers

enum ByteReader {
    static func le16(_ bytes: [UInt8], _ offset: Int) -> Int {
        Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
    }

    static func le32(_ bytes: [UInt8], _ offset: Int) -> Int {
        Int(bytes[offset])
            | (Int(bytes[offset + 1]) << 8)
            | (Int(bytes[offset + 2]) << 16)
            | (Int(bytes[offset + 3]) << 24)
    }

    static func be32(_ bytes: [UInt8], _ offset: Int) -> Int {
        (Int(bytes[offset]) << 24)
            | (Int(bytes[offset + 1]) << 16)
            | (Int(bytes[offset + 2]) << 8)
            | Int(bytes[offset + 3])
    }

    static func signedLe32(_ bytes: [UInt8], _ offset: Int) -> Int {
        Int(Int32(truncatingIfNeeded: le32(bytes, offset)))
    }
}

// MARK: - Bitmap assembly

enum BitmapFactory {
    /// Rounds `value * factor / 255` to nearest (SkMulDiv255Round).
    static func multiply(_ value: UInt8, _ factor: UInt8) -> UInt8 {
        UInt8(((Int(value) * Int(factor) + 127) * 257) >> 16)
    }

    /// Converts straight-alpha RGBA8 pixels into a premultiplied `BitmapImage`.
    static func premultipliedBitmap(
        width: Int,
        height: Int,
        rgba: [UInt8],
        hasAlpha: Bool
    ) -> BitmapImage {
        var pixels = rgba
        if hasAlpha {
            var index = 0
            while index < pixels.count {
                let alpha = pixels[index + 3]
                if alpha < 255 {
                    pixels[index] = multiply(pixels[index], alpha)
                    pixels[index + 1] = multiply(pixels[index + 1], alpha)
                    pixels[index + 2] = multiply(pixels[index + 2], alpha)
                }
                index += 4
            }
        }
        return BitmapImage(
            width: width,
            height: height,
            format: .rgba8Premultiplied,
            colorSpace: .sRGB,
            hasAlpha: hasAlpha,
            pixels: Data(pixels)
        )
    }
}

// MARK: - RFC 1950 / RFC 1951 inflate

struct BitReader {
    let bytes: [UInt8]
    var bitPosition = 0

    /// Reads `count` bits, LSB first.
    mutating func bits(_ count: Int) throws -> Int {
        var value = 0
        for offset in 0..<count {
            let position = bitPosition + offset
            let byteIndex = position >> 3
            guard byteIndex < bytes.count else {
                throw TileError.decodeFailed("inflate: unexpected end of stream")
            }
            value |= Int((bytes[byteIndex] >> (position & 7)) & 1) << offset
        }
        bitPosition += count
        return value
    }

    mutating func alignToByte() {
        bitPosition = (bitPosition + 7) & ~7
    }

    mutating func readBytes(_ count: Int) throws -> ArraySlice<UInt8> {
        alignToByte()
        let start = bitPosition >> 3
        guard start + count <= bytes.count else {
            throw TileError.decodeFailed("inflate: unexpected end of stored block")
        }
        bitPosition += count * 8
        return bytes[start..<(start + count)]
    }
}

/// Canonical Huffman decoder (zlib "puff" style).
struct HuffmanTable {
    private var counts: [Int]
    private var symbols: [Int]

    init(lengths: [UInt8]) throws {
        counts = Array(repeating: 0, count: 16)
        for length in lengths {
            guard length <= 15 else {
                throw TileError.decodeFailed("inflate: code length longer than 15")
            }
            if length > 0 { counts[Int(length)] += 1 }
        }
        var left = 1
        for length in 1...15 {
            left <<= 1
            left -= counts[length]
            if left < 0 {
                throw TileError.decodeFailed("inflate: over-subscribed Huffman code")
            }
        }
        var offsets = [Int](repeating: 0, count: 16)
        for length in 1..<15 {
            offsets[length + 1] = offsets[length] + counts[length]
        }
        symbols = [Int](repeating: 0, count: offsets[15] + counts[15])
        var next = offsets
        for (symbol, length) in lengths.enumerated() where length > 0 {
            symbols[next[Int(length)]] = symbol
            next[Int(length)] += 1
        }
    }

    func decode(_ reader: inout BitReader) throws -> Int {
        var code = 0
        var first = 0
        var index = 0
        for length in 1...15 {
            code |= try reader.bits(1)
            let count = counts[length]
            if code - count < first {
                return symbols[index + (code - first)]
            }
            index += count
            first += count
            first <<= 1
            code <<= 1
        }
        throw TileError.decodeFailed("inflate: invalid Huffman code")
    }
}

enum Inflate {
    /// Inflates a complete RFC 1950 zlib stream.
    /// Stops once there are `limit` bytes: a small stream may stand for gigabytes.
    static func inflateZlib(_ input: [UInt8], limit: Int = .max) throws -> [UInt8] {
        guard input.count >= 2 else {
            throw TileError.decodeFailed("inflate: truncated zlib header")
        }
        let cmf = input[0]
        let flg = input[1]
        guard cmf & 0x0F == 0x08 else {
            throw TileError.decodeFailed("inflate: unsupported compression method")
        }
        guard (Int(cmf) << 8 | Int(flg)) % 31 == 0 else {
            throw TileError.decodeFailed("inflate: corrupt zlib header")
        }
        guard flg & 0x20 == 0 else {
            throw TileError.decodeFailed("inflate: preset dictionaries are not supported")
        }
        var reader = BitReader(bytes: Array(input[2...]))
        var output: [UInt8] = []
        try inflateBlocks(&reader, &output, limit: limit)
        return output
    }

    private static let lengthBase: [Int] = [
        3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
        35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258,
    ]
    private static let lengthExtraBits: [Int] = [
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
        3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
    ]
    private static let distanceBase: [Int] = [
        1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
        257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145,
        8193, 12289, 16385, 24577,
    ]
    private static let distanceExtraBits: [Int] = [
        0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
        7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13,
    ]
    private static let codeLengthOrder: [UInt8] = [
        16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15,
    ]

    private static func inflateBlocks(_ reader: inout BitReader, _ output: inout [UInt8], limit: Int) throws {
        var isFinal = false
        while !isFinal && output.count < limit {
            isFinal = try reader.bits(1) == 1
            switch try reader.bits(2) {
            case 0:
                try inflateStored(&reader, &output)
            case 1:
                let (literalTable, distanceTable) = fixedTables()
                try inflateCodes(&reader, &output, literalTable: literalTable, distanceTable: distanceTable, limit: limit)
            case 2:
                let (literalTable, distanceTable) = try dynamicTables(&reader)
                try inflateCodes(&reader, &output, literalTable: literalTable, distanceTable: distanceTable, limit: limit)
            default:
                throw TileError.decodeFailed("inflate: invalid block type")
            }
        }
    }

    private static func inflateStored(_ reader: inout BitReader, _ output: inout [UInt8]) throws {
        let lengthBytes = try reader.readBytes(4)
        let length = Int(lengthBytes.first!) | (Int(lengthBytes.dropFirst().first!) << 8)
        let inverseLength = Int(lengthBytes.dropFirst(2).first!) | (Int(lengthBytes.last!) << 8)
        guard inverseLength == (~length & 0xFFFF) else {
            throw TileError.decodeFailed("inflate: stored block length check failed")
        }
        output.append(contentsOf: try reader.readBytes(length))
    }

    private static func inflateCodes(
        _ reader: inout BitReader,
        _ output: inout [UInt8],
        literalTable: HuffmanTable,
        distanceTable: HuffmanTable,
        limit: Int
    ) throws {
        while output.count < limit {
            let symbol = try literalTable.decode(&reader)
            if symbol < 256 {
                output.append(UInt8(symbol))
            } else if symbol == 256 {
                return
            } else {
                let lengthIndex = symbol - 257
                guard lengthIndex < lengthBase.count else {
                    throw TileError.decodeFailed("inflate: invalid length symbol")
                }
                let lengthExtra = try reader.bits(lengthExtraBits[lengthIndex])
                let length = lengthBase[lengthIndex] + lengthExtra
                let distanceSymbol = try distanceTable.decode(&reader)
                guard distanceSymbol < distanceBase.count else {
                    throw TileError.decodeFailed("inflate: invalid distance symbol")
                }
                let distanceExtra = try reader.bits(distanceExtraBits[distanceSymbol])
                let distance = distanceBase[distanceSymbol] + distanceExtra
                guard distance <= output.count else {
                    throw TileError.decodeFailed("inflate: distance too far back")
                }
                for _ in 0..<length {
                    output.append(output[output.count - distance])
                }
            }
        }
    }

    private static func fixedTables() -> (HuffmanTable, HuffmanTable) {
        var literalLengths = [UInt8](repeating: 0, count: 288)
        for symbol in 0..<144 { literalLengths[symbol] = 8 }
        for symbol in 144..<256 { literalLengths[symbol] = 9 }
        for symbol in 256..<280 { literalLengths[symbol] = 7 }
        for symbol in 280..<288 { literalLengths[symbol] = 8 }
        let distances = [UInt8](repeating: 5, count: 30)
        // The fixed tables are fixed by RFC 1951; failure is impossible.
        return (try! HuffmanTable(lengths: literalLengths), try! HuffmanTable(lengths: distances))
    }

    private static func dynamicTables(_ reader: inout BitReader) throws -> (HuffmanTable, HuffmanTable) {
        let literalExtra = try reader.bits(5)
        let literalCount = literalExtra + 257
        let distanceExtra = try reader.bits(5)
        let distanceCount = distanceExtra + 1
        let codeLengthExtra = try reader.bits(4)
        let codeLengthCount = codeLengthExtra + 4

        var codeLengths = [UInt8](repeating: 0, count: 19)
        for index in 0..<codeLengthCount {
            codeLengths[Int(codeLengthOrder[index])] = UInt8(try reader.bits(3))
        }
        let codeLengthTable = try HuffmanTable(lengths: codeLengths)

        var lengths = [UInt8](repeating: 0, count: literalCount + distanceCount)
        var index = 0
        while index < lengths.count {
            let symbol = try codeLengthTable.decode(&reader)
            switch symbol {
            case 0..<16:
                lengths[index] = UInt8(symbol)
                index += 1
            case 16:
                guard index > 0 else {
                    throw TileError.decodeFailed("inflate: repeat with no previous code length")
                }
                let extra = try reader.bits(2)
                let repeatCount = 3 + extra
                guard index + repeatCount <= lengths.count else {
                    throw TileError.decodeFailed("inflate: code length repeat overflow")
                }
                let value = lengths[index - 1]
                for _ in 0..<repeatCount {
                    lengths[index] = value
                    index += 1
                }
            case 17:
                let extra = try reader.bits(3)
                let repeatCount = 3 + extra
                guard index + repeatCount <= lengths.count else {
                    throw TileError.decodeFailed("inflate: code length repeat overflow")
                }
                index += repeatCount
            case 18:
                let extra = try reader.bits(7)
                let repeatCount = 11 + extra
                guard index + repeatCount <= lengths.count else {
                    throw TileError.decodeFailed("inflate: code length repeat overflow")
                }
                index += repeatCount
            default:
                throw TileError.decodeFailed("inflate: invalid code length symbol")
            }
        }
        let literalTable = try HuffmanTable(lengths: Array(lengths[0..<literalCount]))
        let distanceTable = try HuffmanTable(lengths: Array(lengths[literalCount...]))
        return (literalTable, distanceTable)
    }
}

// MARK: - BMP

public final class BMPDecoderFactory: ImageDecoderFactory, Sendable {
    public init() {}

    public func create(source: ImageSource, options: DecodeOptions) -> (any ImageDecoder)? {
        guard
            let header = try? source.peekHeader(count: 2),
            header.count == 2,
            header[header.startIndex] == 0x42,
            header[header.index(after: header.startIndex)] == 0x4D
        else { return nil }
        return BMPDecoder(source: source, options: options)
    }
}

/// Uncompressed 24-bit and 32-bit BI_RGB bitmaps, bottom-up and top-down.
public final class BMPDecoder: ImageDecoder, Sendable {
    private let source: ImageSource
    private let options: DecodeOptions

    init(source: ImageSource, options: DecodeOptions) {
        self.source = source
        self.options = options
    }

    public func decode() async throws -> DecodeResult {
        finalizeDecode(try Self.decodeBMP(try source.readData()), options: options)
    }

    static func decodeBMP(_ data: Data) throws -> BitmapImage {
        let bytes = [UInt8](data)
        guard bytes.count >= 34, bytes[0] == 0x42, bytes[1] == 0x4D else {
            throw TileError.decodeFailed("BMP: missing BM signature")
        }
        let dataOffset = ByteReader.le32(bytes, 10)
        let headerSize = ByteReader.le32(bytes, 14)
        guard headerSize >= 40 else {
            throw TileError.decodeFailed("BMP: unsupported DIB header size \(headerSize)")
        }
        let rawWidth = ByteReader.signedLe32(bytes, 18)
        let rawHeight = ByteReader.signedLe32(bytes, 22)
        let bitsPerPixel = ByteReader.le16(bytes, 28)
        let compression = ByteReader.le32(bytes, 30)
        guard compression == 0 else {
            throw TileError.decodeFailed("BMP: only BI_RGB (uncompressed) is supported")
        }
        guard bitsPerPixel == 24 || bitsPerPixel == 32 else {
            throw TileError.decodeFailed("BMP: unsupported bit depth \(bitsPerPixel)")
        }
        guard rawWidth > 0, rawHeight != 0, rawWidth <= maxDecodedPixels, rawHeight <= maxDecodedPixels else {
            throw TileError.decodeFailed("BMP: invalid dimensions \(rawWidth)x\(rawHeight)")
        }
        let width = rawWidth
        let height = abs(rawHeight)
        let topDown = rawHeight < 0
        let bytesPerPixel = bitsPerPixel / 8
        let rowSize = (width * bytesPerPixel + 3) & ~3
        guard dataOffset >= 0, rowSize <= Int.max / max(height, 1),
              dataOffset + rowSize * height <= bytes.count else {
            throw TileError.decodeFailed("BMP: truncated pixel data")
        }

        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        var hasAlpha = false
        for y in 0..<height {
            let sourceRow = topDown ? y : (height - 1 - y)
            let rowStart = dataOffset + sourceRow * rowSize
            let destinationRow = y * width * 4
            for x in 0..<width {
                let source = rowStart + x * bytesPerPixel
                let destination = destinationRow + x * 4
                rgba[destination] = bytes[source + 2]
                rgba[destination + 1] = bytes[source + 1]
                rgba[destination + 2] = bytes[source]
                if bytesPerPixel == 4 {
                    let alpha = bytes[source + 3]
                    rgba[destination + 3] = alpha
                    if alpha < 255 { hasAlpha = true }
                } else {
                    rgba[destination + 3] = 255
                }
            }
        }
        // Most writers leave the fourth byte of BI_RGB at 0: a picture with none anywhere is opaque, not invisible.
        if bytesPerPixel == 4, stride(from: 3, to: rgba.count, by: 4).allSatisfy({ rgba[$0] == 0 }) {
            for i in stride(from: 3, to: rgba.count, by: 4) { rgba[i] = 255 }
            hasAlpha = false
        }
        return BitmapFactory.premultipliedBitmap(width: width, height: height, rgba: rgba, hasAlpha: hasAlpha)
    }
}

// MARK: - PPM

public final class PPMDecoderFactory: ImageDecoderFactory, Sendable {
    public init() {}

    public func create(source: ImageSource, options: DecodeOptions) -> (any ImageDecoder)? {
        guard
            let header = try? source.peekHeader(count: 3),
            PureImageFormat.detect(header) == .ppm
        else { return nil }
        return PPMDecoder(source: source, options: options)
    }
}

/// Netpbm PPM: binary P6 and ASCII P3.
public final class PPMDecoder: ImageDecoder, Sendable {
    private let source: ImageSource
    private let options: DecodeOptions

    init(source: ImageSource, options: DecodeOptions) {
        self.source = source
        self.options = options
    }

    public func decode() async throws -> DecodeResult {
        finalizeDecode(try Self.decodePPM(try source.readData()), options: options)
    }

    static func decodePPM(_ data: Data) throws -> BitmapImage {
        var scanner = NetpbmScanner(bytes: [UInt8](data))
        guard let magic = scanner.nextToken() else {
            throw TileError.decodeFailed("PPM: empty input")
        }
        let binary: Bool
        switch String(decoding: magic, as: UTF8.self) {
        case "P6": binary = true
        case "P3": binary = false
        default: throw TileError.decodeFailed("PPM: unsupported magic (expected P3 or P6)")
        }
        let width = try scanner.nextInt()
        let height = try scanner.nextInt()
        let maxval = try scanner.nextInt()
        guard width > 0, height > 0, width <= maxDecodedPixels, height <= maxDecodedPixels,
              width * height <= maxDecodedPixels else {
            throw TileError.decodeFailed("PPM: invalid dimensions \(width)x\(height)")
        }
        guard maxval >= 1, maxval <= 255 else {
            throw TileError.decodeFailed("PPM: unsupported maxval \(maxval)")
        }
        if binary {
            try scanner.consumeSingleWhitespace()
        }

        let sampleCount = width * height * 3
        var samples = [UInt8](repeating: 0, count: sampleCount)
        if binary {
            guard scanner.position + sampleCount <= scanner.bytes.count else {
                throw TileError.decodeFailed("PPM: truncated raster")
            }
            samples.replaceSubrange(
                0..<sampleCount,
                with: scanner.bytes[scanner.position..<(scanner.position + sampleCount)]
            )
        } else {
            for index in 0..<sampleCount {
                samples[index] = UInt8(max(0, min(try scanner.nextInt(), maxval)))
            }
        }

        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for pixel in 0..<(width * height) {
            for channel in 0..<3 {
                let value = min(Int(samples[pixel * 3 + channel]), maxval)
                rgba[pixel * 4 + channel] = UInt8((value * 255 + maxval / 2) / maxval)
            }
            rgba[pixel * 4 + 3] = 255
        }
        return BitmapFactory.premultipliedBitmap(width: width, height: height, rgba: rgba, hasAlpha: false)
    }
}

struct NetpbmScanner {
    let bytes: [UInt8]
    var position = 0

    mutating func skipWhitespaceAndComments() {
        while position < bytes.count {
            let byte = bytes[position]
            if byte == 0x23 { // '#'
                while position < bytes.count, bytes[position] != 0x0A { position += 1 }
            } else if PureImageFormat.isWhitespace(byte) {
                position += 1
            } else {
                return
            }
        }
    }

    mutating func nextToken() -> [UInt8]? {
        skipWhitespaceAndComments()
        guard position < bytes.count else { return nil }
        let start = position
        while position < bytes.count,
              !PureImageFormat.isWhitespace(bytes[position]),
              bytes[position] != 0x23 {
            position += 1
        }
        return Array(bytes[start..<position])
    }

    mutating func nextInt() throws -> Int {
        guard let token = nextToken(),
              let value = Int(String(decoding: token, as: UTF8.self)) else {
            throw TileError.decodeFailed("PPM: malformed header")
        }
        return value
    }

    /// Consumes the single whitespace byte separating the P6 header from the
    /// binary raster.
    mutating func consumeSingleWhitespace() throws {
        guard position < bytes.count, PureImageFormat.isWhitespace(bytes[position]) else {
            throw TileError.decodeFailed("PPM: missing raster separator")
        }
        position += 1
    }
}

// MARK: - PNG

/// Only 8 bits a channel, not interlaced: other depths and Adam7 files fail here. (Apple and Android use the system's decoder.)
public final class PNGDecoderFactory: ImageDecoderFactory, Sendable {
    public init() {}

    public func create(source: ImageSource, options: DecodeOptions) -> (any ImageDecoder)? {
        guard
            let header = try? source.peekHeader(count: 8),
            PureImageFormat.detect(header) == .png
        else { return nil }
        return PNGDecoder(source: source, options: options)
    }
}

/// PNG decoder for 8-bit grayscale, RGB, indexed, grayscale+alpha and RGBA
/// images (non-interlaced), built on the pure-Swift inflate above.
public final class PNGDecoder: ImageDecoder, Sendable {
    private let source: ImageSource
    private let options: DecodeOptions

    init(source: ImageSource, options: DecodeOptions) {
        self.source = source
        self.options = options
    }

    public func decode() async throws -> DecodeResult {
        finalizeDecode(try Self.decodePNG(try source.readData()), options: options)
    }

    static func decodePNG(_ data: Data) throws -> BitmapImage {
        let bytes = [UInt8](data)
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard bytes.count >= signature.count + 12, Array(bytes[0..<8]) == signature else {
            throw TileError.decodeFailed("PNG: missing signature")
        }

        var width = 0
        var height = 0
        var bitDepth = 0
        var colorType = -1
        var interlace = 0
        var palette: [UInt8] = []
        var paletteAlpha: [UInt8] = []
        var transparentGray = -1
        var transparentRed = -1
        var transparentGreen = -1
        var transparentBlue = -1
        var idat: [UInt8] = []
        var seenIHDR = false
        var seenIEND = false

        var offset = signature.count
        while offset + 8 <= bytes.count, !seenIEND {
            let length = ByteReader.be32(bytes, offset)
            guard length >= 0, offset + 12 <= bytes.count, offset + 12 + length <= bytes.count else {
                throw TileError.decodeFailed("PNG: truncated chunk")
            }
            let type = String(decoding: bytes[(offset + 4)..<(offset + 8)], as: UTF8.self)
            let payloadStart = offset + 8
            let payloadEnd = payloadStart + length
            switch type {
            case "IHDR" where length == 13:
                width = ByteReader.be32(bytes, payloadStart)
                height = ByteReader.be32(bytes, payloadStart + 4)
                bitDepth = Int(bytes[payloadStart + 8])
                colorType = Int(bytes[payloadStart + 9])
                let compression = Int(bytes[payloadStart + 10])
                let filterMethod = Int(bytes[payloadStart + 11])
                interlace = Int(bytes[payloadStart + 12])
                guard compression == 0, filterMethod == 0 else {
                    throw TileError.decodeFailed("PNG: unsupported compression/filter method")
                }
                seenIHDR = true
            case "PLTE":
                palette = Array(bytes[payloadStart..<payloadEnd])
            case "tRNS":
                switch colorType {
                case 0 where length == 2:
                    transparentGray = Int(bytes[payloadStart + 1])
                case 2 where length == 6:
                    transparentRed = Int(bytes[payloadStart + 1])
                    transparentGreen = Int(bytes[payloadStart + 3])
                    transparentBlue = Int(bytes[payloadStart + 5])
                case 3:
                    paletteAlpha = Array(bytes[payloadStart..<payloadEnd])
                default:
                    break
                }
            case "IDAT":
                idat.append(contentsOf: bytes[payloadStart..<payloadEnd])
            case "IEND":
                seenIEND = true
            default:
                break
            }
            offset = payloadEnd + 4 // skip CRC
        }

        guard seenIHDR else { throw TileError.decodeFailed("PNG: missing IHDR") }
        guard width > 0, height > 0, width <= maxDecodedPixels, height <= maxDecodedPixels,
              width * height <= maxDecodedPixels else {
            throw TileError.decodeFailed("PNG: invalid dimensions \(width)x\(height)")
        }
        guard bitDepth == 8 else {
            throw TileError.decodeFailed("PNG: unsupported bit depth \(bitDepth)")
        }
        let channels: Int
        switch colorType {
        case 0: channels = 1
        case 2: channels = 3
        case 3: channels = 1
        case 4: channels = 2
        case 6: channels = 4
        default: throw TileError.decodeFailed("PNG: unsupported color type \(colorType)")
        }
        if colorType == 3 {
            guard !palette.isEmpty, palette.count % 3 == 0 else {
                throw TileError.decodeFailed("PNG: missing or invalid PLTE chunk")
            }
        }
        guard interlace == 0 else {
            throw TileError.decodeFailed("PNG: interlaced images are not supported")
        }
        guard !idat.isEmpty else { throw TileError.decodeFailed("PNG: missing IDAT data") }

        let stride = width * channels
        let expected = height * (stride + 1)
        var raw = try Inflate.inflateZlib(idat, limit: expected)
        guard raw.count >= expected else {
            throw TileError.decodeFailed("PNG: truncated image data")
        }
        try Self.unfilter(&raw, width: width, height: height, stride: stride, channels: channels)

        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        var hasAlpha = false
        for y in 0..<height {
            let rowStart = y * (stride + 1) + 1
            for x in 0..<width {
                let source = rowStart + x * channels
                let destination = (y * width + x) * 4
                var red = 0
                var green = 0
                var blue = 0
                var alpha = 255
                switch colorType {
                case 0:
                    let value = Int(raw[source])
                    red = value
                    green = value
                    blue = value
                    if transparentGray == value {
                        alpha = 0
                        hasAlpha = true
                    }
                case 2:
                    red = Int(raw[source])
                    green = Int(raw[source + 1])
                    blue = Int(raw[source + 2])
                    if transparentRed == red, transparentGreen == green, transparentBlue == blue {
                        alpha = 0
                        hasAlpha = true
                    }
                case 3:
                    let index = Int(raw[source])
                    guard index * 3 + 2 < palette.count else {
                        throw TileError.decodeFailed("PNG: palette index out of range")
                    }
                    red = Int(palette[index * 3])
                    green = Int(palette[index * 3 + 1])
                    blue = Int(palette[index * 3 + 2])
                    alpha = index < paletteAlpha.count ? Int(paletteAlpha[index]) : 255
                    if alpha < 255 { hasAlpha = true }
                case 4:
                    let value = Int(raw[source])
                    red = value
                    green = value
                    blue = value
                    alpha = Int(raw[source + 1])
                    hasAlpha = true
                case 6:
                    red = Int(raw[source])
                    green = Int(raw[source + 1])
                    blue = Int(raw[source + 2])
                    alpha = Int(raw[source + 3])
                    hasAlpha = true
                default:
                    break
                }
                rgba[destination] = UInt8(red)
                rgba[destination + 1] = UInt8(green)
                rgba[destination + 2] = UInt8(blue)
                rgba[destination + 3] = UInt8(alpha)
            }
        }
        return BitmapFactory.premultipliedBitmap(width: width, height: height, rgba: rgba, hasAlpha: hasAlpha)
    }

    /// Reverses scanline filters None/Sub/Up/Average/Paeth in place.
    private static func unfilter(
        _ raw: inout [UInt8],
        width: Int,
        height: Int,
        stride: Int,
        channels: Int
    ) throws {
        for y in 0..<height {
            let filter = raw[y * (stride + 1)]
            let rowStart = y * (stride + 1) + 1
            for x in 0..<stride {
                let rawValue = Int(raw[rowStart + x])
                let left = x >= channels ? Int(raw[rowStart + x - channels]) : 0
                let up = y > 0 ? Int(raw[rowStart - (stride + 1) + x]) : 0
                let upLeft = (x >= channels && y > 0) ? Int(raw[rowStart - (stride + 1) + x - channels]) : 0
                let predicted: Int
                switch filter {
                case 0:
                    predicted = 0
                case 1:
                    predicted = left
                case 2:
                    predicted = up
                case 3:
                    predicted = (left + up) / 2
                case 4:
                    predicted = Self.paethPredictor(left, up, upLeft)
                default:
                    throw TileError.decodeFailed("PNG: unknown scanline filter \(filter)")
                }
                raw[rowStart + x] = UInt8((rawValue + predicted) & 0xFF)
            }
        }
    }

    /// The Paeth predictor from the PNG specification.
    private static func paethPredictor(_ a: Int, _ b: Int, _ c: Int) -> Int {
        let p = a + b - c
        let pa = abs(p - a)
        let pb = abs(p - b)
        let pc = abs(p - c)
        if pa <= pb && pa <= pc { return a }
        if pb <= pc { return b }
        return c
    }
}

// MARK: - GIF

public final class GIFDecoderFactory: ImageDecoderFactory, Sendable {
    public init() {}

    public func create(source: ImageSource, options: DecodeOptions) -> (any ImageDecoder)? {
        guard
            let header = try? source.peekHeader(count: 6),
            PureImageFormat.detect(header) == .gif
        else { return nil }
        return GIFDecoder(source: source, options: options)
    }
}

/// GIF87a/GIF89a decoder: global/local color tables, LZW, Graphic Control
/// Extensions (transparency, delays, disposal methods), interlacing and the
/// NETSCAPE2.0 loop extension. One frame decodes to a `BitmapImage`, several
/// frames to an `AnimatedTileImage`.
public final class GIFDecoder: ImageDecoder, Sendable {
    private let source: ImageSource
    private let options: DecodeOptions

    init(source: ImageSource, options: DecodeOptions) {
        self.source = source
        self.options = options
    }

    public func decode() async throws -> DecodeResult {
        let options = self.options
        // Each frame gets the size it is shown in as soon as it is made, so that a long animation never is in memory at full size.
        let parsed = try Self.decodeGIF(try source.readData()) { frame in
            guard let (width, height) = Self.shownSize(width: frame.width, height: frame.height, options: options) else { return frame }
            return BitmapResampler.resample(frame, targetSize: ImageSize(width: .pixels(width), height: .pixels(height)),
                                            scale: .fit, precision: .exact).0
        }
        if parsed.frames.count == 1 {
            return finalizeDecode(parsed.frames[0].image, options: options)
        }

        let shown = Self.shownSize(width: parsed.width, height: parsed.height, options: options)
        let isSampled = shown.map { $0.width < parsed.width || $0.height < parsed.height } ?? false
        return DecodeResult(
            image: AnimatedTileImage(frames: parsed.frames, loopCount: parsed.loopCount),
            isSampled: isSampled
        )
    }

    /// The size an animation's frames are made in; nil when that is the file's own.
    private static func shownSize(width: Int, height: Int, options: DecodeOptions) -> (width: Int, height: Int)? {
        guard let target = BitmapResampler.resolvedSize(for: options.size, sourceWidth: width, sourceHeight: height,
                                                        scale: options.scale, precision: options.precision),
              let outWidth = target.width.pixelValue, let outHeight = target.height.pixelValue,
              outWidth != width || outHeight != height,
              options.precision == .exact || (outWidth <= width && outHeight <= height) else { return nil }
        return (outWidth, outHeight)
    }

    struct ParsedGIF {
        var frames: [AnimatedFrame]
        var loopCount: Int
        var width: Int
        var height: Int
    }

    /// `prepare` gets each frame, once there is a second one. Frames that would take the animation past `maxDecodedPixels` are left out.
    static func decodeGIF(_ data: Data, prepare: (BitmapImage) -> BitmapImage = { $0 }) throws -> ParsedGIF {
        let bytes = [UInt8](data)
        guard bytes.count >= 13 else {
            throw TileError.decodeFailed("GIF: truncated header")
        }
        let header = String(decoding: bytes[0..<6], as: UTF8.self)
        guard header == "GIF87a" || header == "GIF89a" else {
            throw TileError.decodeFailed("GIF: unsupported signature \(header)")
        }
        let canvasWidth = ByteReader.le16(bytes, 6)
        let canvasHeight = ByteReader.le16(bytes, 8)
        let screenPacked = bytes[10]
        guard canvasWidth > 0, canvasHeight > 0,
              canvasWidth <= maxDecodedPixels, canvasHeight <= maxDecodedPixels,
              canvasWidth * canvasHeight <= maxDecodedPixels else {
            throw TileError.decodeFailed("GIF: invalid canvas size \(canvasWidth)x\(canvasHeight)")
        }

        var position = 13
        var globalTable: [UInt8] = []
        if screenPacked & 0x80 != 0 {
            let entryCount = colorTableEntryCount(screenPacked)
            guard position + entryCount * 3 <= bytes.count else {
                throw TileError.decodeFailed("GIF: truncated global color table")
            }
            globalTable = Array(bytes[position..<(position + entryCount * 3)])
            position += entryCount * 3
        }

        var canvas = [UInt8](repeating: 0, count: canvasWidth * canvasHeight * 4)
        var frames: [AnimatedFrame] = []
        var loopCount = 1          // once, unless the NETSCAPE extension says otherwise
        var pendingDisposal = 0
        var pendingDelay = 0.0
        var pendingTransparentIndex = -1
        var finished = false

        func readByte() throws -> Int {
            guard position < bytes.count else {
                throw TileError.decodeFailed("GIF: unexpected end of stream")
            }
            let value = Int(bytes[position])
            position += 1
            return value
        }
        func read16() throws -> Int {
            let low = try readByte()
            let high = try readByte()
            return low | (high << 8)
        }
        func skipSubBlocks() throws {
            while true {
                let size = try readByte()
                if size == 0 { return }
                guard position + size <= bytes.count else {
                    throw TileError.decodeFailed("GIF: truncated sub-block")
                }
                position += size
            }
        }

        do {
        while !finished {
            let block = try readByte()
            switch block {
            case 0x3B: // trailer
                finished = true

            case 0x00: // stray block terminator; be lenient
                break

            case 0x21: // extension
                let label = try readByte()
                if label == 0xF9 { // graphic control extension
                    let size = try readByte()
                    guard size >= 4, position + size <= bytes.count else {
                        throw TileError.decodeFailed("GIF: truncated graphic control extension")
                    }
                    let packed = bytes[position]
                    pendingDisposal = (Int(packed) >> 2) & 0x07
                    pendingTransparentIndex = (packed & 0x01 != 0) ? Int(bytes[position + 3]) : -1
                    pendingDelay = Double(ByteReader.le16(bytes, position + 1)) * 0.01
                    position += size
                    try skipSubBlocks()
                } else if label == 0xFF { // application extension
                    let size = try readByte()
                    guard size >= 1, position + size <= bytes.count else {
                        throw TileError.decodeFailed("GIF: truncated application extension")
                    }
                    let identifier = String(decoding: bytes[position..<min(position + size, position + 11)], as: UTF8.self)
                    position += size
                    if identifier == "NETSCAPE2.0" {
                        // Loop count lives in the following 3-byte sub-block.
                        let dataSize = try readByte()
                        guard dataSize >= 3, position + dataSize <= bytes.count else {
                            throw TileError.decodeFailed("GIF: truncated NETSCAPE extension")
                        }
                        if bytes[position] == 0x01 {
                            loopCount = ByteReader.le16(bytes, position + 1)
                        }
                        position += dataSize
                    }
                    try skipSubBlocks()
                } else {
                    try skipSubBlocks()
                }

            case 0x2C: // image descriptor
                try Task.checkCancellation()
                if frames.count == 1 { frames[0] = AnimatedFrame(image: prepare(frames[0].image), duration: frames[0].duration) }
                if let last = frames.last, (frames.count + 1) * last.image.width * last.image.height > maxDecodedPixels {
                    finished = true             // no room for more: it plays what there is
                    continue
                }
                let frameLeft = try read16()
                let frameTop = try read16()
                let frameWidth = try read16()
                let frameHeight = try read16()
                let descriptorPacked = try readByte()
                guard frameWidth > 0, frameHeight > 0,
                      frameWidth <= maxDecodedPixels, frameHeight <= maxDecodedPixels,
                      frameWidth * frameHeight <= maxDecodedPixels else {
                    throw TileError.decodeFailed("GIF: invalid frame size \(frameWidth)x\(frameHeight)")
                }

                var colorTable = globalTable
                if descriptorPacked & 0x80 != 0 {
                    let entryCount = colorTableEntryCount(UInt8(descriptorPacked))
                    guard position + entryCount * 3 <= bytes.count else {
                        throw TileError.decodeFailed("GIF: truncated local color table")
                    }
                    colorTable = Array(bytes[position..<(position + entryCount * 3)])
                    position += entryCount * 3
                }
                guard !colorTable.isEmpty, colorTable.count % 3 == 0 else {
                    throw TileError.decodeFailed("GIF: frame has no usable color table")
                }

                let interlaced = descriptorPacked & 0x40 != 0
                let minCodeSize = try readByte()
                var lzwData: [UInt8] = []
                while true {
                    let size = try readByte()
                    if size == 0 { break }
                    guard position + size <= bytes.count else {
                        throw TileError.decodeFailed("GIF: truncated LZW data")
                    }
                    lzwData.append(contentsOf: bytes[position..<(position + size)])
                    position += size
                }
                var indices = try lzwDecode(minCodeSize, lzwData, frameWidth * frameHeight)
                if interlaced {
                    indices = deinterlace(indices, width: frameWidth, height: frameHeight)
                }

                // Disposal 3 restores the canvas to its state before this frame.
                let savedCanvas = pendingDisposal == 3 ? canvas : []

                for y in 0..<frameHeight {
                    let canvasY = frameTop + y
                    guard canvasY >= 0, canvasY < canvasHeight else { continue }
                    for x in 0..<frameWidth {
                        let canvasX = frameLeft + x
                        guard canvasX >= 0, canvasX < canvasWidth else { continue }
                        let index = Int(indices[y * frameWidth + x])
                        if index == pendingTransparentIndex { continue }
                        guard index * 3 + 2 < colorTable.count else { continue }
                        let destination = (canvasY * canvasWidth + canvasX) * 4
                        canvas[destination] = colorTable[index * 3]
                        canvas[destination + 1] = colorTable[index * 3 + 1]
                        canvas[destination + 2] = colorTable[index * 3 + 2]
                        canvas[destination + 3] = 255
                    }
                }

                var frameHasAlpha = false
                var alphaIndex = 3
                while alphaIndex < canvas.count {
                    if canvas[alphaIndex] == 0 {
                        frameHasAlpha = true
                        break
                    }
                    alphaIndex += 4
                }

                let whole = BitmapFactory.premultipliedBitmap(width: canvasWidth, height: canvasHeight, rgba: canvas, hasAlpha: frameHasAlpha)
                frames.append(AnimatedFrame(
                    image: frames.isEmpty ? whole : prepare(whole),
                    duration: clampedFrameDelay(pendingDelay)
                ))

                switch pendingDisposal {
                case 2: // restore to background: clear the frame rectangle
                    for y in 0..<frameHeight {
                        let canvasY = frameTop + y
                        guard canvasY >= 0, canvasY < canvasHeight else { continue }
                        for x in 0..<frameWidth {
                            let canvasX = frameLeft + x
                            guard canvasX >= 0, canvasX < canvasWidth else { continue }
                            let destination = (canvasY * canvasWidth + canvasX) * 4
                            canvas[destination] = 0
                            canvas[destination + 1] = 0
                            canvas[destination + 2] = 0
                            canvas[destination + 3] = 0
                        }
                    }
                case 3: // restore to previous
                    canvas = savedCanvas
                default:
                    break
                }
                pendingDisposal = 0
                pendingDelay = 0
                pendingTransparentIndex = -1

            default:
                throw TileError.decodeFailed("GIF: unknown block 0x\(String(block, radix: 16))")
            }
        }
        } catch let cancelled as CancellationError {
            throw cancelled
        } catch {
            if frames.isEmpty { throw error }          // cut off: the frames before are good
        }

        guard !frames.isEmpty else {
            throw TileError.decodeFailed("GIF: no frames decoded")
        }
        return ParsedGIF(frames: frames, loopCount: loopCount, width: canvasWidth, height: canvasHeight)
    }

    /// Color table entry count from a packed field: `2^(n + 1)`.
    private static func colorTableEntryCount(_ packed: UInt8) -> Int {
        2 << Int(packed & 0x07)
    }

    /// Reorders interlaced scanline rows into final display order.
    private static func deinterlace(_ indices: [UInt8], width: Int, height: Int) -> [UInt8] {
        var result = indices
        var sourceRow = 0
        for (start, step) in [(0, 8), (4, 8), (2, 4), (1, 2)] {
            var y = start
            while y < height {
                result.replaceSubrange(
                    y * width..<((y + 1) * width),
                    with: indices[sourceRow * width..<((sourceRow + 1) * width)]
                )
                sourceRow += 1
                y += step
            }
        }
        return result
    }

    /// GIF LZW decompression (variable-width codes, clear/EOI handling,
    /// KwKwK case) producing exactly `expected` color indices.
    static func lzwDecode(_ minCodeSize: Int, _ packed: [UInt8], _ expected: Int) throws -> [UInt8] {
        guard minCodeSize >= 2, minCodeSize <= 8 else {
            throw TileError.decodeFailed("GIF: invalid LZW minimum code size \(minCodeSize)")
        }
        let clearCode = 1 << minCodeSize
        let endCode = clearCode + 1
        var prefix = [Int](repeating: 0, count: 4096)
        var suffix = [UInt8](repeating: 0, count: 4096)
        for i in 0..<clearCode {
            suffix[i] = UInt8(i)
        }
        var output = [UInt8]()
        output.reserveCapacity(expected)
        var codeSize = minCodeSize + 1
        var nextCode = endCode + 1
        var previous = -1
        var accumulator = 0, held = 0, next = 0
        // One for every code: the longest chain is the table's size, and one more for the code still being defined.
        var chain = [UInt8](repeating: 0, count: 4097)

        func readCode() -> Int? {
            while held < codeSize {
                guard next < packed.count else { return nil }
                accumulator |= Int(packed[next]) << held
                held += 8
                next += 1
            }
            let code = accumulator & ((1 << codeSize) - 1)
            accumulator >>= codeSize
            held -= codeSize
            return code
        }

        while true {
            guard let code = readCode() else { break } // missing EOI: accept what we have
            if code == clearCode {
                codeSize = minCodeSize + 1
                nextCode = endCode + 1
                previous = -1
                continue
            }
            if code == endCode { break }
            guard code <= nextCode, code < 4096, code != nextCode || previous >= 0 else {
                throw TileError.decodeFailed("GIF: invalid LZW code \(code)")
            }

            // KwKwK: the code refers to the entry being defined right now, the previous one and its first character again.
            var length = code == nextCode ? 1 : 0
            var walk = code == nextCode ? previous : code
            while true {
                chain[length] = suffix[walk]
                length += 1
                if walk < clearCode { break }
                walk = prefix[walk]
            }
            let firstCharacter = chain[length - 1]
            if code == nextCode { chain[0] = firstCharacter }
            for index in stride(from: length - 1, through: 0, by: -1) {
                output.append(chain[index])
            }
            // Stop here, not at the end of the data: it may stand for far more than the frame holds.
            if output.count > expected { break }

            if previous >= 0, nextCode < 4096 {
                prefix[nextCode] = previous
                suffix[nextCode] = firstCharacter
                nextCode += 1
                if nextCode == (1 << codeSize), codeSize < 12 {
                    codeSize += 1
                }
            }
            previous = code
        }

        // Many old GIFs are a few pixels short or long; browsers and Android show what is there.
        if output.count < expected { output += [UInt8](repeating: 0, count: expected - output.count) }
        return output.count == expected ? output : Array(output.prefix(expected))
    }
}
