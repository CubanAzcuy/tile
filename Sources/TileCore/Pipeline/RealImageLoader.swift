#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif

// MARK: - Coalescing (Nuke-style in-flight task sharing)

/// Mutable box holding the highest subscriber priority of a shared pipeline task. Recorded only: fetches and decodes are
/// served in the order they arrive.
final class RequestPriorityBox: @unchecked Sendable {
    private let lock = PlatformLock()
    private var value: RequestPriority

    init(_ value: RequestPriority) {
        self.value = value
    }

    var priority: RequestPriority {
        lock.withLock { value }
    }

    func escalate(_ newPriority: RequestPriority) {
        lock.withLock {
            if newPriority.rawValue > value.rawValue {
                value = newPriority
            }
        }
    }
}

/// Shares one underlying pipeline task among concurrent subscribers with an
/// identical coalescing key.
///
/// Cancellation is per-subscriber: cancelling one subscriber only fails that
/// subscriber with `TileError.cancelled`; the underlying task is cancelled
/// when — and only when — the last active subscriber goes away.
final class CoalescingTaskManager: @unchecked Sendable {
    private final class Subscriber: @unchecked Sendable {
        var cancelled = false
        var continuation: CheckedContinuation<ImageResult, Never>?
    }

    private final class SharedTask: @unchecked Sendable {
        let key: String
        let request: ImageRequest
        let box: RequestPriorityBox
        weak var manager: CoalescingTaskManager?
        var task: Task<ImageResult, Never>?
        var subscribers: [Subscriber] = []
        var finishedResult: ImageResult?
        var done = false
        /// Cancelled, because nobody waited for it any more: whoever comes now needs a new one.
        var abandoned = false
        let lock = PlatformLock()

        init(key: String, request: ImageRequest, priority: RequestPriority, manager: CoalescingTaskManager) {
            self.key = key
            self.request = request
            self.box = RequestPriorityBox(priority)
            self.manager = manager
        }

        /// Adds a subscriber, unless the task has ended or was given up.
        func join(_ subscriber: Subscriber) -> Bool {
            lock.withLock {
                guard !done, !abandoned else { return false }
                subscribers.append(subscriber)
                return true
            }
        }

        /// Publishes the shared result to every remaining subscriber.
        func complete(_ result: ImageResult) {
            let continuations: [CheckedContinuation<ImageResult, Never>] = lock.withLock {
                guard !done else { return [] }
                done = true
                finishedResult = result
                let pending = subscribers.compactMap { $0.continuation }
                subscribers.removeAll()
                return pending
            }
            manager?.forget(self)
            for continuation in continuations {
                continuation.resume(returning: result)
            }
        }
    }

    private var tasks: [String: SharedTask] = [:]
    private let lock = PlatformLock()

    /// Subscribes to (or starts) the shared task for `key`. The returned
    /// value is this subscriber's own outcome; cancelling the surrounding
    /// task detaches only this subscriber.
    func start(
        key: String,
        request: ImageRequest,
        priority: RequestPriority,
        operation: @escaping @Sendable (RequestPriorityBox) async -> ImageResult
    ) async -> ImageResult {
        let cancelledResult = ImageResult.failure(
            ErrorResult(image: nil, request: request, error: TileError.cancelled)
        )
        if Task.isCancelled { return cancelledResult }

        let subscriber = Subscriber()
        let shared: SharedTask = lock.withLock {
            if let existing = tasks[key], existing.join(subscriber) {
                existing.box.escalate(priority)
                return existing
            }
            let shared = SharedTask(key: key, request: request, priority: priority, manager: self)
            shared.subscribers.append(subscriber)
            shared.task = Task { [operation, box = shared.box, shared] in
                let result = await operation(box)
                shared.complete(result)
                return result
            }
            tasks[key] = shared
            return shared
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<ImageResult, Never>) in
                var early: ImageResult?
                shared.lock.withLock {
                    if subscriber.cancelled {
                        early = cancelledResult
                    } else if shared.done {
                        early = shared.finishedResult ?? cancelledResult
                    } else {
                        subscriber.continuation = continuation
                    }
                }
                if let early {
                    continuation.resume(returning: early)
                }
            }
        } onCancel: {
            var resumeCancelled: CheckedContinuation<ImageResult, Never>?
            shared.lock.withLock {
                subscriber.cancelled = true
                if let index = shared.subscribers.firstIndex(where: { $0 === subscriber }) {
                    shared.subscribers.remove(at: index)
                    resumeCancelled = subscriber.continuation
                    subscriber.continuation = nil
                    if shared.subscribers.isEmpty && !shared.done {
                        // Last active subscriber is gone: tear down the task.
                        shared.abandoned = true
                        shared.task?.cancel()
                    }
                }
            }
            resumeCancelled?.resume(returning: cancelledResult)
        }
    }

    private func forget(_ shared: SharedTask) {
        lock.withLock {
            if tasks[shared.key] === shared {
                tasks[shared.key] = nil
            }
        }
    }

    /// Cancels every in-flight shared task and drops all state.
    func shutdown() {
        let inFlight: [SharedTask] = lock.withLock {
            let all = Array(tasks.values)
            tasks.removeAll()
            return all
        }
        for shared in inFlight {
            shared.task?.cancel()
        }
    }
}

// MARK: - Engine interceptor

/// Terminal interceptor: memory cache lookup, coalesced fetch + decode,
/// transformations, memory cache write.
final class EngineInterceptor: Interceptor, @unchecked Sendable {
    weak var loader: RealImageLoader?

    init() {}

    public func intercept(_ chain: any InterceptorChain) async -> ImageResult {
        guard let loader else {
            return .failure(ErrorResult(
                image: nil,
                request: chain.request,
                error: TileError.decodeFailed("EngineInterceptor is not attached to a loader")
            ))
        }
        let request = chain.request
        // One given by `withSize` holds; otherwise the request's resolver, which an interceptor may have replaced.
        let size: ImageSize
        if let chain = chain as? RealInterceptorChain, chain.sizeGiven { size = chain.size } else { size = await request.sizeResolver.size() }
        if let hit = loader.lookupMemoryCache(request: request, size: size) {
            return .success(hit)
        }
        let key = loader.coalescingKey(for: request, size: size)
        return await loader.taskManager.start(
            key: key,
            request: request,
            priority: request.priority
        ) { [loader, request, size] box in
            await loader.run(request: request, size: size, box: box)
        }
    }
}

// MARK: - RealImageLoader

public final class RealImageLoader: ImageLoader, @unchecked Sendable {
    public let memoryCache: (any MemoryCache)?
    public let diskCache: (any DiskCache)?
    public let components: ComponentRegistry
    public let defaultMemoryCachePolicy: CachePolicy
    public let defaultDiskCachePolicy: CachePolicy
    public let defaultNetworkCachePolicy: CachePolicy

    let fetchSemaphore: AsyncSemaphore
    let decodeSemaphore: AsyncSemaphore
    let taskManager: CoalescingTaskManager
    private let engine: EngineInterceptor
    private let chainInterceptors: [any Interceptor]

    init(
        memoryCache: (any MemoryCache)?,
        diskCache: (any DiskCache)?,
        components: ComponentRegistry,
        defaultMemoryCachePolicy: CachePolicy,
        defaultDiskCachePolicy: CachePolicy,
        defaultNetworkCachePolicy: CachePolicy,
        maxConcurrentFetches: Int,
        maxConcurrentDecodes: Int
    ) {
        self.memoryCache = memoryCache
        self.diskCache = diskCache
        self.components = components
        self.defaultMemoryCachePolicy = defaultMemoryCachePolicy
        self.defaultDiskCachePolicy = defaultDiskCachePolicy
        self.defaultNetworkCachePolicy = defaultNetworkCachePolicy
        self.fetchSemaphore = AsyncSemaphore(permits: maxConcurrentFetches)
        self.decodeSemaphore = AsyncSemaphore(permits: maxConcurrentDecodes)
        self.taskManager = CoalescingTaskManager()
        let engine = EngineInterceptor()
        self.engine = engine
        self.chainInterceptors = components.interceptors + [engine]
        engine.loader = self
    }

    public func enqueue(_ request: ImageRequest) -> DisposableImageTask {
        let task = Task { [weak self] in
            await self?.execute(request) ?? .failure(ErrorResult(
                image: nil,
                request: request,
                error: TileError.cancelled
            ))
        }
        return DisposableImageTask(task: task)
    }

    public func execute(_ request: ImageRequest) async -> ImageResult {
        let chain = RealInterceptorChain(
            request: request,
            // Interceptors see the size the picture will have (Coil); without any, the engine asks for it itself.
            size: chainInterceptors.count > 1 ? await request.sizeResolver.size() : .original,
            index: 0,
            interceptors: chainInterceptors,
            engine: engine
        )
        return await chain.proceed()
    }

    public func memoryCacheHit(for request: ImageRequest) -> SuccessResult? {
        // Synchronous fast path: the size resolver cannot be awaited, so
        // only a fixed size is known here. An image that was made smaller while
        // decoding is left to the asynchronous path, which knows whether it is
        // large enough.
        lookupMemoryCache(request: request, size: (request.sizeResolver as? FixedSizeResolver)?.size ?? .original)
    }

    public func memoryCacheHit(for request: ImageRequest, size: ImageSize) -> SuccessResult? {
        lookupMemoryCache(request: request, size: size)
    }

    public func shutdown() {
        taskManager.shutdown()
    }

    // MARK: Internals

    /// Memory-cache read shared by the engine interceptor and the
    /// synchronous fast path.
    func lookupMemoryCache(request: ImageRequest, size: ImageSize) -> SuccessResult? {
        guard let cache = memoryCache else { return nil }
        guard effectivePolicy(request.memoryCachePolicy, default: defaultMemoryCachePolicy).readEnabled else {
            return nil
        }
        let keys = cacheKeys(for: request, size: size)
        guard let mck = keys.mck else { return nil }
        guard let entry = cache[mck],
              mck.extras[Self.sizeExtra] != nil || entry.isLargeEnough(for: size, scale: request.scale, precision: request.precision) else { return nil }
        return SuccessResult(
            image: entry.image,
            request: request,
            dataSource: .memoryCache,
            memoryCacheKey: mck,
            diskCacheKey: keys.dck,
            isSampled: entry.isSampled,
            isPlaceholderCached: true
        )
    }

    /// A request policy of `.enabled` (the library default) defers to the
    /// builder-level default; any explicit request policy wins.
    func effectivePolicy(_ request: CachePolicy, `default` fallback: CachePolicy) -> CachePolicy {
        request == .enabled ? fallback : request
    }

    private static let sizeExtra = "tile.size"

    /// A transformed picture is what it is for the size it was made at, so the size is part of its key.
    private static func memoryKey(_ keyerKey: String, transforms: String, size: ImageSize) -> MemoryCacheKey {
        transforms.isEmpty ? MemoryCacheKey(key: keyerKey)
            : MemoryCacheKey(key: "\(keyerKey)|t:\(transforms)", extras: [sizeExtra: "\(size.width)/\(size.height)"])
    }

    func coalescingKey(for request: ImageRequest, size: ImageSize) -> String {
        let keys = cacheKeys(for: request, size: size)
        let dataKey: String
        if case .data(let bytes) = keys.data {
            dataKey = keys.keyerKey ?? "raw:" + TileSHA256.hex(bytes)
        } else {
            dataKey = keys.keyerKey ?? "raw:\(String(describing: keys.data))"
        }
        return [
            dataKey,
            "\(size.width)/\(size.height)",
            request.scale.rawValue,
            request.precision.rawValue,
            request.transformations.map(\.cacheKey).joined(separator: "+"),
            request.allowHardware ? "hw" : "sw",
            // What is sent and where it is stored: two requests that differ in these do not share a load.
            request.headers.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n"),
            request.diskCachePolicy.rawValue,
            request.memoryCachePolicy.rawValue,
            request.networkCachePolicy.rawValue,
            request.diskCacheKey ?? "",
            request.memoryCacheKey.map { "\($0.key) \($0.extras.sorted { $0.key < $1.key })" } ?? "",
        ].joined(separator: "|")
    }

    /// The pipeline body, executed once per coalescing key.
    func run(request: ImageRequest, size: ImageSize, box: RequestPriorityBox) async -> ImageResult {
        // The fetcher reads the request's own policy, so the loader's default goes into it.
        let request = request.priority(box.priority)
            .diskCachePolicy(effectivePolicy(request.diskCachePolicy, default: defaultDiskCachePolicy))
            .networkCachePolicy(effectivePolicy(request.networkCachePolicy, default: defaultNetworkCachePolicy))
        do {
            try Task.checkCancellation()

            let options = DecodeOptions(
                size: size,
                scale: request.scale,
                precision: request.precision,
                allowHardware: request.allowHardware,
                request: request
            )
            var data = request.data
            for mapper in components.mappers {
                if let mapped = mapper.map(data, options: options) { data = mapped }
            }
            let keyerKey = components.keyers.compactMap { $0.key(for: data, options: options) }.first
            let transformKeys = request.transformations.map(\.cacheKey).joined(separator: "+")
            let mck: MemoryCacheKey?
            if let explicit = request.memoryCacheKey {
                mck = explicit
            } else if let keyerKey {
                mck = Self.memoryKey(keyerKey, transforms: transformKeys, size: size)
            } else {
                mck = nil
            }
            let dck = request.diskCacheKey ?? keyerKey
            let memoryPolicy = effectivePolicy(request.memoryCachePolicy, default: defaultMemoryCachePolicy)

            // Re-check the memory cache to close the lookup/coalesce race.
            if memoryPolicy.readEnabled, let mck, let cache = memoryCache, let entry = cache[mck],
               mck.extras[Self.sizeExtra] != nil || entry.isLargeEnough(for: size, scale: request.scale, precision: request.precision) {
                return .success(SuccessResult(
                    image: entry.image,
                    request: request,
                    dataSource: .memoryCache,
                    memoryCacheKey: mck,
                    diskCacheKey: dck,
                    isSampled: entry.isSampled,
                    isPlaceholderCached: true
                ))
            }

            guard let fetcher = components.fetcherFactories.lazy.compactMap({ $0.create(data: data, options: options, imageLoader: self) }).first else {
                throw TileError.noFetcher("\(data)")
            }
            let fetchResult = try await fetchSemaphore.withPermit(priority: box.priority.rawValue) {
                try await fetcher.fetch()
            }

            var image: any TileImage
            var isSampled = false
            var dataSource: DataSource
            switch fetchResult {
            case .image(let fetched, let sampled, let source):
                image = fetched
                isSampled = sampled
                dataSource = source
            case .source(let source, _, let origin):
                guard let decoder = components.decoderFactories.lazy.compactMap({ $0.create(source: source, options: options) }).first else {
                    throw TileError.noDecoder("\(source)")
                }
                let decoded = try await decodeSemaphore.withPermit(priority: box.priority.rawValue) {
                    try await decoder.decode()
                }
                image = decoded.image
                isSampled = decoded.isSampled
                dataSource = origin
            }

            var bitmap = request.transformations.isEmpty ? nil : image.toBitmapImage()
            for transformation in request.transformations {
                if let current = bitmap {
                    bitmap = try await transformation.transform(current, size: size)
                }
            }
            let finalImage: any TileImage = bitmap ?? image

            if memoryPolicy.writeEnabled, finalImage.isShareable, let mck, let cache = memoryCache {
                cache[mck] = MemoryCacheEntry(image: finalImage, extras: isSampled ? [MemoryCacheEntry.sampledKey: "1"] : [:])
            }
            return .success(SuccessResult(
                image: finalImage,
                request: request,
                dataSource: dataSource,
                memoryCacheKey: mck,
                diskCacheKey: dck,
                isSampled: isSampled,
                isPlaceholderCached: false
            ))
        } catch is CancellationError {
            return .failure(ErrorResult(image: nil, request: request, error: TileError.cancelled))
        } catch let error as TileError {
            return .failure(ErrorResult(image: nil, request: request, error: error))
        } catch {
            return .failure(ErrorResult(image: nil, request: request, error: error))
        }
    }

    /// Maps request data and computes cache keys.
    private func cacheKeys(
        for request: ImageRequest,
        size: ImageSize
    ) -> (mck: MemoryCacheKey?, dck: String?, keyerKey: String?, data: ImageData) {
        let options = DecodeOptions(
            size: size,
            scale: request.scale,
            precision: request.precision,
            allowHardware: request.allowHardware,
            request: request
        )
        var data = request.data
        for mapper in components.mappers {
            if let mapped = mapper.map(data, options: options) { data = mapped }
        }
        let keyerKey = components.keyers.compactMap { $0.key(for: data, options: options) }.first
        let transformKeys = request.transformations.map(\.cacheKey).joined(separator: "+")
        let mck: MemoryCacheKey?
        if let explicit = request.memoryCacheKey {
            mck = explicit
        } else if let keyerKey {
            mck = Self.memoryKey(keyerKey, transforms: transformKeys, size: size)
        } else {
            mck = nil
        }
        return (mck, request.diskCacheKey ?? keyerKey, keyerKey, data)
    }
}

// MARK: - Builder

/// Assembles a `RealImageLoader` with bounded fetch/decode concurrency,
/// cache backends, and pipeline components.
public final class ImageLoaderBuilder {
    public var memoryCache: (any MemoryCache)?
    public var diskCache: (any DiskCache)?
    public var components: ComponentRegistry.Builder
    public var maxConcurrentFetches = 6
    public var maxConcurrentDecodes = 4
    public var defaultMemoryCachePolicy = CachePolicy.enabled
    public var defaultDiskCachePolicy = CachePolicy.enabled
    public var defaultNetworkCachePolicy = CachePolicy.enabled

    private var usesDefaultComponents = true
    private var platformDecoders: [any ImageDecoderFactory] = []
    private var platformFetchers: [any FetcherFactory] = []

    public init() {
        self.memoryCache = RealMemoryCache()
        self.components = ComponentRegistry.Builder()
    }

    @discardableResult
    public func memoryCache(_ cache: (any MemoryCache)?) -> ImageLoaderBuilder {
        self.memoryCache = cache
        return self
    }

    @discardableResult
    public func diskCache(_ cache: (any DiskCache)?) -> ImageLoaderBuilder {
        self.diskCache = cache
        return self
    }

    /// Adds a decoder that is asked before the built-in ones. Has no effect together with `components(_:)`.
    @discardableResult
    public func addDecoder(_ factory: any ImageDecoderFactory) -> ImageLoaderBuilder {
        platformDecoders.append(factory)
        return self
    }

    /// Adds a fetcher that is asked before the built-in ones. Has no effect together with `components(_:)`.
    @discardableResult
    public func addFetcher(_ factory: any FetcherFactory) -> ImageLoaderBuilder {
        platformFetchers.append(factory)
        return self
    }

    /// Replaces the default component set entirely.
    @discardableResult
    public func components(_ builder: ComponentRegistry.Builder) -> ImageLoaderBuilder {
        self.components = builder
        self.usesDefaultComponents = false
        return self
    }

    @discardableResult
    public func maxConcurrentFetches(_ value: Int) -> ImageLoaderBuilder {
        self.maxConcurrentFetches = value
        return self
    }

    @discardableResult
    public func maxConcurrentDecodes(_ value: Int) -> ImageLoaderBuilder {
        self.maxConcurrentDecodes = value
        return self
    }

    @discardableResult
    public func defaultMemoryCachePolicy(_ policy: CachePolicy) -> ImageLoaderBuilder {
        self.defaultMemoryCachePolicy = policy
        return self
    }

    @discardableResult
    public func defaultDiskCachePolicy(_ policy: CachePolicy) -> ImageLoaderBuilder {
        self.defaultDiskCachePolicy = policy
        return self
    }

    @discardableResult
    public func defaultNetworkCachePolicy(_ policy: CachePolicy) -> ImageLoaderBuilder {
        self.defaultNetworkCachePolicy = policy
        return self
    }

    /// Builds the loader. When no custom component registry was supplied,
    /// the built-in mappers, keyers, fetchers and decoders are installed.
    public func build() -> RealImageLoader {
        var registry = components
        if usesDefaultComponents {
            // After what the caller added to `components`, so that theirs are asked first.
            var builder = components
            for factory in platformFetchers { builder = builder.add(fetcherFactory: factory) }
            builder = builder
                .add(mapper: StringToURLMapper())
                .add(keyer: DefaultKeyer())
                .add(fetcherFactory: DataURIFetcherFactory())
                .add(fetcherFactory: DataFetcherFactory())
                .add(fetcherFactory: FileFetcherFactory())
                .addNetwork()
            for factory in platformDecoders { builder = builder.add(decoderFactory: factory) }
            #if canImport(ImageIO) && canImport(CoreGraphics)
            builder = builder.add(decoderFactory: ImageIODecoderFactory())
            #endif
            builder = builder
                .add(decoderFactory: PNGDecoderFactory())
                .add(decoderFactory: GIFDecoderFactory())
                .add(decoderFactory: BMPDecoderFactory())
                .add(decoderFactory: PPMDecoderFactory())
            registry = builder
        }
        return RealImageLoader(
            memoryCache: memoryCache,
            diskCache: diskCache,
            components: registry.build(),
            defaultMemoryCachePolicy: defaultMemoryCachePolicy,
            defaultDiskCachePolicy: defaultDiskCachePolicy,
            defaultNetworkCachePolicy: defaultNetworkCachePolicy,
            maxConcurrentFetches: maxConcurrentFetches,
            maxConcurrentDecodes: maxConcurrentDecodes
        )
    }
}
