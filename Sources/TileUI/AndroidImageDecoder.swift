#if os(Android) || os(Linux)
#if os(Android)
import Android
#else
import Glibc
#endif
#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif
import TileCore
import SwiftMultiplatform

/// A picture that is already an Android bitmap.
public final class AndroidTileImage: TileImage, @unchecked Sendable {
    public let bitmap: ImageBitmap
    public let density: Double = 1
    public let isShareable = true
    public init(_ bitmap: ImageBitmap) { self.bitmap = bitmap }
    public var width: Int { bitmap.width }
    public var height: Int { bitmap.height }
    public var byteCount: Int {
        let bytes: Int = switch bitmap.config { case .f16: 8 case .rgb565: 2 case .alpha8: 1 default: 4 }
        return bitmap.width * bitmap.height * bytes
    }
    public var hasAlpha: Bool { bitmap.hasAlpha }

    public func toBitmapImage() -> BitmapImage? {
        var argb: [UInt32] = []
        bitmap.readPixels(&argb)
        guard argb.count == width * height else { return nil }
        var pixels = Data(count: argb.count * 4)
        pixels.withUnsafeMutableBytes { out in
            for (i, p) in argb.enumerated() {
                let a = p >> 24
                func c(_ shift: UInt32) -> UInt8 { UInt8((((p >> shift) & 255) * a + 127) / 255) }   // Tile's pixels are premultiplied
                out[i * 4] = c(16); out[i * 4 + 1] = c(8); out[i * 4 + 2] = c(0); out[i * 4 + 3] = UInt8(a)
            }
        }
        return BitmapImage(width: width, height: height, hasAlpha: hasAlpha, pixels: pixels)
    }
}

/// Android's own decoding: JPEG, PNG, WebP, HEIF and AVIF, turned as the EXIF data says, and made
/// smaller while decoding.
public final class AndroidImageDecoderFactory: ImageDecoderFactory, Sendable {
    public init() {}
    public func create(source: ImageSource, options: DecodeOptions) -> (any ImageDecoder)? { Decoder(source: source, options: options) }

    private struct Decoder: ImageDecoder {
        let source: ImageSource, options: DecodeOptions
        func decode() async throws -> DecodeResult {
            let data = [UInt8](try source.readData()), w = options.size.width.pixelValue, h = options.size.height.pixelValue

            // Tile's own decoder gives every frame of a GIF, and Android's below only the first.
            if data.starts(with: Array("GIF8".utf8)), let gif = GIFDecoderFactory().create(source: source, options: options), let frames = try? await gif.decode() { return frames }
            let fit: ImageBitmap.DecodeFit = options.precision == .exact ? .exact : options.scale == .fill ? .cover : .inside
            guard let bitmap = await ImageBitmap.decode(data, width: w, height: h, fit: fit) else {
                if data.starts(with: [0x50, 0x36]), let ppm = PPMDecoderFactory().create(source: source, options: options) { return try await ppm.decode() }
                throw TileError.decodeFailed("Android could not read this picture")
            }
            // Under the box in a side although it should cover it: the source is that small, nothing was taken away.
            let short = fit == .cover && ((w.map { bitmap.width < $0 } ?? false) || (h.map { bitmap.height < $0 } ?? false))
            return DecodeResult(image: AndroidTileImage(bitmap), isSampled: !short && (bitmap.width == w || bitmap.height == h))
        }
    }
}

#if os(Android)
/// `content:` and `android.resource:` addresses and the app's assets, which only Android's resolver and assets can read
/// (Coil's `ContentUriFetcher` and `AssetUriFetcher`).
public struct AndroidContentFetcherFactory: FetcherFactory {
    public init() {}

    public func create(data: ImageData, options: DecodeOptions, imageLoader: any ImageLoader) -> (any Fetcher)? {
        let address: String
        switch data {
        case .url(let url): address = url.absoluteString
        case .urlString(let string): address = string
        default: return nil
        }
        let asset = "file:///android_asset/"
        if address.hasPrefix(asset) { return Content(address: "asset:" + address.dropFirst(asset.count), options: options) }
        guard address.hasPrefix("content:") || address.hasPrefix("android.resource:") else { return nil }
        return Content(address: address, options: options)
    }

    private struct Content: Fetcher {
        let address: String, options: DecodeOptions
        func fetch() async throws -> FetchResult {
            // The longest side is all that can be asked for before the shape is known, which would leave a picture that is to
            // fill its box too small.
            var longest: Int?
            if options.scale == .fit, let w = options.size.width.pixelValue, let h = options.size.height.pixelValue { longest = max(w, h) }
            guard let bitmap = await ImageBitmap.decode(contentsOf: address, maxPixelSize: longest) else {
                throw TileError.decodeFailed("Android could not read \(address)")
            }
            return .image(AndroidTileImage(bitmap), isSampled: longest.map { max(bitmap.width, bitmap.height) == $0 } ?? false, dataSource: .disk)
        }
    }
}
#endif

/// `Context.getCacheDir()`, found without a Context: the process is named after the app's package.
func androidCacheFolder() -> URL? {
    #if os(Linux)
    return PlatformPaths.defaultCacheDirectory()
    #else
    guard let raw = FileManager.default.contents(atPath: "/proc/self/cmdline") else { return nil }
    let process = String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
    guard let package = process.split(separator: ":").first, package.contains(".") else { return nil }
    let folder = "/data/user/\(getuid() / 100_000)/\(package)/cache"
    return FileManager.default.isWritableFile(atPath: folder) ? URL(fileURLWithPath: folder, isDirectory: true) : nil
    #endif
}
#endif
