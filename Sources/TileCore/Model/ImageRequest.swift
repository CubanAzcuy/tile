#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif

/// The payload a request loads: a URL, file path, raw data, a reference to
/// an already-loaded image, or a custom fetcher key.
public enum ImageData: Sendable, Hashable {
    case url(URL)
    case urlString(String)
    case filePath(String)
    case data(Data)
    /// A reference to an image previously produced outside the pipeline,
    /// identified by the identity of its owning object.
    case image(ObjectIdentifier)
    case custom(key: String, payload: AnySendableHashable)
}

/// An immutable, value-semantic description of an image load. Build requests
/// with the convenience initializers and refine them with the fluent copy
/// helpers (each returns a modified copy).
public struct ImageRequest: Sendable {
    public let data: ImageData
    public var sizeResolver: any SizeResolver
    public var scale: Scale { didSet { scaleIsSet = true } }
    /// Whether the caller chose `scale`: otherwise a composable takes it from its `ContentScale`.
    public private(set) var scaleIsSet: Bool
    public var precision: Precision
    public var memoryCachePolicy: CachePolicy
    public var diskCachePolicy: CachePolicy
    public var networkCachePolicy: CachePolicy
    public var memoryCacheKey: MemoryCacheKey?
    public var diskCacheKey: String?
    public var transformations: [any Transformation]
    public var priority: RequestPriority
    public var headers: [String: String]
    public var allowHardware: Bool
    public var extras: Extras

    public init(url: URL) {
        self.init(data: .url(url))
    }

    public init(urlString: String) {
        self.init(data: .urlString(urlString))
    }

    public init(filePath: String) {
        self.init(data: .filePath(filePath))
    }

    public init(data: Data) {
        self.init(data: .data(data))
    }

    /// Full initializer with library defaults.
    public init(
        data: ImageData,
        sizeResolver: any SizeResolver = FixedSizeResolver(size: .original),
        scale: Scale? = nil,
        precision: Precision = .automatic,
        memoryCachePolicy: CachePolicy = .enabled,
        diskCachePolicy: CachePolicy = .enabled,
        networkCachePolicy: CachePolicy = .enabled,
        memoryCacheKey: MemoryCacheKey? = nil,
        diskCacheKey: String? = nil,
        transformations: [any Transformation] = [],
        priority: RequestPriority = .normal,
        headers: [String: String] = [:],
        allowHardware: Bool = true,
        extras: Extras = Extras()
    ) {
        self.data = data
        self.sizeResolver = sizeResolver
        self.scale = scale ?? .fit
        self.scaleIsSet = scale != nil
        self.precision = precision
        self.memoryCachePolicy = memoryCachePolicy
        self.diskCachePolicy = diskCachePolicy
        self.networkCachePolicy = networkCachePolicy
        self.memoryCacheKey = memoryCacheKey
        self.diskCacheKey = diskCacheKey
        self.transformations = transformations
        self.priority = priority
        self.headers = headers
        self.allowHardware = allowHardware
        self.extras = extras
    }

    /// The URL when `data` is `.url`, otherwise `nil`.
    public var url: URL? {
        switch data {
        case .url(let url): return url
        case .urlString(let string): return URL(string: string)
        default: return nil
        }
    }
}

// MARK: - Fluent copy helpers

extension ImageRequest {
    /// Constrains the requested size.
    public func resized(_ size: ImageSize) -> ImageRequest {
        var copy = self
        copy.sizeResolver = FixedSizeResolver(size: size)
        return copy
    }

    public func size(_ resolver: any SizeResolver) -> ImageRequest {
        var copy = self
        copy.sizeResolver = resolver
        return copy
    }

    public func scale(_ scale: Scale) -> ImageRequest {
        var copy = self
        copy.scale = scale
        return copy
    }

    public func precision(_ precision: Precision) -> ImageRequest {
        var copy = self
        copy.precision = precision
        return copy
    }

    public func memoryCachePolicy(_ policy: CachePolicy) -> ImageRequest {
        var copy = self
        copy.memoryCachePolicy = policy
        return copy
    }

    public func diskCachePolicy(_ policy: CachePolicy) -> ImageRequest {
        var copy = self
        copy.diskCachePolicy = policy
        return copy
    }

    public func networkCachePolicy(_ policy: CachePolicy) -> ImageRequest {
        var copy = self
        copy.networkCachePolicy = policy
        return copy
    }

    public func memoryCacheKey(_ key: MemoryCacheKey?) -> ImageRequest {
        var copy = self
        copy.memoryCacheKey = key
        return copy
    }

    public func memoryCacheKey(_ key: String) -> ImageRequest {
        memoryCacheKey(MemoryCacheKey(key: key))
    }

    public func diskCacheKey(_ key: String?) -> ImageRequest {
        var copy = self
        copy.diskCacheKey = key
        return copy
    }

    /// Appends a transformation, preserving previously added ones.
    public func transformation(_ transformation: any Transformation) -> ImageRequest {
        var copy = self
        copy.transformations = transformations + [transformation]
        return copy
    }

    /// Replaces the transformation list.
    public func transformations(_ transformations: [any Transformation]) -> ImageRequest {
        var copy = self
        copy.transformations = transformations
        return copy
    }

    public func priority(_ priority: RequestPriority) -> ImageRequest {
        var copy = self
        copy.priority = priority
        return copy
    }

    public func headers(_ headers: [String: String]) -> ImageRequest {
        var copy = self
        copy.headers = headers
        return copy
    }

    public func addHeader(name: String, value: String) -> ImageRequest {
        var copy = self
        copy.headers = copy.headers.merging([name: value]) { _, new in new }
        return copy
    }

    public func allowHardware(_ allowHardware: Bool) -> ImageRequest {
        var copy = self
        copy.allowHardware = allowHardware
        return copy
    }

    public func extras(_ extras: Extras) -> ImageRequest {
        var copy = self
        copy.extras = extras
        return copy
    }

    /// Sets a typed extra on a copy.
    public func setExtra<Value: Sendable & Hashable>(
        _ key: ExtraKey<Value>,
        _ value: Value?
    ) -> ImageRequest {
        var copy = self
        var updated = copy.extras
        updated[key] = value
        copy.extras = updated
        return copy
    }
}
