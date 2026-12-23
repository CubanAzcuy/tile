#if canImport(UIKit) || os(Android)
import Foundation
import TileCore
import MetalCompose

// Bridge from Tile's `TileImage` model to MetalCompose's GPU-backed `ImageBitmap`
// (Coil's `Image.asCoilBitmap` / Compose's `asImageBitmap`).

public extension TileImage {
    /// Synchronous conversion of this image into a MetalCompose `ImageBitmap`.
    /// The texture itself is uploaded lazily on first draw; use
    /// `prepareMetalComposeBitmap()` to upload it ahead of the first frame.
    ///
    /// - On Apple: zero-duplicate path through `BitmapImage.makeCGImage()`;
    ///   `AnimatedTileImage` converts its first frame.
    /// - On Android: allocates a blank `ImageBitmap(width:height:)` placeholder
    ///   canvas of the source's dimensions.
    func toMetalComposeBitmap() -> ImageBitmap? {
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
        return ImageBitmap(cgImage: cgImage, density: CGFloat(max(bitmap.density, 0.01)))
        #else
        return ImageBitmap(width: width, height: height)
        #endif
    }

    /// Creates an `ImageBitmap` and, on Apple, runs `prepareToDraw()` on a
    /// background thread so the Metal texture upload and mipmap generation are
    /// complete before the bitmap is drawn (avoids a first-frame stall).
    func prepareMetalComposeBitmap() async -> ImageBitmap? {
        let bitmap = await Task.detached(priority: .userInitiated) {
            self.toMetalComposeBitmap()
        }.value
        #if canImport(UIKit)
        await bitmap?.prepareToDraw()
        #endif
        return bitmap
    }
}
#endif
