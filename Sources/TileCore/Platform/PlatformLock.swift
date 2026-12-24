#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif

#if canImport(Darwin)
import os
#elseif os(Windows)
import WinSDK
#elseif canImport(Android)
import Android
#elseif canImport(Musl)
import Musl
#else
import Glibc
#endif

/// A value-type-friendly mutual exclusion primitive that uses the best lock
/// available on the current platform:
///
/// - Apple platforms: `os_unfair_lock`
/// - Windows: `SRWLOCK` (exclusive acquisition)
/// - Linux / Android / other POSIX: `pthread_mutex_t`
///
/// The lock is stored inside the class instance's stable memory, as required
/// by `os_unfair_lock`. Prefer `withLock(_:)` over manual `lock()`/`unlock()`.
public final class PlatformLock: @unchecked Sendable {
    #if canImport(Darwin)
    private var unfairLock = os_unfair_lock_s()
    #elseif os(Windows)
    private var srwLock = SRWLOCK()
    #else
    private var mutex = pthread_mutex_t()
    #endif

    public init() {
        #if !canImport(Darwin) && !os(Windows)
        let result = pthread_mutex_init(&mutex, nil)
        precondition(result == 0, "pthread_mutex_init failed")
        #endif
    }

    #if !canImport(Darwin) && !os(Windows)
    deinit {
        pthread_mutex_destroy(&mutex)
    }
    #endif

    public func lock() {
        #if canImport(Darwin)
        os_unfair_lock_lock(&unfairLock)
        #elseif os(Windows)
        AcquireSRWLockExclusive(&srwLock)
        #else
        pthread_mutex_lock(&mutex)
        #endif
    }

    public func unlock() {
        #if canImport(Darwin)
        os_unfair_lock_unlock(&unfairLock)
        #elseif os(Windows)
        ReleaseSRWLockExclusive(&srwLock)
        #else
        pthread_mutex_unlock(&mutex)
        #endif
    }

    /// Runs `body` while holding the lock.
    @inlinable
    public func withLock<R>(_ body: () throws -> R) rethrows -> R {
        lock()
        defer { unlock() }
        return try body()
    }
}
