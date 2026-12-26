#if canImport(UIKit) || os(Android) || os(Linux)
#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif
import TileCore
import SwiftMultiplatform

// Bridge from Tile's `TileImage` model to SwiftMultiplatform's GPU-backed `ImageBitmap`
// (Coil's `Image.asCoilBitmap` / Compose's `asImageBitmap`).

public extension TileImage {
    /// Synchronous conversion of this image into a SwiftMultiplatform `ImageBitmap`.
    /// The texture itself is uploaded lazily on first draw; use
    /// `prepareSwiftMultiplatformBitmap()` to upload it ahead of the first frame.
    ///
    /// - On Apple: zero-duplicate path through `BitmapImage.makeCGImage()`;
    ///   `AnimatedTileImage` converts its first frame.
    /// - On Android: copies the pixels into an Android bitmap, colours premultiplied.
    func toSwiftMultiplatformBitmap() -> ImageBitmap? {
        #if canImport(UIKit)
        let bitmap: BitmapImage
        if let animated = self as? AnimatedTileImage {
            guard let first = animated.frames.first else { return nil }
            bitmap = first.image
        } else if let b = self as? BitmapImage {
            bitmap = b
        } else {
            return nil
        }
        guard let cgImage = bitmap.makeCGImage() else { return nil }
        // Without a density of its own a pixel is a pixel of the screen, as on Android.
        return ImageBitmap(cgImage: cgImage, density: bitmap.density == 1 ? ImageBitmap.screenDensity : CGFloat(max(bitmap.density, 0.01)))
        #else
        if let ready = self as? AndroidTileImage { return ready.bitmap }
        let source: BitmapImage? = (self as? AnimatedTileImage)?.frames.first?.image ?? (self as? BitmapImage)
        guard let b = source else { return nil }
        // Android draws premultiplied colours.
        let float = b.format == .rgba16Float
        var pixels = b.pixels
        if b.hasAlpha, b.format != .rgba8Premultiplied {
            pixels.withUnsafeMutableBytes { raw in
                for y in 0..<b.height {
                    let row = y * b.bytesPerRow
                    for x in 0..<b.width {
                        if float {
                            let i = row + x * 8, alpha = Float16(bitPattern: raw.loadUnaligned(fromByteOffset: i + 6, as: UInt16.self))
                            guard alpha != 1 else { continue }
                            for c in 0..<3 {
                                let v = Float16(bitPattern: raw.loadUnaligned(fromByteOffset: i + c * 2, as: UInt16.self))
                                raw.storeBytes(of: (v * alpha).bitPattern, toByteOffset: i + c * 2, as: UInt16.self)
                            }
                        } else {
                            let i = row + x * 4, alpha = UInt32(raw[i + 3])
                            guard alpha != 255 else { continue }
                            for c in 0..<3 { raw[i + c] = UInt8((UInt32(raw[i + c]) * alpha + 127) / 255) }
                        }
                    }
                }
            }
        }
        return pixels.withUnsafeBytes {
            ImageBitmap(rgba: $0, width: b.width, height: b.height, bytesPerRow: b.bytesPerRow, config: float ? .f16 : .argb8888,
                        hasAlpha: b.hasAlpha, isDisplayP3: b.colorSpace == .displayP3, density: b.density == 1 ? nil : CGFloat(max(b.density, 0.01)))   // nil: a pixel is a pixel of the screen
        }
        #endif
    }

    /// Creates an `ImageBitmap` and, on Apple, runs `prepareToDraw()` on a
    /// background thread so the Metal texture upload and mipmap generation are
    /// complete before the bitmap is drawn (avoids a first-frame stall).
    func prepareSwiftMultiplatformBitmap() async -> ImageBitmap? {
        await prepared { self.toSwiftMultiplatformBitmap() }
    }
}

extension TileImage {
    /// `toSwiftMultiplatformBitmap()`, made once for as long as this picture lives. Not for each frame of an animation:
    /// of those only the visible one is kept.
    func keptSwiftMultiplatformBitmap() -> ImageBitmap? {
        guard let bitmap = (self as? AnimatedTileImage)?.frames.first?.image ?? (self as? BitmapImage) else { return toSwiftMultiplatformBitmap() }
        return bitmap.drawable { bitmap.toSwiftMultiplatformBitmap() }
    }

    func prepareKeptSwiftMultiplatformBitmap() async -> ImageBitmap? {
        await prepared { self.keptSwiftMultiplatformBitmap() }
    }

    /// Makes the bitmap away from the main thread and, on Apple, uploads it.
    private func prepared(_ make: @escaping @Sendable () -> ImageBitmap?) async -> ImageBitmap? {
        let bitmap = await Task.detached(priority: .userInitiated) { make() }.value
        #if canImport(UIKit)
        if !Task.isCancelled { await bitmap?.prepareToDraw() }          // a cell flung past takes no room in the textures
        #endif
        return bitmap
    }
}
#endif
