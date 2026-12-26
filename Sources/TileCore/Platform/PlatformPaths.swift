#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif
#if TILE_NO_FOUNDATION && os(Linux)
import Glibc
#endif
#if os(Android)
import Android
#endif

/// Cross-platform default directories, used by the disk cache.
public enum PlatformPaths {
    /// Returns the default cache directory for the library, optionally
    /// appended with `subdirectory`.
    ///
    /// - Apple platforms: `<Caches>/Tile`
    /// - Linux: `$XDG_CACHE_HOME/Tile` or `~/.cache/Tile`
    /// - Android: `Tile` in the app's cache folder
    /// - Windows: `%LOCALAPPDATA%/Tile`
    /// - Fallback everywhere: `<temporaryDirectory>/Tile`
    ///
    /// The returned directory (and `subdirectory`) is created if missing.
    public static func defaultCacheDirectory(subdirectory: String? = nil) -> URL {
        let fileManager = FileManager.default
        let base: URL

        #if canImport(Darwin)
        if let caches = fileManager
            .urls(for: .cachesDirectory, in: .userDomainMask)
            .first {
            base = caches.appendingPathComponent("Tile", isDirectory: true)
        } else {
            base = fileManager.temporaryDirectory.appendingPathComponent("Tile", isDirectory: true)
        }
        #elseif TILE_NO_FOUNDATION && os(Android)
        base = fileManager.temporaryDirectory.appendingPathComponent("Tile", isDirectory: true)    // the app's cache folder
        #elseif os(Android)
        // An app has no HOME it may write to: its cache folder, found by the package the process is named after.
        let line = (try? Data(contentsOf: URL(fileURLWithPath: "/proc/self/cmdline"))) ?? Data()
        let package = String(decoding: line.prefix { $0 != 0 }, as: UTF8.self).split(separator: ":").first.map(String.init)
        if let package, package.contains(".") {
            base = URL(fileURLWithPath: "/data/user/\(getuid() / 100_000)/\(package)/cache", isDirectory: true)
                .appendingPathComponent("Tile", isDirectory: true)
        } else {
            base = fileManager.temporaryDirectory.appendingPathComponent("Tile", isDirectory: true)
        }
        #elseif os(Windows)
        if let localAppData = ProcessInfo.processInfo.environment["LOCALAPPDATA"], !localAppData.isEmpty {
            base = URL(fileURLWithPath: localAppData, isDirectory: true)
                .appendingPathComponent("Tile", isDirectory: true)
        } else {
            base = fileManager.temporaryDirectory.appendingPathComponent("Tile", isDirectory: true)
        }
        #else
        #if TILE_NO_FOUNDATION && os(Linux)
        // SwiftMultiplatformFoundation's ProcessInfo has no environment.
        var environment: [String: String] = [:]
        for name in ["XDG_CACHE_HOME", "HOME"] { if let value = getenv(name) { environment[name] = String(cString: value) } }
        #else
        let environment = ProcessInfo.processInfo.environment
        #endif
        if let xdgCache = environment["XDG_CACHE_HOME"], !xdgCache.isEmpty {
            base = URL(fileURLWithPath: xdgCache, isDirectory: true)
                .appendingPathComponent("Tile", isDirectory: true)
        } else if let home = environment["HOME"], !home.isEmpty {
            base = URL(fileURLWithPath: home, isDirectory: true)
                .appendingPathComponent(".cache", isDirectory: true)
                .appendingPathComponent("Tile", isDirectory: true)
        } else {
            base = fileManager.temporaryDirectory.appendingPathComponent("Tile", isDirectory: true)
        }
        #endif

        let directory = subdirectory.map {
            base.appendingPathComponent($0, isDirectory: true)
        } ?? base

        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
