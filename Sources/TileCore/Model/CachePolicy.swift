#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif

/// Tri-state cache policy (read / write) applied to each cache layer.
public enum CachePolicy: String, Sendable, Hashable, CaseIterable {
    /// Read and write.
    case enabled
    /// Read only; do not populate the cache.
    case readOnly
    /// Write only; skip reads.
    case writeOnly
    /// Neither read nor write.
    case disabled

    public var readEnabled: Bool {
        self == .enabled || self == .readOnly
    }

    public var writeEnabled: Bool {
        self == .enabled || self == .writeOnly
    }
}

/// Where a successfully loaded result came from.
public enum DataSource: String, Sendable, Hashable, CaseIterable {
    case memoryCache
    case memory
    case disk
    case network
}

/// Scheduling priority of a request. Higher raw values run first.
public enum RequestPriority: Int, Sendable, Hashable, Comparable, CaseIterable {
    case veryLow = 0
    case low = 1
    case normal = 2
    case high = 3
    case veryHigh = 4

    public static func < (lhs: RequestPriority, rhs: RequestPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}
