#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif
import TileCore

private final class SizeWaiter: @unchecked Sendable {
    private let lock = PlatformLock()
    private var continuation: CheckedContinuation<ImageSize, Never>?

    /// Stores the continuation. Returns `false` when the waiter has already
    /// been resumed (the caller must then resume the continuation itself).
    func store(_ continuation: CheckedContinuation<ImageSize, Never>) -> Bool {
        lock.withLock {
            guard self.continuation == nil else { return false }
            self.continuation = continuation
            return true
        }
    }

    /// Idempotent: resumes the stored continuation (if any) with `size`.
    func resume(_ size: ImageSize) {
        let continuation: CheckedContinuation<ImageSize, Never>? = lock.withLock {
            let pending = self.continuation
            self.continuation = nil
            return pending
        }
        continuation?.resume(returning: size)
    }
}

/// A `SizeResolver` whose size arrives asynchronously from layout
/// constraints (Coil 3's `ConstraintsSizeResolver`): `size()` suspends until
/// `setConstraints` supplies dimensions, and resolves to `.original` if the
/// awaiting task is cancelled first.
public final class ConstraintsSizeResolver: SizeResolver, @unchecked Sendable {
    private let lock = PlatformLock()
    private var resolvedSize: ImageSize?
    private var waiters: [SizeWaiter] = []

    /// Called on the thread of layout with each new size, before those who wait for it go on.
    var onSize: ((ImageSize) -> Void)?
    var currentSize: ImageSize? { lock.withLock { resolvedSize } }

    public init() {}

    /// Resolves the size and wakes every awaiting `size()` call.
    public func setConstraints(width: Int?, height: Int?) {
        let size = ImageSize(
            width: width.map(Dimension.pixels) ?? .undefined,
            height: height.map(Dimension.pixels) ?? .undefined
        )
        let isNew = lock.withLock {
            guard resolvedSize != size else { return false }
            resolvedSize = size
            return true
        }
        if isNew { onSize?(size) }
        let pending: [SizeWaiter] = lock.withLock {
            let pending = waiters
            waiters.removeAll()
            return pending
        }
        for waiter in pending {
            waiter.resume(size)
        }
    }

    public func size() async -> ImageSize {
        lock.lock()
        if let resolvedSize {
            lock.unlock()
            return resolvedSize
        }
        lock.unlock()

        if Task.isCancelled { return .original }

        let waiter = SizeWaiter()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<ImageSize, Never>) in
                var early: ImageSize?
                self.lock.lock()
                if let resolved = self.resolvedSize {
                    early = resolved
                } else if Task.isCancelled {
                    early = .original
                }
                self.lock.unlock()

                if let early {
                    continuation.resume(returning: early)
                } else if waiter.store(continuation) {
                    self.lock.withLock { self.waiters.append(waiter) }
                } else {
                    // Already resumed by cancellation: fall back to .original.
                    continuation.resume(returning: .original)
                }
            }
        } onCancel: {
            waiter.resume(.original)
        }
    }
}
