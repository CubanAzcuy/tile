#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif
import TileCore
import SwiftMultiplatformRuntime

/// Thread-safe global default image loader (Coil 3's `SingletonImageLoader`).
///
/// `get()` lazily builds a plain `RealImageLoader` the first time it is
/// called; `set(_:)` installs an explicit loader, `setSafe(_:)` installs one
/// only if none is set, and `reset()` drops the current loader so the next
/// `get()` builds a fresh default.
public enum SingletonImageLoader {
    private final class Box: @unchecked Sendable {
        let lock = PlatformLock()
        var loader: (any ImageLoader)?
    }

    private static let box = Box()

    /// The global loader, building and installing a default one if needed.
    public static func get() -> any ImageLoader {
        box.lock.withLock {
            if let loader = box.loader { return loader }
            let created = ImageLoaderBuilder().platformDefaults().build()
            box.loader = created
            return created
        }
    }

    /// Replaces the global loader. Thread-safe.
    public static func set(_ loader: any ImageLoader) {
        box.lock.withLock {
            box.loader = loader
        }
    }

    /// Installs `factory()` only when no loader has been set or built yet.
    /// Returns `true` when the factory ran and its loader was installed.
    @discardableResult
    public static func setSafe(_ factory: () -> any ImageLoader) -> Bool {
        box.lock.withLock {
            if box.loader != nil { return false }
            box.loader = factory()
            return true
        }
    }

    /// Drops the global loader; the next `get()` builds a fresh default.
    public static func reset() {
        box.lock.withLock {
            box.loader = nil
        }
    }
}

public extension ImageLoaderBuilder {
    /// What an app on this platform wants by default: a disk cache in the app's cache folder, unless it has one, and on
    /// Android the system's decoders (JPEG, WebP, HEIF, AVIF) and a fetcher for `content:`, resources and assets.
    @discardableResult
    func platformDefaults() -> ImageLoaderBuilder {
        #if os(Android) || os(Linux)
        addDecoder(AndroidImageDecoderFactory())
        #if os(Android)
        addFetcher(AndroidContentFetcherFactory())
        #endif
        if diskCache == nil, let folder = androidCacheFolder() {
            diskCache(RealDiskCache(directory: folder.appendingPathComponent("tile_images")))
        }
        #else
        if diskCache == nil {
            diskCache(RealDiskCache(directory: PlatformPaths.defaultCacheDirectory(subdirectory: "tile_images")))
        }
        #endif
        return self
    }
}

/// The `ImageLoader` used when a composable does not receive one explicitly.
public nonisolated(unsafe) let LocalImageLoader: CompositionLocal<any ImageLoader> = staticCompositionLocalWithComputedDefaultOf { _ in
    SingletonImageLoader.get()          // asked each time: `SingletonImageLoader.set` may come after the first read
}
