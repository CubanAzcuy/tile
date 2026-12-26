#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
// The few parts of Foundation's files that Tile uses, under the same names, so the disk cache is one
// code for every platform. On Apple platforms Foundation's own are used.
import SwiftMultiplatformFoundation
#if os(Android)
import Android
#else
import Glibc
#endif

package struct FileError: Error { package let path: String, code: Int32 }

package struct ObjCBool: ExpressibleByBooleanLiteral {
    package var boolValue: Bool
    package init(_ value: Bool) { boolValue = value }
    package init(booleanLiteral value: Bool) { boolValue = value }
}

package enum FileAttributeKey: Hashable, Sendable { case size, modificationDate }

package struct FileManager: Sendable {
    package static let `default` = FileManager()

    package var temporaryDirectory: URL {
        #if os(Android)
        // `Context.getCacheDir()`, found without a Context: the process is named after the app's package.
        if let raw = contents(atPath: "/proc/self/cmdline"),
           let package = String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self).split(separator: ":").first, package.contains(".") {
            return URL(fileURLWithPath: "/data/user/\(getuid() / 100_000)/\(package)/cache", isDirectory: true)
        }
        return URL(fileURLWithPath: "/data/local/tmp", isDirectory: true)
        #else
        URL(fileURLWithPath: getenv("TMPDIR").map { String(cString: $0) } ?? "/tmp", isDirectory: true)
        #endif
    }

    private func info(_ path: String) -> stat? {
        var s = stat()
        return stat(path, &s) == 0 ? s : nil
    }

    package func fileExists(atPath path: String) -> Bool { info(path) != nil }

    package func fileExists(atPath path: String, isDirectory: inout ObjCBool) -> Bool {
        guard let s = info(path) else { return false }
        isDirectory = ObjCBool(s.st_mode & S_IFMT == S_IFDIR)
        return true
    }

    /// Also files that don't say their size, such as those in /proc.
    package func contents(atPath path: String) -> Data? { try? Data(contentsOf: URL(fileURLWithPath: path)) }

    package func isWritableFile(atPath path: String) -> Bool { access(path, W_OK) == 0 }

    package func createDirectory(at url: URL, withIntermediateDirectories: Bool) throws {
        var path = ""
        if !withIntermediateDirectories { mkdir(url.path, 0o755) }
        for part in url.path.split(separator: "/", omittingEmptySubsequences: false) {
            path += part
            if !path.isEmpty && withIntermediateDirectories { mkdir(path, 0o755) }
            path += "/"
        }
        var isDirectory = ObjCBool(false)
        if !fileExists(atPath: url.path, isDirectory: &isDirectory) || !isDirectory.boolValue { throw FileError(path: url.path, code: errno) }
    }

    /// A directory goes with all that is in it.
    package func removeItem(at url: URL) throws {
        var s = stat()
        guard lstat(url.path, &s) == 0 else { throw FileError(path: url.path, code: errno) }
        if s.st_mode & S_IFMT == S_IFDIR {
            for item in try contentsOfDirectory(at: url, includingPropertiesForKeys: nil) { try removeItem(at: item) }
            if rmdir(url.path) != 0 { throw FileError(path: url.path, code: errno) }
        } else if unlink(url.path) != 0 {
            throw FileError(path: url.path, code: errno)
        }
    }

    /// Fails when something is at `destination`, as Foundation's does.
    package func moveItem(at source: URL, to destination: URL) throws {
        if fileExists(atPath: destination.path) { throw FileError(path: destination.path, code: EEXIST) }
        if rename(source.path, destination.path) != 0 { throw FileError(path: source.path, code: errno) }
    }

    package func contentsOfDirectory(at url: URL, includingPropertiesForKeys: [FileAttributeKey]?) throws -> [URL] {
        guard let directory = opendir(url.path) else { throw FileError(path: url.path, code: errno) }
        defer { closedir(directory) }
        var found: [URL] = []
        while let entry = readdir(directory) {
            // Through a pointer: a record is only as long as its name, shorter than the field's whole array.
            let name = String(cString: (UnsafeRawPointer(entry) + MemoryLayout<dirent>.offset(of: \dirent.d_name)!).assumingMemoryBound(to: CChar.self))
            if name == "." || name == ".." { continue }
            found.append(url.appendingPathComponent(name, isDirectory: Int32(entry.pointee.d_type) == Int32(DT_DIR)))
        }
        return found
    }

    /// Only the modification date, and only to now.
    package func setAttributes(_ attributes: [FileAttributeKey: Any], ofItemAtPath path: String) throws {
        guard attributes[.modificationDate] != nil else { return }
        if utimes(path, nil) != 0 { throw FileError(path: path, code: errno) }
    }

    package func attributesOfItem(atPath path: String) throws -> [FileAttributeKey: Any] {
        guard let s = info(path) else { throw FileError(path: path, code: errno) }
        let modified = Double(s.st_mtim.tv_sec) + Double(s.st_mtim.tv_nsec) / 1e9
        return [.size: Int64(s.st_size), .modificationDate: Date(timeIntervalSince1970: modified)]
    }
}

/// Reading the start of a file.
package struct FileHandle {
    private let fd: Int32
    package init(forReadingFrom url: URL) throws {
        fd = open(url.path, O_RDONLY | O_CLOEXEC)
        if fd < 0 { throw FileError(path: url.path, code: errno) }
    }
    /// nil at the end of the file.
    package func read(upToCount count: Int) throws -> Data? {
        var bytes = [UInt8](repeating: 0, count: count), have = 0
        while have < count {
            let n = bytes.withUnsafeMutableBytes { b in systemRead(fd, b.baseAddress! + have, count - have) }
            if n < 0 && errno == EINTR { continue }
            if n < 0 { throw FileError(path: "", code: errno) }
            if n == 0 { break }
            have += n
        }
        if have == 0 { return nil }
        bytes.removeLast(count - have)
        return Data(bytes)
    }
    package func close() throws { _ = systemClose(fd) }
}

private func systemRead(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) -> Int { read(fd, buffer, count) }
private func systemClose(_ fd: Int32) -> Int32 { close(fd) }

package extension Data {
    struct WritingOptions: OptionSet, Sendable {
        package let rawValue: Int
        package init(rawValue: Int) { self.rawValue = rawValue }
        package static let atomic = WritingOptions(rawValue: 1)
    }

    init(contentsOf url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        if fd < 0 { throw FileError(path: url.path, code: errno) }
        defer { _ = systemClose(fd) }
        var s = stat()
        if fstat(fd, &s) != 0 || s.st_mode & S_IFMT == S_IFDIR { throw FileError(path: url.path, code: errno) }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(Int(s.st_size))
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = chunk.withUnsafeMutableBytes { systemRead(fd, $0.baseAddress!, $0.count) }
            if n < 0 && errno == EINTR { continue }
            if n < 0 { throw FileError(path: url.path, code: errno) }
            if n == 0 { break }
            bytes += chunk[..<n]
        }
        self.init()
        self.bytes = bytes
    }

    /// With `.atomic` the file takes its name only when all of it is written.
    func write(to url: URL, options: WritingOptions = []) throws {
        let path = options.contains(.atomic) ? url.path + ".part-" + String(UInt64.random(in: .min ... .max), radix: 16) : url.path
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
        if fd < 0 { throw FileError(path: path, code: errno) }
        var at = 0
        withUnsafeBytes { b in
            while at < b.count {
                let n = systemWrite(fd, b.baseAddress! + at, b.count - at)
                if n < 0 && errno != EINTR { break }
                at += Swift.max(0, n)
            }
        }
        let code = errno
        _ = systemClose(fd)
        if at < count || (path != url.path && rename(path, url.path) != 0) {
            unlink(path)
            throw FileError(path: url.path, code: code)
        }
    }
}

private func systemWrite(_ fd: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int { write(fd, buffer, count) }
#endif
