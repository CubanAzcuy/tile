#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif

/// Type-safe key identifying an entry in `Extras`.
///
/// Create shared instances (e.g. `static let`) and use them as stable keys.
/// Keys are compared by name; avoid reusing a name for different value types.
public struct ExtraKey<Value: Sendable & Hashable>: Hashable, Sendable {
    public let name: String

    public init(_ name: String) {
        self.name = name
    }
}

/// A type-erased wrapper over any `Sendable & Hashable` value, with correct
/// equality/hashing via `AnyHashable`.
public struct AnySendableHashable: @unchecked Sendable, Hashable {
    /// The original value.
    public let base: any Sendable & Hashable

    private let erased: AnyHashable

    public init(_ base: any Sendable & Hashable) {
        self.base = base
        self.erased = AnyHashable(base)
    }

    public static func == (lhs: AnySendableHashable, rhs: AnySendableHashable) -> Bool {
        lhs.erased == rhs.erased
    }

    public func hash(into hasher: inout Hasher) {
        erased.hash(into: &hasher)
    }
}

/// Type-safe metadata attached to requests, results and cache entries
/// (Coil 3 `Extras` pattern).
public struct Extras: Sendable, Hashable {
    private var storage: [String: AnySendableHashable] = [:]

    public init() {}

    public init(_ storage: [String: AnySendableHashable]) {
        self.storage = storage
    }

    /// Typed access. Setting `nil` removes the entry.
    public subscript<Value: Sendable & Hashable>(key: ExtraKey<Value>) -> Value? {
        get { storage[key.name]?.base as? Value }
        set {
            if let newValue {
                storage[key.name] = AnySendableHashable(newValue)
            } else {
                storage[key.name] = nil
            }
        }
    }

    /// Removes all entries.
    public mutating func removeAll() {
        storage.removeAll()
    }

    public var isEmpty: Bool { storage.isEmpty }
    public var count: Int { storage.count }
    public var names: [String] { Array(storage.keys) }
}
