#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif

/// Errors surfaced by the pipeline.
public enum TileError: Error, Sendable, Equatable {
    case invalidURL(String)
    case noFetcher(String)
    case noDecoder(String)
    case decodeFailed(String)
    case networkError(statusCode: Int?, message: String)
    case cancelled
    case fileNotFound(String)
}

/// A successfully loaded (and possibly transformed) image.
public struct SuccessResult: Sendable {
    public let image: any TileImage
    public let request: ImageRequest
    public let dataSource: DataSource
    public let memoryCacheKey: MemoryCacheKey?
    public let diskCacheKey: String?
    /// Whether the image was downsampled at decode time.
    public let isSampled: Bool
    /// Whether the placeholder was served from a cache.
    public let isPlaceholderCached: Bool

    public init(
        image: any TileImage,
        request: ImageRequest,
        dataSource: DataSource,
        memoryCacheKey: MemoryCacheKey? = nil,
        diskCacheKey: String? = nil,
        isSampled: Bool = false,
        isPlaceholderCached: Bool = false
    ) {
        self.image = image
        self.request = request
        self.dataSource = dataSource
        self.memoryCacheKey = memoryCacheKey
        self.diskCacheKey = diskCacheKey
        self.isSampled = isSampled
        self.isPlaceholderCached = isPlaceholderCached
    }
}

/// A failed load, optionally carrying a partial image (e.g. placeholder).
public struct ErrorResult: Sendable {
    public let image: (any TileImage)?
    public let request: ImageRequest
    public let error: any Error

    public init(image: (any TileImage)?, request: ImageRequest, error: any Error) {
        self.image = image
        self.request = request
        self.error = error
    }
}

/// Outcome of a load executed by the image loader.
public enum ImageResult: Sendable {
    case success(SuccessResult)
    case failure(ErrorResult)

    public var success: SuccessResult? {
        if case .success(let result) = self { return result }
        return nil
    }

    public var failure: ErrorResult? {
        if case .failure(let result) = self { return result }
        return nil
    }
}
