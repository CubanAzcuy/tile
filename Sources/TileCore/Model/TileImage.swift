#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif

#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Pixel layout of a CPU-side bitmap.
public enum PixelFormat: String, Sendable, Hashable, CaseIterable {
    /// 4 bytes per pixel, premultiplied alpha, RGBA component order.
    case rgba8Premultiplied
    /// 4 bytes per pixel, straight (non-premultiplied) alpha, RGBA order.
    case rgba8Straight
    /// 8 bytes per pixel, half-float (Float16) RGBA, straight alpha.
    case rgba16Float

    /// Bytes consumed by a single pixel in this format.
    public var bytesPerPixel: Int {
        switch self {
        case .rgba8Premultiplied, .rgba8Straight: return 4
        case .rgba16Float: return 8
        }
    }
}

/// Color space tag attached to decoded bitmaps.
public enum ColorSpaceTag: String, Sendable, Hashable, CaseIterable {
    case sRGB
    case displayP3
    case extendedSRGB
}

/// The base abstraction for anything the pipeline can draw or cache: a
/// single bitmap, an animated sequence, or a platform-native image.
public protocol TileImage: AnyObject, Sendable {
    /// Width in pixels.
    var width: Int { get }
    /// Height in pixels.
    var height: Int { get }
    /// Approximate memory footprint in bytes, used for cache accounting.
    var byteCount: Int { get }
    /// Whether the image can be shared across requests without copying
    /// (i.e. it is safe to hand the same instance to multiple consumers).
    var isShareable: Bool { get }
    /// Pixel density (scale factor) the image was produced for.
    var density: Double { get }
    /// Whether the image contains an alpha channel.
    var hasAlpha: Bool { get }
    /// The pixels in memory, which transformations need. `nil` when the image has none to give.
    func toBitmapImage() -> BitmapImage?
}

public extension TileImage {
    func toBitmapImage() -> BitmapImage? { self as? BitmapImage }
}

/// A CPU-backed RGBA bitmap owned by `Tile`.
public final class BitmapImage: TileImage, @unchecked Sendable {
    public let width: Int
    public let height: Int
    public let bytesPerRow: Int
    public let format: PixelFormat
    public let colorSpace: ColorSpaceTag
    public let density: Double
    public let hasAlpha: Bool
    /// Contiguous pixel bytes, `bytesPerRow * height` at minimum.
    public let pixels: Data

    #if canImport(CoreGraphics)
    private let cgLock = PlatformLock()
    private var cachedCGImage: CGImage?
    #endif

    /// What the UI made of this picture to draw it with. Kept here, so a cached picture is converted and uploaded once,
    /// and goes when the picture goes.
    private let drawableLock = PlatformLock()
    private var keptDrawable: AnyObject?
    package func drawable<T: AnyObject>(_ make: () -> T?) -> T? {
        if let kept = drawableLock.withLock({ keptDrawable }) as? T { return kept }
        guard let made = make() else { return nil }
        return drawableLock.withLock {
            if let kept = keptDrawable as? T { return kept }        // made at the same time on another thread
            keptDrawable = made
            return made
        }
    }

    /// Designated initializer.
    ///
    /// - Parameters:
    ///   - pixels: Exactly `bytesPerRow * height` bytes (or more; trailing
    ///     bytes are ignored but accounted for).
    ///   - bytesPerRow: Must be at least `width * format.bytesPerPixel`.
    public init(
        width: Int,
        height: Int,
        bytesPerRow: Int? = nil,
        format: PixelFormat = .rgba8Premultiplied,
        colorSpace: ColorSpaceTag = .sRGB,
        density: Double = 1,
        hasAlpha: Bool = true,
        pixels: Data
    ) {
        let bpp = format.bytesPerPixel
        let rowBytes = bytesPerRow ?? width * bpp
        precondition(width > 0 && height > 0, "BitmapImage dimensions must be positive")
        precondition(rowBytes >= width * bpp, "bytesPerRow too small for format")
        precondition(pixels.count >= rowBytes * height, "pixel buffer too small")
        self.width = width
        self.height = height
        self.bytesPerRow = rowBytes
        self.format = format
        self.colorSpace = colorSpace
        self.density = density
        self.hasAlpha = hasAlpha
        self.pixels = pixels
    }

    /// Creates a zero-filled (fully transparent, if alpha) bitmap.
    public convenience init(
        width: Int,
        height: Int,
        format: PixelFormat = .rgba8Premultiplied,
        colorSpace: ColorSpaceTag = .sRGB,
        density: Double = 1,
        hasAlpha: Bool = true
    ) {
        let bytesPerRow = width * format.bytesPerPixel
        self.init(
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            format: format,
            colorSpace: colorSpace,
            density: density,
            hasAlpha: hasAlpha,
            pixels: Data(count: bytesPerRow * height)
        )
    }

    public var byteCount: Int { pixels.count }

    /// Bitmap images are safe to share across requests.
    public var isShareable: Bool { true }

    #if canImport(CoreGraphics)
    /// Builds a `BitmapImage` by drawing `cgImage` into an RGBA8
    /// premultiplied buffer. Pixels are copied once.
    public convenience init(cgImage: CGImage, density: Double = 1) {
        let width = cgImage.width
        let height = cgImage.height
        let bytesPerRow = width * 4
        var pixels = Data(count: bytesPerRow * height)
        // A wide-gamut source keeps its colours.
        let isP3 = cgImage.colorSpace?.name == CGColorSpace.displayP3
        let drawn: Bool = pixels.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Bool in
            guard let base = raw.baseAddress else { return false }
            guard
                let space = CGColorSpace(name: isP3 ? CGColorSpace.displayP3 : CGColorSpace.sRGB),
                let context = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )
            else { return false }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        precondition(drawn, "BitmapImage(cgImage:) failed to draw CGImage")
        let alphaInfo = cgImage.alphaInfo
        let hasAlpha = !(alphaInfo == .none || alphaInfo == .noneSkipFirst || alphaInfo == .noneSkipLast)
        self.init(
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            format: .rgba8Premultiplied,
            colorSpace: isP3 ? .displayP3 : .sRGB,
            density: density,
            hasAlpha: hasAlpha,
            pixels: pixels
        )
    }

    /// Returns a cached `CGImage` bridge, creating it on first use. Returns
    /// `nil` if the pixel format cannot be represented by CoreGraphics.
    public func makeCGImage() -> CGImage? {
        if let cached = cgLock.withLock({ cachedCGImage }) { return cached }
        guard let created = BitmapImage.createCGImage(
            pixels: pixels,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            format: format,
            hasAlpha: hasAlpha,
            colorSpace: colorSpace
        ) else { return nil }
        cgLock.withLock { cachedCGImage = created }
        return created
    }

    private static func createCGImage(
        pixels: Data,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        format: PixelFormat,
        hasAlpha: Bool,
        colorSpace: ColorSpaceTag
    ) -> CGImage? {
        guard let space = CGColorSpace(name: colorSpace == .displayP3 ? CGColorSpace.displayP3 : CGColorSpace.sRGB) else { return nil }

        var effectivePixels = pixels
        var alphaInfo = CGImageAlphaInfo.premultipliedLast
        var extraInfo: UInt32 = 0

        switch format {
        case .rgba8Premultiplied:
            alphaInfo = hasAlpha ? .premultipliedLast : .noneSkipLast
        case .rgba8Straight:
            guard hasAlpha else {
                alphaInfo = .noneSkipLast
                break
            }
            // CoreGraphics cannot represent straight-alpha 8-bit images;
            // premultiply a copy on demand.
            effectivePixels = BitmapImage.premultipliedCopy(pixels, width: width, height: height, bytesPerRow: bytesPerRow)
        case .rgba16Float:
            alphaInfo = hasAlpha ? .last : .noneSkipLast          // straight, and halves as the processor writes them
            extraInfo = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        }

        guard let provider = CGDataProvider(data: effectivePixels as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: format == .rgba16Float ? 16 : 8,
            bitsPerPixel: format.bytesPerPixel * 8,
            bytesPerRow: bytesPerRow,
            space: space,
            bitmapInfo: CGBitmapInfo(rawValue: alphaInfo.rawValue | extraInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    private static func premultipliedCopy(_ pixels: Data, width: Int, height: Int, bytesPerRow: Int) -> Data {
        var result = pixels
        result.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            for y in 0..<height {
                for x in 0..<width {
                    let offset = y * bytesPerRow + x * 4
                    let alpha = Int(bytes[offset + 3])
                    guard alpha != 255 else { continue }
                    for channel in 0..<3 { bytes[offset + channel] = UInt8((Int(bytes[offset + channel]) * alpha + 127) / 255) }
                }
            }
        }
        return result
    }
    #endif
}

/// One frame of an animated image.
public struct AnimatedFrame: Sendable {
    public let image: BitmapImage
    /// Frame display duration in seconds.
    public let duration: TimeInterval

    public init(image: BitmapImage, duration: TimeInterval) {
        self.image = image
        self.duration = duration
    }
}

/// An animated image (GIF, APNG, HEICS, ...) backed by decoded frames.
public final class AnimatedTileImage: TileImage, @unchecked Sendable {
    public let frames: [AnimatedFrame]
    /// `0` means loop forever.
    public let loopCount: Int

    /// Total playback duration of one loop, in seconds.
    public var totalDuration: TimeInterval {
        frames.reduce(0) { $0 + $1.duration }
    }

    public var width: Int { frames.first?.image.width ?? 0 }
    public var height: Int { frames.first?.image.height ?? 0 }
    public var byteCount: Int { frames.reduce(0) { $0 + $1.image.byteCount } }
    public var density: Double { frames.first?.image.density ?? 1 }
    public var hasAlpha: Bool { frames.first?.image.hasAlpha ?? false }
    public var isShareable: Bool { true }

    /// - Precondition: `frames` is not empty.
    public init(frames: [AnimatedFrame], loopCount: Int = 0) {
        precondition(!frames.isEmpty, "AnimatedTileImage requires at least one frame")
        self.frames = frames
        self.loopCount = loopCount
    }

    /// Returns the index of the frame shown at `time` seconds into playback. Always wraps: `loopCount` is not applied.
    public func frameIndex(at time: TimeInterval) -> Int {
        guard frames.count > 1 else { return 0 }
        let total = totalDuration
        guard total > 0 else { return 0 }
        var t = time.truncatingRemainder(dividingBy: total)
        if t < 0 { t += total }
        var elapsed: TimeInterval = 0
        for (index, frame) in frames.enumerated() {
            elapsed += frame.duration
            if t < elapsed { return index }
        }
        return frames.count - 1
    }
}
