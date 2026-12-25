#if canImport(ImageIO) && canImport(CoreGraphics)
import CoreGraphics
#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif
import ImageIO

/// Native Apple decoder: hardware-accelerated thumbnail downsampling, EXIF
/// orientation, wide-gamut handling, and animated GIF/APNG/HEICS frame
/// extraction, all via `CGImageSource`.
public final class ImageIODecoderFactory: ImageDecoderFactory, Sendable {
    public init() {}

    public func create(source: ImageSource, options: DecodeOptions) -> (any ImageDecoder)? {
        // Netpbm images (P1–P6) are not readable by ImageIO on any Apple
        // platform; hand them to the pure-Swift decoder instead.
        guard let header = try? source.peekHeader(count: 16), !header.isEmpty else { return nil }
        if PureImageFormat.detect(header) == .ppm { return nil }
        return ImageIODecoder(source: source, options: options)
    }
}

public final class ImageIODecoder: ImageDecoder, Sendable {
    private let source: ImageSource
    private let options: DecodeOptions

    init(source: ImageSource, options: DecodeOptions) {
        self.source = source
        self.options = options
    }

    public func decode() async throws -> DecodeResult {
        let data = try source.readData()
        guard !data.isEmpty else {
            throw TileError.decodeFailed("ImageIO: empty image source")
        }

        let cgSource: CGImageSource?
        switch source {
        case .file(let url, let snapshot, _) where snapshot == nil:
            cgSource = CGImageSourceCreateWithURL(
                url as CFURL,
                [kCGImageSourceShouldCache: false] as CFDictionary
            )
        default:
            cgSource = CGImageSourceCreateWithData(
                data as CFData,
                [kCGImageSourceShouldCache: false] as CFDictionary
            )
        }
        guard let cgSource else {
            throw TileError.decodeFailed("ImageIO: CGImageSource creation failed")
        }

        let frameCount = CGImageSourceGetCount(cgSource)
        guard frameCount > 0 else {
            throw TileError.decodeFailed("ImageIO: image source contains no frames")
        }

        let intrinsic0 = Self.pixelDimensions(cgSource, index: 0)
        var maxPixelSize = Self.requestedMaxPixelSize(
            options,
            sourceWidth: UInt(intrinsic0.width),
            sourceHeight: UInt(intrinsic0.height)
        )
        // No more pixels than the other decoders take on, however large the file says it is.
        let area = Double(intrinsic0.width) * Double(intrinsic0.height)
        if area > Double(maxDecodedPixels) {
            let limit = Int((Double(max(intrinsic0.width, intrinsic0.height)) * (Double(maxDecodedPixels) / area).squareRoot()).rounded(.down))
            maxPixelSize = min(maxPixelSize ?? limit, limit)
        }

        // Only these types move: the pictures of an icon, the pages of a TIFF or a row of stills are not frames.
        if frameCount > 1, let type = CGImageSourceGetType(cgSource) as String?, Self.animatedTypes.contains(type) {
            var frames: [AnimatedFrame] = []
            frames.reserveCapacity(frameCount)
            var sampled = false
            var pixels = 0
            for index in 0..<frameCount {
                try Task.checkCancellation()
                let intrinsic = Self.pixelDimensions(cgSource, index: index)
                let intrinsicWidth = intrinsic.width
                let intrinsicHeight = intrinsic.height
                let cgImage = try Self.makeThumbnail(cgSource, index: index, maxPixelSize: maxPixelSize)
                sampled = sampled || cgImage.width < intrinsicWidth || cgImage.height < intrinsicHeight
                pixels += cgImage.width * cgImage.height
                if pixels > maxDecodedPixels, !frames.isEmpty { break }     // as the GIF decoder: the rest is left out
                frames.append(AnimatedFrame(
                    image: BitmapImage(cgImage: cgImage),
                    duration: clampedFrameDelay(Self.frameDelay(cgSource, index: index))
                ))
            }
            return DecodeResult(image: AnimatedTileImage(frames: frames), isSampled: sampled)
        }

        let intrinsicWidth = intrinsic0.width
        let intrinsicHeight = intrinsic0.height
        let cgImage = try Self.makeThumbnail(cgSource, index: 0, maxPixelSize: maxPixelSize)
        let bitmap = BitmapImage(cgImage: cgImage)
        let isSampled = cgImage.width < intrinsicWidth || cgImage.height < intrinsicHeight
        // The thumbnail keeps the shape; an exact size is made from it, as by the other decoders.
        if options.precision == .exact {
            let exact = finalizeDecode(bitmap, options: options)
            return DecodeResult(image: exact.image, isSampled: isSampled || exact.isSampled)
        }
        return DecodeResult(image: bitmap, isSampled: isSampled)
    }

    private static let animatedTypes: Set<String> = ["com.compuserve.gif", "public.png", "org.webmproject.webp", "public.heics"]

    /// Returns the pixel dimensions, as shown, of the frame at `index` via ImageIO
    /// properties, since ImageIO does not expose direct width/height getters.
    private static func pixelDimensions(_ source: CGImageSource, index: Int) -> (width: Int, height: Int) {
        guard
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int
        else {
            return (0, 0)
        }
        // Orientations 5 to 8 lie on their side: the picture is shown, and made, with its sides exchanged.
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return orientation >= 5 ? (height, width) : (width, height)
    }

    /// Builds a fully decoded, EXIF-oriented thumbnail at (at most) the
    /// requested pixel size.
    private static func makeThumbnail(
        _ source: CGImageSource,
        index: Int,
        maxPixelSize: Int?
    ) throws -> CGImage {
        var thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        if let maxPixelSize {
            thumbnailOptions[kCGImageSourceThumbnailMaxPixelSize] = maxPixelSize
        }
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, thumbnailOptions as CFDictionary) else {
            throw TileError.decodeFailed("ImageIO: thumbnail creation failed for frame \(index)")
        }
        return image
    }

    /// Largest dimension the thumbnail API should produce for the requested
    /// size, or `nil` when the size is unconstrained.
    private static func requestedMaxPixelSize(
        _ options: DecodeOptions,
        sourceWidth: UInt,
        sourceHeight: UInt
    ) -> Int? {
        let requestedWidth = options.size.width.pixelValue
        let requestedHeight = options.size.height.pixelValue
        switch (requestedWidth, requestedHeight) {
        case (nil, nil):
            return nil
        case (let width?, nil):
            guard sourceWidth > 0 else { return width }
            let height = Int((Double(width) * Double(sourceHeight) / Double(sourceWidth)).rounded())
            return max(width, height)
        case (nil, let height?):
            guard sourceHeight > 0 else { return height }
            let width = Int((Double(height) * Double(sourceWidth) / Double(sourceHeight)).rounded())
            return max(width, height)
        case (let width?, let height?):
            // The thumbnail API takes the longer side of the result: what that is follows from fitting or filling the box.
            guard sourceWidth > 0, sourceHeight > 0 else { return max(width, height) }
            let w = Double(width) / Double(sourceWidth), h = Double(height) / Double(sourceHeight)
            let factor = min(options.scale == .fill ? max(w, h) : min(w, h), 1)
            return max(1, Int((Double(max(sourceWidth, sourceHeight)) * factor).rounded(.up)))
        }
    }

    /// Frame duration in seconds (GIF, APNG, HEICS), defaulting to 0.1.
    private static func frameDelay(_ source: CGImageSource, index: Int) -> TimeInterval {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] else {
            return 0.1
        }
        if let gif = properties[kCGImagePropertyGIFDictionary] as? [CFString: Any],
           let delay = gif[kCGImagePropertyGIFDelayTime] as? Double {
            return delay
        }
        if let heics = properties[kCGImagePropertyHEICSDictionary] as? [CFString: Any],
           let delay = heics["DelayTime" as CFString] as? Double {
            return delay
        }
        if let png = properties[kCGImagePropertyPNGDictionary] as? [CFString: Any],
           let delay = png[kCGImagePropertyAPNGDelayTime] as? Double {
            return delay
        }
        if let webp = properties[kCGImagePropertyWebPDictionary] as? [CFString: Any],
           let delay = webp[kCGImagePropertyWebPDelayTime] as? Double {
            return delay
        }
        return 0.1
    }
}
#endif
