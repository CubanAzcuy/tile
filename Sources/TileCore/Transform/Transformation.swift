#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif

/// A decoding/transformation step applied after the image is loaded.
///
/// Concrete transforms (resize, blur, ...) land in t03; this file only
/// declares the protocol so the model layer can reference it.
public protocol Transformation: Sendable {
    /// Stable identity of the transformation, folded into memory/disk cache
    /// keys. Must uniquely identify all parameters affecting the output.
    var cacheKey: String { get }

    /// Applies the transformation to `image`.
    func transform(_ image: BitmapImage, size: ImageSize) async throws -> BitmapImage
}
