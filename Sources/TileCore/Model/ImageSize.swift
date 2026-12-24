#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif

/// A single resolved dimension: concrete pixels, or undefined (use the
/// source's original size along this axis).
public enum Dimension: Sendable, Hashable {
    case pixels(Int)
    case undefined

    /// The concrete pixel value, or `nil` when undefined.
    public var pixelValue: Int? {
        switch self {
        case .pixels(let value): return value
        case .undefined: return nil
        }
    }
}

/// Requested output size for a decode/transform step.
public struct ImageSize: Sendable, Hashable {
    public var width: Dimension
    public var height: Dimension

    public init(width: Dimension, height: Dimension) {
        self.width = width
        self.height = height
    }

    /// No constraint: decode at the original size.
    public static let original = ImageSize(width: .undefined, height: .undefined)

    /// A size with both axes defined.
    public static func fixed(_ width: Int, _ height: Int) -> ImageSize {
        ImageSize(width: .pixels(width), height: .pixels(height))
    }

    public var isOriginal: Bool {
        width == .undefined && height == .undefined
    }
}

/// How the source is fitted into the requested size.
public enum Scale: String, Sendable, Hashable, CaseIterable {
    case fit
    case fill
}

/// How strictly the requested size is honored.
public enum Precision: String, Sendable, Hashable, CaseIterable {
    /// Output must match the requested size exactly.
    case exact
    /// Output stays within the requested size, keeping aspect ratio.
    case inexact
    /// Decoder decides (typically the fastest path).
    case automatic
}

/// Supplies the target size for a request (e.g. from composable layout
/// constraints). Async so UI resolvers can suspend.
public protocol SizeResolver: Sendable {
    func size() async -> ImageSize
}

/// A resolver returning a constant size.
public struct FixedSizeResolver: SizeResolver, Hashable {
    public let size: ImageSize

    public init(size: ImageSize) {
        self.size = size
    }

    public func size() async -> ImageSize {
        size
    }
}
