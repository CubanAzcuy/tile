#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif

/// A transformation step applied after the image is decoded. The built-in ones are in `Transformations.swift`.
public protocol Transformation: Sendable {
    /// Stable identity of the transformation, folded into the memory cache and coalescing keys (the disk cache holds the
    /// source bytes). Must uniquely identify all parameters affecting the output.
    var cacheKey: String { get }

    /// Applies the transformation to `image`.
    func transform(_ image: BitmapImage, size: ImageSize) async throws -> BitmapImage
}
