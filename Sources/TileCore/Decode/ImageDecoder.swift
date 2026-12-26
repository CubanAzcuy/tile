#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif

/// Options controlling how a decoder produces its output bitmap.
public struct DecodeOptions: Sendable {
    /// The request being loaded: its headers, cache policies and keys. `nil` outside a load.
    public var request: ImageRequest?
    /// Requested output size; `.original` decodes at the intrinsic size.
    public var size: ImageSize
    /// How the source is fitted into `size` when both axes are constrained.
    public var scale: Scale
    /// How strictly `size` is honored.
    public var precision: Precision
    /// Whether platform hardware bitmaps are allowed. Pure-Swift decoders
    /// always produce CPU bitmaps; this is a hint for platform decoders.
    public var allowHardware: Bool

    public init(
        size: ImageSize = .original,
        scale: Scale = .fit,
        precision: Precision = .automatic,
        allowHardware: Bool = true,
        request: ImageRequest? = nil
    ) {
        self.request = request
        self.size = size
        self.scale = scale
        self.precision = precision
        self.allowHardware = allowHardware
    }
}

/// Two options are equal when they produce the same picture; the request they came from does not count.
extension DecodeOptions: Hashable {
    public static func == (lhs: DecodeOptions, rhs: DecodeOptions) -> Bool {
        lhs.size == rhs.size && lhs.scale == rhs.scale && lhs.precision == rhs.precision && lhs.allowHardware == rhs.allowHardware
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(size)
        hasher.combine(scale)
        hasher.combine(precision)
        hasher.combine(allowHardware)
    }
}

/// The outcome of a successful decode.
public struct DecodeResult: Sendable {
    public let image: any TileImage
    /// `true` when the produced image is smaller than the source's intrinsic
    /// size, i.e. it was downsampled during decode.
    public let isSampled: Bool

    public init(image: any TileImage, isSampled: Bool) {
        self.image = image
        self.isSampled = isSampled
    }
}

/// Produces decoders for the sources it recognizes. Registries try factories
/// in order until one returns a decoder.
public protocol ImageDecoderFactory: Sendable {
    /// Returns `nil` when this factory does not handle `source`.
    func create(source: ImageSource, options: DecodeOptions) -> (any ImageDecoder)?
}

/// A single decode pass over one source.
public protocol ImageDecoder: Sendable {
    func decode() async throws -> DecodeResult
}

/// Shared tail of the built-in decoders: applies the requested size
/// constraint (if any) to a freshly decoded bitmap.
func finalizeDecode(_ bitmap: BitmapImage, options: DecodeOptions) -> DecodeResult {
    let (image, isSampled) = BitmapResampler.resample(
        bitmap,
        targetSize: options.size,
        scale: options.scale,
        precision: options.precision
    )
    return DecodeResult(image: image, isSampled: isSampled)
}

/// Animated frame delays below 20 ms are almost always intended as "as fast
/// as possible"; 100 ms is the conventional minimum for readable playback.
func clampedFrameDelay(_ seconds: TimeInterval) -> TimeInterval {
    seconds < 0.02 ? 0.1 : seconds
}

/// Pure-Swift bilinear RGBA8 resampling shared by all decoders and the
/// built-in transformations. Deterministic on every platform.
public enum BitmapResampler {

    /// Resolves `targetSize` against the source dimensions. Returns `nil` when
    /// no resampling is requested (`targetSize` is `.original`/undefined).
    public static func resolvedSize(
        for targetSize: ImageSize,
        sourceWidth: Int,
        sourceHeight: Int,
        scale: Scale,
        precision: Precision
    ) -> ImageSize? {
        guard sourceWidth > 0, sourceHeight > 0 else { return nil }
        if targetSize.isOriginal { return nil }

        let requestedWidth = targetSize.width.pixelValue
        let requestedHeight = targetSize.height.pixelValue
        switch (requestedWidth, requestedHeight) {
        case (nil, nil):
            return nil
        case (let width?, nil):
            let height = Int((Double(width) * Double(sourceHeight) / Double(sourceWidth)).rounded())
            return ImageSize(width: .pixels(max(1, width)), height: .pixels(max(1, height)))
        case (nil, let height?):
            let width = Int((Double(height) * Double(sourceWidth) / Double(sourceHeight)).rounded())
            return ImageSize(width: .pixels(max(1, width)), height: .pixels(max(1, height)))
        case (let width?, let height?):
            if precision == .exact {
                return ImageSize(width: .pixels(max(1, width)), height: .pixels(max(1, height)))
            }
            let widthRatio = Double(width) / Double(sourceWidth)
            let heightRatio = Double(height) / Double(sourceHeight)
            let factor = scale == .fill ? max(widthRatio, heightRatio) : min(widthRatio, heightRatio)
            let outWidth = max(1, Int((Double(sourceWidth) * factor).rounded()))
            let outHeight = max(1, Int((Double(sourceHeight) * factor).rounded()))
            return ImageSize(width: .pixels(outWidth), height: .pixels(outHeight))
        }
    }

    /// Resamples `image` to `targetSize` when it constrains dimensions;
    /// otherwise returns the image unchanged with `isSampled == false`.
    public static func resample(
        _ image: BitmapImage,
        targetSize: ImageSize,
        scale: Scale,
        precision: Precision
    ) -> (BitmapImage, isSampled: Bool) {
        guard image.format.bytesPerPixel == 4 else { return (image, false) }
        guard
            let target = resolvedSize(
                for: targetSize,
                sourceWidth: image.width,
                sourceHeight: image.height,
                scale: scale,
                precision: precision
            ),
            let outWidth = target.width.pixelValue,
            let outHeight = target.height.pixelValue
        else { return (image, false) }
        guard outWidth != image.width || outHeight != image.height else { return (image, false) }
        // A small picture stays small unless its exact size is asked for: the screen scales it as it draws (Coil, inexact).
        guard precision == .exact || (outWidth <= image.width && outHeight <= image.height) else { return (image, false) }
        // Bilinear reads four pixels: from half as large or less it would skip most, so the picture is halved first.
        var source = image
        while source.width >= outWidth * 2 && source.height >= outHeight * 2 && outWidth > 0 && outHeight > 0 { source = halved(source) }
        let resized = source.width == outWidth && source.height == outHeight ? source : bilinear(source, outWidth: outWidth, outHeight: outHeight)
        return (resized, outWidth < image.width || outHeight < image.height)
    }

    /// Each pixel the mean of two by two.
    private static func halved(_ image: BitmapImage) -> BitmapImage {
        let width = image.width / 2, height = image.height / 2, bytesPerRow = image.bytesPerRow
        var output = Data(count: width * height * 4)
        output.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
            image.pixels.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                for y in 0..<height {
                    let row = y * 2 * bytesPerRow
                    for x in 0..<width {
                        // A pixel at a time: the channels are added two to a word, which has room for four of them.
                        let at = row + x * 8
                        let a = source.loadUnaligned(fromByteOffset: at, as: UInt32.self), b = source.loadUnaligned(fromByteOffset: at + 4, as: UInt32.self)
                        let c = source.loadUnaligned(fromByteOffset: at + bytesPerRow, as: UInt32.self), d = source.loadUnaligned(fromByteOffset: at + bytesPerRow + 4, as: UInt32.self)
                        let low = (a & 0x00FF00FF) &+ (b & 0x00FF00FF) &+ (c & 0x00FF00FF) &+ (d & 0x00FF00FF) &+ 0x00020002
                        let high = ((a >> 8) & 0x00FF00FF) &+ ((b >> 8) & 0x00FF00FF) &+ ((c >> 8) & 0x00FF00FF) &+ ((d >> 8) & 0x00FF00FF) &+ 0x00020002
                        destination.storeBytes(of: ((low >> 2) & 0x00FF00FF) | (((high >> 2) & 0x00FF00FF) << 8), toByteOffset: (y * width + x) * 4, as: UInt32.self)
                    }
                }
            }
        }
        return BitmapImage(width: width, height: height, bytesPerRow: width * 4, format: image.format, colorSpace: image.colorSpace,
                           density: image.density, hasAlpha: image.hasAlpha, pixels: output)
    }

    private static func bilinear(_ image: BitmapImage, outWidth: Int, outHeight: Int) -> BitmapImage {
        let sourceWidth = image.width
        let sourceHeight = image.height
        let bytesPerRow = image.bytesPerRow
        var output = Data(count: outWidth * outHeight * 4)
        output.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
            image.pixels.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                guard let sourceBase = source.baseAddress, let destinationBase = destination.baseAddress else { return }
                let sourcePixels = sourceBase.assumingMemoryBound(to: UInt8.self)
                let destinationPixels = destinationBase.assumingMemoryBound(to: UInt8.self)
                let xRatio = Double(sourceWidth) / Double(outWidth)
                let yRatio = Double(sourceHeight) / Double(outHeight)
                for y in 0..<outHeight {
                    var sourceY = (Double(y) + 0.5) * yRatio - 0.5
                    if sourceY < 0 { sourceY = 0 }
                    if sourceY > Double(sourceHeight - 1) { sourceY = Double(sourceHeight - 1) }
                    let y0 = Int(sourceY)
                    let y1 = min(y0 + 1, sourceHeight - 1)
                    let fy = sourceY - Double(y0)
                    let row0 = y0 * bytesPerRow
                    let row1 = y1 * bytesPerRow
                    let destinationRow = y * outWidth * 4
                    for x in 0..<outWidth {
                        var sourceX = (Double(x) + 0.5) * xRatio - 0.5
                        if sourceX < 0 { sourceX = 0 }
                        if sourceX > Double(sourceWidth - 1) { sourceX = Double(sourceWidth - 1) }
                        let x0 = Int(sourceX)
                        let x1 = min(x0 + 1, sourceWidth - 1)
                        let fx = sourceX - Double(x0)
                        let index00 = row0 + x0 * 4
                        let index10 = row0 + x1 * 4
                        let index01 = row1 + x0 * 4
                        let index11 = row1 + x1 * 4
                        let destinationIndex = destinationRow + x * 4
                        for channel in 0..<4 {
                            let top = Double(sourcePixels[index00 + channel]) * (1 - fx)
                                + Double(sourcePixels[index10 + channel]) * fx
                            let bottom = Double(sourcePixels[index01 + channel]) * (1 - fx)
                                + Double(sourcePixels[index11 + channel]) * fx
                            let value = top * (1 - fy) + bottom * fy
                            let clamped = value < 0 ? 0.0 : (value > 255 ? 255.0 : value)
                            destinationPixels[destinationIndex + channel] = UInt8(clamped.rounded())
                        }
                    }
                }
            }
        }
        return BitmapImage(
            width: outWidth,
            height: outHeight,
            format: image.format,
            colorSpace: image.colorSpace,
            density: image.density,
            hasAlpha: image.hasAlpha,
            pixels: output
        )
    }
}
