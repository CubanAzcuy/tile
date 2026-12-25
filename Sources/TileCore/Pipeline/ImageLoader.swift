#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif

/// The image loading pipeline entry point.
public protocol ImageLoader: AnyObject, Sendable {
    /// The memory cache backing the loader, if any.
    var memoryCache: (any MemoryCache)? { get }
    /// The disk cache backing the loader, if any.
    var diskCache: (any DiskCache)? { get }
    /// The registered pipeline components.
    var components: ComponentRegistry { get }

    /// Starts an eager, cancellable load. Call `dispose()` to abandon it.
    func enqueue(_ request: ImageRequest) -> DisposableImageTask

    /// Runs the request to completion (never throws; failures are values).
    func execute(_ request: ImageRequest) async -> ImageResult

    /// Synchronous memory-cache fast path for composable first frames.
    /// Returns `nil` unless the request is already fully cached.
    func memoryCacheHit(for request: ImageRequest) -> SuccessResult?

    /// The same for a size that is known only now, from layout: it also finds pictures made smaller while decoding.
    func memoryCacheHit(for request: ImageRequest, size: ImageSize) -> SuccessResult?

    /// Cancels in-flight work and releases resources. The loader is unusable
    /// afterwards.
    func shutdown()
}

public extension ImageLoader {
    func memoryCacheHit(for request: ImageRequest, size: ImageSize) -> SuccessResult? {
        memoryCacheHit(for: request.resized(size))
    }
}

/// A handle on an enqueued load. `dispose()` cancels the load; the `result`
/// still resolves (with a cancelled failure).
public final class DisposableImageTask: @unchecked Sendable {
    private let task: Task<ImageResult, Never>
    private let lock = PlatformLock()
    private var disposed = false

    init(task: Task<ImageResult, Never>) {
        self.task = task
    }

    public var isDisposed: Bool {
        lock.withLock { disposed }
    }

    public var result: ImageResult {
        get async { await task.value }
    }

    /// Cancels the underlying load. Idempotent.
    public func dispose() {
        lock.withLock { disposed = true }
        task.cancel()
    }
}
