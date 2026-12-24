#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif

/// The raw bytes a decoder consumes: either a file on disk (optionally backed
/// by an open disk-cache snapshot) or an in-memory buffer.
public enum ImageSource: Sendable {
    /// A file path. When the file came from the disk cache, `diskCacheSnapshot`
    /// pins the entry so it cannot be evicted or edited while being decoded.
    case file(URL, diskCacheSnapshot: DiskCacheSnapshot?, mimeType: String?)
    /// Fully in-memory bytes (network payload, embedded resource, ...).
    case memory(Data, mimeType: String?)

    /// The file URL for `.file` sources, `nil` for `.memory`.
    public var fileURL: URL? {
        if case .file(let url, _, _) = self { return url }
        return nil
    }

    /// The MIME type hint carried by the source, when known.
    public var mimeType: String? {
        switch self {
        case .file(_, _, let mimeType): return mimeType
        case .memory(_, let mimeType): return mimeType
        }
    }

    /// Reads the full payload.
    public func readData() throws -> Data {
        switch self {
        case .file(let url, let snapshot, _):
            if let snapshot { return try snapshot.readData() }
            return try Data(contentsOf: url)
        case .memory(let data, _):
            return data
        }
    }

    /// Reads only the leading `count` bytes (format sniffing) without pulling
    /// the whole payload into memory when the source is a plain file.
    public func peekHeader(count: Int) throws -> Data {
        switch self {
        case .memory(let data, _):
            return Data(data.prefix(count))
        case .file(let url, let snapshot, _):
            if let snapshot {
                return Data(try snapshot.readData().prefix(count))
            }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            return try handle.read(upToCount: count) ?? Data()
        }
    }

    /// Releases any pinned disk-cache snapshot. Idempotent.
    public func close() {
        if case .file(_, let snapshot, _) = self {
            snapshot?.close()
        }
    }
}
