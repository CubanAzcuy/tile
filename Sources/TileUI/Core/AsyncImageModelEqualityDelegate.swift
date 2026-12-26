#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif
import TileCore

/// Decides whether a new request is equivalent to the one an
/// `AsyncImageController` is already running, so an update can skip the
/// cancel-and-restart cycle (Coil 3's `AsyncImageModelEqualityDelegate`).
public protocol AsyncImageModelEqualityDelegate: Sendable {
    func equals(_ lhs: ImageRequest, _ rhs: ImageRequest) -> Bool
}

/// The default delegate: compares every request field that can change the
/// produced image.
public struct DefaultModelEqualityDelegate: AsyncImageModelEqualityDelegate, Sendable {
    public init() {}

    public func equals(_ lhs: ImageRequest, _ rhs: ImageRequest) -> Bool {
        guard lhs.data == rhs.data else { return false }

        let lhsFixed = lhs.sizeResolver as? FixedSizeResolver
        let rhsFixed = rhs.sizeResolver as? FixedSizeResolver
        switch (lhsFixed, rhsFixed) {
        case (let l?, let r?):
            if l.size != r.size { return false }
        case (.some, .none), (.none, .some):
            return false
        case (.none, .none):
            // A caller's own resolver: of another type, or a value that says it differs.
            if type(of: lhs.sizeResolver) != type(of: rhs.sizeResolver) { return false }
            if let l = lhs.sizeResolver as? any Hashable, let r = rhs.sizeResolver as? any Hashable, AnyHashable(l) != AnyHashable(r) { return false }
        }

        return lhs.scale == rhs.scale
            && lhs.precision == rhs.precision
            && lhs.memoryCachePolicy == rhs.memoryCachePolicy
            && lhs.diskCachePolicy == rhs.diskCachePolicy
            && lhs.networkCachePolicy == rhs.networkCachePolicy
            && lhs.memoryCacheKey == rhs.memoryCacheKey
            && lhs.diskCacheKey == rhs.diskCacheKey
            && lhs.transformations.map(\.cacheKey) == rhs.transformations.map(\.cacheKey)
            && lhs.headers == rhs.headers
            && lhs.allowHardware == rhs.allowHardware
    }
}
