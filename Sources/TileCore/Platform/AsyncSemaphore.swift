#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif

/// An async counting semaphore with waiters by priority, FIFO among equals, and cancellation support.
///
/// `wait()` throws `CancellationError` as soon as the waiting task is
/// cancelled, releasing its queued slot. Permits are handed off directly to
/// the front waiter on `signal()` (no thundering herd, strict FIFO fairness).
public final class AsyncSemaphore: @unchecked Sendable {
    /// All mutable state is guarded by `AsyncSemaphore.lock`.
    private final class Waiter: @unchecked Sendable {
        var continuation: CheckedContinuation<Void, Error>?
        var cancelled = false
        let priority: Int

        init(priority: Int) { self.priority = priority }
    }

    private let lock = PlatformLock()
    private var available: Int
    private var waiters: [Waiter] = []

    /// Creates a semaphore holding `permits` initial permits.
    /// - Precondition: `permits >= 0`.
    public init(permits: Int) {
        precondition(permits >= 0, "AsyncSemaphore requires a non-negative permit count")
        self.available = permits
    }

    /// Acquires a permit, suspending until one is available.
    ///
    /// - Parameter priority: a waiter of a higher one is woken first.
    /// - Throws: `CancellationError` if the task is cancelled while waiting.
    public func wait(priority: Int = 0) async throws {
        try Task.checkCancellation()

        // Fast path: no queued waiters and a free permit.
        let fastAcquired: Bool = lock.withLock {
            if waiters.isEmpty && available > 0 {
                available -= 1
                return true
            }
            return false
        }
        if fastAcquired { return }

        let waiter = Waiter(priority: priority)

        // All waiter bookkeeping happens inside the continuation body so it is
        // atomically ordered against the cancellation handler via `lock`.
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let resumeNow: Result<Void, Error>? = lock.withLock {
                    if waiter.cancelled {
                        // onCancel ran before this body: don't enqueue, fail now.
                        return .failure(CancellationError())
                    }
                    // A permit may have come back since the fast path looked; nobody would wake us for it.
                    if waiters.isEmpty && available > 0 {
                        available -= 1
                        return .success(())
                    }
                    waiter.continuation = continuation
                    waiters.append(waiter)
                    return nil
                }
                if let resumeNow { continuation.resume(with: resumeNow) }
            }
        } onCancel: {
            let toResume: CheckedContinuation<Void, Error>? = self.lock.withLock {
                waiter.cancelled = true
                if let index = self.waiters.firstIndex(where: { $0 === waiter }) {
                    self.waiters.remove(at: index)
                }
                let continuation = waiter.continuation
                waiter.continuation = nil
                return continuation
            }
            toResume?.resume(throwing: CancellationError())
        }
    }

    /// Releases a permit, waking the first waiter of the highest priority, if any.
    public func signal() {
        let toResume: CheckedContinuation<Void, Error>? = lock.withLock {
            if !waiters.isEmpty {
                var index = 0
                for i in 1..<max(1, waiters.count) where waiters[i].priority > waiters[index].priority { index = i }
                let first = waiters.remove(at: index)
                let continuation = first.continuation
                first.continuation = nil
                return continuation
            }
            available += 1
            return nil
        }
        // The continuation was detached from the waiter under the lock, so it
        // can no longer be observed (or resumed) by a concurrent cancel.
        toResume?.resume(returning: ())
    }

    /// Acquires a permit, runs `body`, and releases the permit afterwards
    /// (also on cancellation or error).
    ///
    /// - Note: re-entrant acquisition from within `body` deadlocks, as with
    ///   any non-reentrant semaphore.
    public func withPermit<T>(priority: Int = 0, _ body: () async throws -> T) async throws -> T {
        try await wait(priority: priority)
        do {
            let result = try await body()
            signal()
            return result
        } catch {
            signal()
            throw error
        }
    }
}
