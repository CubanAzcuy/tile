#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif

/// A read-only handle on a cached entry. Snapshots are reference counted:
/// while any snapshot is open the entry cannot be edited or evicted.
public final class DiskCacheSnapshot: @unchecked Sendable {
    public let dataURL: URL
    public let metadataURL: URL

    private let lock = PlatformLock()
    private let onClose: @Sendable () -> Void
    private var closed = false

    init(dataURL: URL, metadataURL: URL, onClose: @escaping @Sendable () -> Void) {
        self.dataURL = dataURL
        self.metadataURL = metadataURL
        self.onClose = onClose
    }

    deinit {
        close()
    }

    /// The cached payload bytes.
    public func readData() throws -> Data {
        try Data(contentsOf: dataURL)
    }

    /// The optional sidecar metadata bytes (`nil` when absent).
    public func readMetadata() throws -> Data? {
        guard FileManager.default.fileExists(atPath: metadataURL.path) else { return nil }
        return try Data(contentsOf: metadataURL)
    }

    /// Releases the entry for editing/eviction. Idempotent; also invoked on
    /// deinit for convenience.
    public func close() {
        let shouldClose: Bool = lock.withLock {
            defer { closed = true }
            return !closed
        }
        if shouldClose { onClose() }
    }
}

/// A transactional writer for a single cache key. While an editor is open
/// for a key, further editors for that key return `nil`.
public final class DiskCacheEditor: @unchecked Sendable {
    public let dataURL: URL
    public let metadataURL: URL

    private let directory: URL
    private let hashName: String
    private let onFinish: @Sendable (_ dataBytes: Int64, _ metadataBytes: Int64, _ committed: Bool) -> Void
    private let onCommitAndOpenSnapshot: @Sendable () -> DiskCacheSnapshot?
    private let lock = PlatformLock()
    private var wroteData = false
    private var wroteMetadata = false
    private var dataBytes: Int64 = 0
    private var metadataBytes: Int64 = 0
    private var finished = false

    deinit {
        // Let go without `commit` or `abort`, or after a commit that threw: the key would stay locked for the cache's life.
        if !lock.withLock({ finished }) { abort() }
    }

    init(
        directory: URL,
        hashName: String,
        onFinish: @escaping @Sendable (Int64, Int64, Bool) -> Void,
        onCommitAndOpenSnapshot: @escaping @Sendable () -> DiskCacheSnapshot?,
        stored: (data: Int64, metadata: Int64) = (0, 0)
    ) {
        self.directory = directory
        self.hashName = hashName
        (self.dataBytes, self.metadataBytes) = stored
        self.onFinish = onFinish
        self.onCommitAndOpenSnapshot = onCommitAndOpenSnapshot
        self.dataURL = directory.appendingPathComponent("\(hashName).0")
        self.metadataURL = directory.appendingPathComponent("\(hashName).1")
    }

    private var temporaryDataURL: URL {
        directory.appendingPathComponent("\(hashName).0.tmp")
    }

    private var temporaryMetadataURL: URL {
        directory.appendingPathComponent("\(hashName).1.tmp")
    }

    /// Buffers the payload to a temporary file; it becomes visible on
    /// `commit()` (Foundation's `.atomic` write = temp + rename).
    public func writeData(_ data: Data) throws {
        try data.write(to: temporaryDataURL, options: [.atomic])
        lock.withLock {
            wroteData = true
            dataBytes = Int64(data.count)
        }
    }

    /// Buffers the metadata to a temporary file; visible on `commit()`.
    public func writeMetadata(_ data: Data) throws {
        try data.write(to: temporaryMetadataURL, options: [.atomic])
        lock.withLock {
            wroteMetadata = true
            metadataBytes = Int64(data.count)
        }
    }

    /// Takes a finished file as the payload, as `writeData` does with bytes.
    func moveData(from file: URL) throws {
        let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size]
        try? FileManager.default.removeItem(at: temporaryDataURL)
        try FileManager.default.moveItem(at: file, to: temporaryDataURL)
        lock.withLock {
            wroteData = true
            #if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
            dataBytes = size as? Int64 ?? 0
            #else
            dataBytes = (size as? NSNumber)?.int64Value ?? 0
            #endif
        }
    }

    /// Atomically installs the buffered files and updates the cache.
    public func commit() throws {
        let (data, metadata): (Bool, Bool) = lock.withLock { (wroteData, wroteMetadata) }
        let fileManager = FileManager.default

        if data {
            // What is known of the old body goes first: cut off between the two moves, an entry has none rather than a wrong one.
            if fileManager.fileExists(atPath: metadataURL.path) { try fileManager.removeItem(at: metadataURL) }
            try replace(temporaryDataURL, with: dataURL, fileManager: fileManager)
        }
        if metadata {
            try replace(temporaryMetadataURL, with: metadataURL, fileManager: fileManager)
        }

        let (dBytes, mBytes) = lock.withLock { (dataBytes, data && !metadata ? 0 : metadataBytes) }
        lock.withLock { finished = true }
        onFinish(dBytes, mBytes, true)
    }

    /// Commits and returns a snapshot of the freshly written entry.
    public func commitAndOpenSnapshot() throws -> DiskCacheSnapshot? {
        try commit()
        return onCommitAndOpenSnapshot()
    }

    /// Discards the buffered files; the previously committed entry (if any)
    /// stays intact.
    public func abort() {
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: temporaryDataURL)
        try? fileManager.removeItem(at: temporaryMetadataURL)
        // Once: a second `abort` must not unlock the editor that came after.
        if lock.withLock({ () -> Bool in let was = finished; finished = true; return was }) { return }
        onFinish(0, 0, false)
    }

    private func replace(_ source: URL, with destination: URL, fileManager: FileManager) throws {
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        try fileManager.moveItem(at: source, to: destination)
    }
}

/// A persistent, byte-budgeted, LRU-evicting disk cache with snapshot /
/// editor semantics (Okio-style, as in Coil 3).
public protocol DiskCache: AnyObject, Sendable {
    /// Root directory holding the cache files.
    var directory: URL { get }
    /// Maximum total size of data + metadata files, in bytes.
    var maxSize: Int64 { get }
    /// Current total size of data + metadata files, in bytes.
    var size: Int64 { get }
    /// Opens a read handle, or `nil` when the key is absent.
    func openSnapshot(key: String) throws -> DiskCacheSnapshot?
    /// Opens an exclusive writer, or `nil` when the key already has an open
    /// editor or snapshot.
    func openEditor(key: String) throws -> DiskCacheEditor?
    /// Removes the entry. Returns whether anything was removed.
    func remove(key: String) throws -> Bool
    /// Removes every entry.
    func clear() throws
}

/// The real `DiskCache`: SHA-256-hashed keys, `.0` (data) + `.1` (metadata)
/// file pairs, reference-counted snapshots, per-key exclusive editors and
/// LRU eviction by byte budget. State survives re-instantiation because the
/// directory is rescanned on first use.
public final class RealDiskCache: DiskCache, @unchecked Sendable {
    private struct Entry {
        var dataBytes: Int64 = 0
        var metadataBytes: Int64 = 0
        var lastAccess = Date()
        var refCount = 0
        var editorActive = false
        /// Cleared while it was being read: it goes with its last reader.
        var doomed = false
        /// Cleared while it was being written: what the editor commits is dropped, as with Coil's `evictAll`.
        var cleared = false
    }

    public let directory: URL
    public let maxSizeValue: Int64

    private let lock = PlatformLock()
    private var entries: [String: Entry] = [:]
    /// The bytes of `entries`, kept as they change: a full cache is not summed on every commit.
    private var total: Int64 = 0
    private var scanned = false

    /// - Parameters:
    ///   - directory: Cache directory (created if missing).
    ///   - maxSize: Byte budget; entries are LRU-evicted when exceeded.
    public init(directory: URL, maxSize: Int64 = 256 * 1024 * 1024) {
        self.directory = directory
        self.maxSizeValue = maxSize
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    public var maxSize: Int64 { maxSizeValue }

    public var size: Int64 {
        lock.withLock { scanLocked(); return total }
    }

    // MARK: - DiskCache

    public func openSnapshot(key: String) throws -> DiskCacheSnapshot? {
        openSnapshot(hashName: TileSHA256.hex(key))
    }

    public func openEditor(key: String) throws -> DiskCacheEditor? {
        let name = TileSHA256.hex(key)
        let stored: (data: Int64, metadata: Int64)? = lock.withLock {
            scanLocked()
            if var entry = entries[name] {
                guard entry.refCount == 0 && !entry.editorActive else { return nil }
                entry.editorActive = true
                entries[name] = entry
                return (entry.dataBytes, entry.metadataBytes)
            }
            var entry = Entry()
            entry.editorActive = true
            entries[name] = entry
            return (0, 0)
        }
        guard let stored else { return nil }

        return DiskCacheEditor(
            directory: directory,
            hashName: name,
            onFinish: { [weak self] dataBytes, metadataBytes, committed in
                if committed {
                    self?.finishCommit(name, dataBytes: dataBytes, metadataBytes: metadataBytes)
                } else {
                    self?.finishAbort(name)
                }
            },
            onCommitAndOpenSnapshot: { [weak self] in
                self?.openSnapshot(hashName: name)
            },
            stored: stored
        )
    }

    public func remove(key: String) throws -> Bool {
        let name = TileSHA256.hex(key)
        let fileManager = FileManager.default
        let dataURL = directory.appendingPathComponent("\(name).0")
        let metadataURL = directory.appendingPathComponent("\(name).1")

        return lock.withLock {
            scanLocked()
            guard let entry = entries[name] else { return false }
            guard entry.refCount == 0 && !entry.editorActive else { return false }
            try? fileManager.removeItem(at: dataURL)
            try? fileManager.removeItem(at: metadataURL)
            entries[name] = nil
            total -= entry.dataBytes + entry.metadataBytes
            return true
        }
    }

    public func clear() throws {
        let fileManager = FileManager.default
        // Under the lock, so that nothing is committed between the choice and the deletion.
        lock.withLock {
            scanLocked()
            var busy: [String: Entry] = [:]
            for (name, var entry) in entries where entry.refCount > 0 || entry.editorActive {
                entry.doomed = entry.refCount > 0
                entry.cleared = entry.editorActive
                busy[name] = entry
            }
            entries = busy
            total = busy.values.reduce(0) { $0 + $1.dataBytes + $1.metadataBytes }
            for url in directoryContents(fileManager: fileManager)
            where url.pathExtension != "download" && !url.pathExtension.hasPrefix("part-")        // other fetches are writing those
                && busy[String(url.lastPathComponent.prefix { $0 != "." })] == nil {
                try? fileManager.removeItem(at: url)
            }
        }
    }

    // MARK: - Snapshot internals

    private func openSnapshot(hashName name: String) -> DiskCacheSnapshot? {
        let acquired: Bool = lock.withLock {
            scanLocked()
            guard var entry = entries[name], !entry.editorActive, !entry.doomed else { return false }
            entry.refCount += 1
            entry.lastAccess = Date()
            entries[name] = entry
            return true
        }
        guard acquired else { return nil }

        let dataURL = directory.appendingPathComponent("\(name).0")
        let metadataURL = directory.appendingPathComponent("\(name).1")

        // The file could have vanished between scans; treat as a miss.
        guard FileManager.default.fileExists(atPath: dataURL.path) else {
            endRead(name)
            return nil
        }

        // Read now: after a restart the file's date is what eviction goes by.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: dataURL.path)

        return DiskCacheSnapshot(dataURL: dataURL, metadataURL: metadataURL) { [weak self] in
            self?.endRead(name)
        }
    }

    private func endRead(_ name: String) {
        lock.withLock {
            if var entry = entries[name] {
                entry.refCount -= 1
                entries[name] = entry
                if entry.doomed && entry.refCount == 0 && !entry.editorActive {
                    try? FileManager.default.removeItem(at: directory.appendingPathComponent("\(name).0"))
                    try? FileManager.default.removeItem(at: directory.appendingPathComponent("\(name).1"))
                    entries[name] = nil
                    total -= entry.dataBytes + entry.metadataBytes
                }
            }
        }
    }

    // MARK: - Editor callbacks

    /// The files and the place of an entry whose editor finished after `clear`. Called under the lock.
    private func dropIfClearedLocked(_ name: String) -> Bool {
        guard let entry = entries[name], entry.cleared else { return false }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("\(name).0"))
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("\(name).1"))
        entries[name] = nil
        total -= entry.dataBytes + entry.metadataBytes
        return true
    }

    private func finishCommit(_ name: String, dataBytes: Int64, metadataBytes: Int64) {
        lock.withLock {
            if dropIfClearedLocked(name) { return }
            var entry = entries[name] ?? Entry()
            entry.editorActive = false
            entry.doomed = false
            total += dataBytes + metadataBytes - entry.dataBytes - entry.metadataBytes
            entry.dataBytes = dataBytes
            entry.metadataBytes = metadataBytes
            entry.lastAccess = Date()
            entries[name] = entry
        }
        evictIfNeeded()
    }

    private func finishAbort(_ name: String) {
        lock.withLock {
            if dropIfClearedLocked(name) { return }
            if var entry = entries[name] {
                entry.editorActive = false
                if entry.dataBytes == 0 && entry.metadataBytes == 0 {
                    // Aborted a brand-new entry: drop the placeholder.
                    entries[name] = nil
                } else {
                    entries[name] = entry
                }
            }
        }
    }

    // MARK: - Eviction & scanning

    private func evictIfNeeded() {
        let fileManager = FileManager.default
        while true {
            let victim: String? = lock.withLock {
                guard total > maxSizeValue else { return nil }
                // Least recently used, unreferenced, unedited entry.
                var oldest: (name: String, entry: Entry)?
                for (name, entry) in entries where entry.refCount == 0 && !entry.editorActive {
                    if oldest == nil || entry.lastAccess < oldest!.entry.lastAccess { oldest = (name, entry) }
                }
                guard let oldest else { return nil }
                entries[oldest.name] = nil
                total -= oldest.entry.dataBytes + oldest.entry.metadataBytes
                return oldest.name
            }
            guard let victim else { return }
            try? fileManager.removeItem(at: directory.appendingPathComponent("\(victim).0"))
            try? fileManager.removeItem(at: directory.appendingPathComponent("\(victim).1"))
        }
    }

    /// Reads the folder on the first use, which is off the main thread, rather than where the cache is made.
    private func scanLocked() {
        guard !scanned else { return }
        scanned = true
        let fileManager = FileManager.default
        do {
            let files = directoryContents(fileManager: fileManager)
            // Downloads that were cut off when the app stopped.
            for url in files where ["download", "tmp"].contains(url.pathExtension) || url.pathExtension.hasPrefix("part-") {
                try? fileManager.removeItem(at: url)
            }
            // What is known about a picture that isn't there.
            for url in files where url.pathExtension == "1"
                && !fileManager.fileExists(atPath: url.deletingPathExtension().appendingPathExtension("0").path) {
                try? fileManager.removeItem(at: url)
            }
            for url in files where url.pathExtension == "0" {
                let name = url.deletingPathExtension().lastPathComponent
                var entry = Entry()
                if let attributes = try? fileManager.attributesOfItem(atPath: url.path) {
                    entry.dataBytes = fileSize(attributes)
                    entry.lastAccess = (attributes[.modificationDate] as? Date) ?? entry.lastAccess
                }
                let metadataURL = directory.appendingPathComponent("\(name).1")
                if fileManager.fileExists(atPath: metadataURL.path),
                   let attributes = try? fileManager.attributesOfItem(atPath: metadataURL.path) {
                    entry.metadataBytes = fileSize(attributes)
                }
                entries[name] = entry
                total += entry.dataBytes + entry.metadataBytes
            }
        }
    }

    private func fileSize(_ attributes: [FileAttributeKey: Any]) -> Int64 {
        switch attributes[.size] {
        #if !TILE_NO_FOUNDATION || !(os(Android) || os(Linux))
        case let number as NSNumber: return number.int64Value
        #endif
        case let int as Int64: return int
        case let int as Int: return Int64(int)
        default: return 0
        }
    }

    private func directoryContents(fileManager: FileManager) -> [URL] {
        (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))?
            .filter { !$0.hasDirectoryPath } ?? []
    }
}
