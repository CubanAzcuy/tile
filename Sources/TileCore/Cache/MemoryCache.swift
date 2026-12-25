#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif

/// Identity of an entry in the memory cache: a logical key plus optional
/// string extras that further disambiguate it.
public struct MemoryCacheKey: Hashable, Sendable {
    public var key: String
    public var extras: [String: String]

    public init(key: String, extras: [String: String] = [:]) {
        self.key = key
        self.extras = extras
    }
}

/// A value stored in the memory cache.
public struct MemoryCacheEntry: Sendable {
    public let image: any TileImage
    public var extras: [String: String]

    public init(image: any TileImage, extras: [String: String] = [:]) {
        self.image = image
        self.extras = extras
    }

    /// The image's memory footprint, used for cache accounting.
    public var byteCount: Int { image.byteCount }

    static let sampledKey = "tile.sampled"
    /// Whether the image was made smaller than its source while decoding.
    var isSampled: Bool { extras[Self.sampledKey] != nil }

    /// Coil's `MemoryCacheService.isCacheValueValid`: a thumbnail must not be stretched to fill a larger request.
    func isLargeEnough(for size: ImageSize, scale: Scale, precision: Precision) -> Bool {
        guard isSampled else { return true }
        guard let wanted = BitmapResampler.resolvedSize(for: size, sourceWidth: image.width, sourceHeight: image.height, scale: scale, precision: precision),
              let w = wanted.width.pixelValue, let h = wanted.height.pixelValue else { return false }
        return w <= image.width + 1 && h <= image.height + 1        // one pixel for rounding
    }
}

/// A two-tier memory cache: strong LRU plus weak references.
public protocol MemoryCache: AnyObject, Sendable {
    /// Reads (promoting on LRU) or stores an entry. Setting `nil` removes it.
    subscript(key: MemoryCacheKey) -> MemoryCacheEntry? { get set }
    /// Current strong-tier footprint in bytes.
    var size: Int { get }
    /// Maximum strong-tier footprint in bytes.
    var maxSize: Int { get }
    /// All keys currently held (strong tier plus live weak entries).
    var keys: Set<MemoryCacheKey> { get }
    /// Removes `key` from both tiers. Returns whether anything was removed.
    func remove(_ key: MemoryCacheKey) -> Bool
    /// Drops everything from both tiers.
    func clear()
    /// Evicts least-recently-used entries (into the weak tier) until the
    /// strong tier is at or below `targetSize` bytes.
    func trimToSize(_ targetSize: Int)
}

/// Strong LRU cache with a byte budget and a secondary weak-reference tier.
///
/// When the strong tier overflows, evicted entries are demoted to the weak
/// tier instead of being destroyed; if the image is still referenced
/// elsewhere in the app, a subsequent lookup resurrects it into the strong
/// tier. Dead weak entries are purged lazily every few operations.
/// Thread-safe via `PlatformLock`.
public final class RealMemoryCache: MemoryCache, @unchecked Sendable {
    /// How many operations run between dead-weak-entry sweeps.
    private static let cleanupInterval = 32

    private final class Node {
        let key: MemoryCacheKey
        var entry: MemoryCacheEntry
        var byteCount: Int
        /// Weak: neighbours that hold each other would never be freed.
        weak var prev: Node?
        var next: Node?

        init(key: MemoryCacheKey, entry: MemoryCacheEntry) {
            self.key = key
            self.entry = entry
            self.byteCount = entry.byteCount
        }
    }

    private final class WeakNode {
        weak var image: (any TileImage)?
        let extras: [String: String]
        let byteCount: Int

        init(entry: MemoryCacheEntry) {
            self.image = entry.image
            self.extras = entry.extras
            self.byteCount = entry.byteCount
        }
    }

    private let lock = PlatformLock()
    private let maxSizeValue: Int
    private var strongSize = 0
    private var strong: [MemoryCacheKey: Node] = [:]
    private var head: Node?
    private var tail: Node?
    private var weak: [MemoryCacheKey: WeakNode] = [:]
    private var operationsSinceCleanup = 0
    #if canImport(Darwin)
    private var pressure: (any DispatchSourceMemoryPressure)?
    deinit { pressure?.cancel() }
    #endif

    /// - Parameter maxSize: Byte budget of the strong tier.
    public init(maxSize: Int = 64 * 1024 * 1024) {
        self.maxSizeValue = maxSize
        #if canImport(Darwin)
        // What the system asks of an app short of memory: half of it when it warns, all when it is about to end apps.
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        pressure.setEventHandler { [weak self, weak pressure] in
            guard let self, let event = pressure?.data else { return }
            self.trimToSize(event.contains(.critical) ? 0 : self.maxSizeValue / 2)
        }
        pressure.activate()
        self.pressure = pressure
        #endif
    }

    public var maxSize: Int { maxSizeValue }

    public var size: Int {
        lock.withLock { strongSize }
    }

    public var keys: Set<MemoryCacheKey> {
        lock.withLock {
            var result = Set(strong.keys)
            for (key, node) in weak where node.image != nil {
                result.insert(key)
            }
            return result
        }
    }

    public subscript(key: MemoryCacheKey) -> MemoryCacheEntry? {
        get { get(key) }
        set {
            if let newValue {
                put(key, entry: newValue)
            } else {
                _ = remove(key)
            }
        }
    }

    private func get(_ key: MemoryCacheKey) -> MemoryCacheEntry? {
        lock.withLock {
            if let node = strong[key] {
                moveToFront(node)
                return node.entry
            }
            guard let weakNode = weak[key] else { return nil }
            if let image = weakNode.image {
                // Resurrect into the strong tier.
                let entry = MemoryCacheEntry(image: image, extras: weakNode.extras)
                // One larger than the whole budget stays weak.
                guard weakNode.byteCount <= maxSizeValue else { return entry }
                weak[key] = nil
                insertNode(Node(key: key, entry: entry))
                strongSize += weakNode.byteCount
                trimToSizeLocked(maxSizeValue)
                return entry
            }
            // Dead reference: drop and count the operation toward cleanup.
            weak[key] = nil
            operationsSinceCleanup += 1
            maybeCleanupLocked()
            return nil
        }
    }

    private func put(_ key: MemoryCacheKey, entry: MemoryCacheEntry) {
        lock.withLock {
            // One picture larger than the whole budget is not held here, or it would push out every other (Coil): weakly, while in use.
            if entry.byteCount > maxSizeValue {
                if let node = strong[key] { unlink(node); strongSize -= node.byteCount; strong[key] = nil }
                weak[key] = WeakNode(entry: entry)
                return
            }
            if let node = strong[key] {
                strongSize += entry.byteCount - node.byteCount
                node.entry = entry
                node.byteCount = entry.byteCount
                moveToFront(node)
            } else {
                insertNode(Node(key: key, entry: entry))
                strongSize += entry.byteCount
            }
            // A live store supersedes any weak entry.
            weak[key] = nil
            trimToSizeLocked(maxSizeValue)
        }
    }

    public func remove(_ key: MemoryCacheKey) -> Bool {
        lock.withLock {
            var removed = false
            if let node = strong[key] {
                unlink(node)
                strongSize -= node.byteCount
                strong[key] = nil
                removed = true
            }
            if weak[key] != nil {
                weak[key] = nil
                removed = true
            }
            return removed
        }
    }

    public func clear() {
        lock.withLock {
            strong.removeAll()
            weak.removeAll()
            head = nil
            tail = nil
            strongSize = 0
        }
    }

    public func trimToSize(_ targetSize: Int) {
        lock.withLock { trimToSizeLocked(targetSize) }
    }

    // MARK: - Internals (all require `lock` held)

    private func trimToSizeLocked(_ targetSize: Int) {
        while strongSize > targetSize, let oldest = tail {
            unlink(oldest)
            strong[oldest.key] = nil
            strongSize -= oldest.byteCount
            // Demote to the weak tier instead of dropping outright.
            weak[oldest.key] = WeakNode(entry: oldest.entry)
        }
        operationsSinceCleanup += 1
        maybeCleanupLocked()
    }

    private func maybeCleanupLocked() {
        guard operationsSinceCleanup >= Self.cleanupInterval else { return }
        operationsSinceCleanup = 0
        weak = weak.filter { $0.value.image != nil }
    }

    private func insertNode(_ node: Node) {
        node.next = head
        head?.prev = node
        head = node
        if tail == nil { tail = node }
        strong[node.key] = node
    }

    private func unlink(_ node: Node) {
        node.prev.map { $0.next = node.next }
        node.next.map { $0.prev = node.prev }
        if head === node { head = node.next }
        if tail === node { tail = node.prev }
        node.prev = nil
        node.next = nil
    }

    private func moveToFront(_ node: Node) {
        guard head !== node else { return }
        unlink(node)
        insertNode(node)
    }
}
