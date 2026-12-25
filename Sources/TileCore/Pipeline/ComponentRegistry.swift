#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif

/// Rewrites request data before cache-key computation (Coil 3 `Mapper`).
/// Return `nil` to pass the data through untouched.
public protocol Mapper: Sendable {
    func map(_ data: ImageData, options: DecodeOptions) -> ImageData?
}

/// Produces a stable cache key for mapped request data. The first keyer
/// returning a non-`nil` key wins.
public protocol Keyer: Sendable {
    func key(for data: ImageData, options: DecodeOptions) -> String?
}

/// The outcome of a fetch: either raw source bytes for the decoder stage,
/// or a fully materialized image that skips decoding.
public enum FetchResult: Sendable {
    case source(ImageSource, mimeType: String?, dataSource: DataSource)
    case image(any TileImage, isSampled: Bool, dataSource: DataSource)
}

/// A single unit of data retrieval (file read, data URI, network, ...).
public protocol Fetcher: Sendable {
    func fetch() async throws -> FetchResult
}

/// Creates a `Fetcher` for request data it understands, otherwise `nil`.
public protocol FetcherFactory: Sendable {
    func create(
        data: ImageData,
        options: DecodeOptions,
        imageLoader: any ImageLoader
    ) -> (any Fetcher)?
}

/// A pipeline stage wrapping (and optionally rewriting) the rest of the
/// chain. User interceptors run before the engine interceptor.
public protocol Interceptor: Sendable {
    func intercept(_ chain: any InterceptorChain) async -> ImageResult
}

/// The chain an `Interceptor` observes and advances via `proceed()`.
public protocol InterceptorChain: Sendable {
    var request: ImageRequest { get }
    var size: ImageSize { get }
    func withRequest(_ request: ImageRequest) -> any InterceptorChain
    func withSize(_ size: ImageSize) -> any InterceptorChain
    func proceed() async -> ImageResult
}

/// The immutable set of pipeline components an `ImageLoader` runs with.
public struct ComponentRegistry: Sendable {
    public let interceptors: [any Interceptor]
    public let mappers: [any Mapper]
    public let keyers: [any Keyer]
    public let fetcherFactories: [any FetcherFactory]
    public let decoderFactories: [any ImageDecoderFactory]

    public init(
        interceptors: [any Interceptor],
        mappers: [any Mapper],
        keyers: [any Keyer],
        fetcherFactories: [any FetcherFactory],
        decoderFactories: [any ImageDecoderFactory]
    ) {
        self.interceptors = interceptors
        self.mappers = mappers
        self.keyers = keyers
        self.fetcherFactories = fetcherFactories
        self.decoderFactories = decoderFactories
    }

    /// Starts assembling a new registry.
    public static func newBuilder() -> Builder { Builder() }

    /// Accumulates components in registration order; the first component
    /// that matches a request wins.
    public struct Builder {
        private var interceptors: [any Interceptor] = []
        private var mappers: [any Mapper] = []
        private var keyers: [any Keyer] = []
        private var fetcherFactories: [any FetcherFactory] = []
        private var decoderFactories: [any ImageDecoderFactory] = []

        public init() {}

        /// Adds an interceptor, returning the advanced builder so calls chain.
        public func add(interceptor: any Interceptor) -> Builder {
            var copy = self
            copy.interceptors.append(interceptor)
            return copy
        }

        public func add(mapper: any Mapper) -> Builder {
            var copy = self
            copy.mappers.append(mapper)
            return copy
        }

        public func add(keyer: any Keyer) -> Builder {
            var copy = self
            copy.keyers.append(keyer)
            return copy
        }

        public func add(fetcherFactory: any FetcherFactory) -> Builder {
            var copy = self
            copy.fetcherFactories.append(fetcherFactory)
            return copy
        }

        public func add(decoderFactory: any ImageDecoderFactory) -> Builder {
            var copy = self
            copy.decoderFactories.append(decoderFactory)
            return copy
        }

        /// Finalizes the registry.
        public func build() -> ComponentRegistry {
            ComponentRegistry(
                interceptors: interceptors,
                mappers: mappers,
                keyers: keyers,
                fetcherFactories: fetcherFactories,
                decoderFactories: decoderFactories
            )
        }
    }
}

/// Concrete chain handed to `Interceptor`s. Immutable; every `with…`
/// returns an advanced copy.
final class RealInterceptorChain: InterceptorChain {
    let request: ImageRequest
    let size: ImageSize
    let index: Int
    let interceptors: [any Interceptor]
    let engine: any Interceptor
    let sizeGiven: Bool

    init(
        request: ImageRequest,
        size: ImageSize,
        index: Int,
        interceptors: [any Interceptor],
        engine: any Interceptor,
        sizeGiven: Bool = false
    ) {
        self.request = request
        self.size = size
        self.index = index
        self.interceptors = interceptors
        self.engine = engine
        self.sizeGiven = sizeGiven
    }

    public func withRequest(_ request: ImageRequest) -> any InterceptorChain {
        RealInterceptorChain(
            request: request,
            size: size,
            index: index,
            interceptors: interceptors,
            engine: engine,
            sizeGiven: sizeGiven
        )
    }

    public func withSize(_ size: ImageSize) -> any InterceptorChain {
        RealInterceptorChain(
            request: request,
            size: size,
            index: index,
            interceptors: interceptors,
            engine: engine,
            sizeGiven: true
        )
    }

    public func proceed() async -> ImageResult {
        if index < interceptors.count {
            return await interceptors[index].intercept(next())
        }
        // Terminal stage: run the engine. The engine never calls `proceed`.
        return await engine.intercept(self)
    }

    private func next() -> RealInterceptorChain {
        RealInterceptorChain(
            request: request,
            size: size,
            index: index + 1,
            interceptors: interceptors,
            engine: engine,
            sizeGiven: sizeGiven
        )
    }
}
