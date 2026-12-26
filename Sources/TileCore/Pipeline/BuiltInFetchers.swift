#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif

/// Maps `.urlString` data to `.url` (when a scheme is present) or to
/// `.filePath` (when the string is a local path).
public struct StringToURLMapper: Mapper {
    public init() {}

    public func map(_ data: ImageData, options: DecodeOptions) -> ImageData? {
        guard case .urlString(let string) = data else { return nil }
        if let url = URL(string: string), url.scheme != nil {
            return .url(url)
        }
        return .filePath(string)
    }
}

/// Stable, hash-based cache keys for the built-in data types.
public struct DefaultKeyer: Keyer {
    public init() {}

    public func key(for data: ImageData, options: DecodeOptions) -> String? {
        switch data {
        case .url(let url):
            return "url:" + url.absoluteString     // the string itself (Coil): a hash on every lookup is for nothing
        case .filePath(let path):
            return "file:" + path
        case .data(let data):
            return "data:" + TileSHA256.hex(data)
        case .custom(let key, _):
            return "custom:" + key
        case .image, .urlString:
            return nil
        }
    }
}

// MARK: - MIME guessing

public enum MimeGuesser {
    /// Guesses a MIME type from a file extension.
    public static func fromExtension(_ `extension`: String) -> String? {
        switch `extension`.lowercased() {
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "bmp", "dib": return "image/bmp"
        case "ppm", "pnm": return "image/x-portable-pixmap"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "heic", "heif": return "image/heic"
        default: return nil
        }
    }

    /// Guesses a MIME type from magic bytes.
    public static func fromData(_ data: Data) -> String? {
        guard data.count >= 4 else { return nil }
        let head = [UInt8](data.prefix(8))
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" } // PNG
        if head.starts(with: Array("GIF87a".utf8)) || head.starts(with: Array("GIF89a".utf8)) {
            return "image/gif"
        }
        if head[0] == 0x42 && head[1] == 0x4D { return "image/bmp" } // "BM"
        if head[0] == 0x50 && (head[1] == 0x35 || head[1] == 0x36) { return "image/x-portable-pixmap" } // P5/P6
        return nil
    }
}

// MARK: - FileFetcher

/// Loads local files: `file://` URLs and raw `.filePath` strings.
public struct FileFetcher: Fetcher {
    let url: URL
    let mimeType: String?

    public func fetch() async throws -> FetchResult {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            throw TileError.fileNotFound(url.path)
        }
        return .source(
            .file(url, diskCacheSnapshot: nil, mimeType: mimeType),
            mimeType: mimeType,
            dataSource: .disk
        )
    }
}

public struct FileFetcherFactory: FetcherFactory {
    public init() {}

    public func create(
        data: ImageData,
        options: DecodeOptions,
        imageLoader: any ImageLoader
    ) -> (any Fetcher)? {
        switch data {
        case .filePath(let path):
            let url = URL(fileURLWithPath: path)
            return FileFetcher(url: url, mimeType: MimeGuesser.fromExtension(url.pathExtension))
        case .url(let url) where url.isFileURL:
            return FileFetcher(url: url, mimeType: MimeGuesser.fromExtension(url.pathExtension))
        default:
            return nil
        }
    }
}

// MARK: - DataFetcher

/// Serves in-memory `Data` payloads directly to the decoder.
public struct DataFetcher: Fetcher {
    let data: Data
    let mimeType: String?

    public func fetch() async throws -> FetchResult {
        .source(.memory(data, mimeType: mimeType), mimeType: mimeType, dataSource: .memory)
    }
}

public struct DataFetcherFactory: FetcherFactory {
    public init() {}

    public func create(
        data: ImageData,
        options: DecodeOptions,
        imageLoader: any ImageLoader
    ) -> (any Fetcher)? {
        guard case .data(let bytes) = data else { return nil }
        return DataFetcher(data: bytes, mimeType: MimeGuesser.fromData(bytes))
    }
}

// MARK: - DataURIFetcher

/// Parses `data:[<mediatype>][;base64],<data>` URIs.
public struct DataURIFetcher: Fetcher {
    let payload: Data
    let mimeType: String

    public func fetch() async throws -> FetchResult {
        .source(.memory(payload, mimeType: mimeType), mimeType: mimeType, dataSource: .memory)
    }
}

public struct DataURIFetcherFactory: FetcherFactory {
    public init() {}

    public func create(
        data: ImageData,
        options: DecodeOptions,
        imageLoader: any ImageLoader
    ) -> (any Fetcher)? {
        let uri: String
        switch data {
        case .url(let url) where url.scheme?.lowercased() == "data":
            uri = url.absoluteString
        default:
            return nil
        }
        guard let fetcher = Self.parse(uri) else { return nil }
        return fetcher
    }

    private static func percentDecoded(_ text: Substring) -> Data? {
        let bytes = Array(text.utf8)
        var out: [UInt8] = [], i = 0
        out.reserveCapacity(bytes.count)
        while i < bytes.count {
            if bytes[i] == UInt8(ascii: "%") {
                guard i + 2 < bytes.count, let v = UInt8(String(decoding: bytes[(i + 1)...(i + 2)], as: UTF8.self), radix: 16) else { return nil }
                out.append(v); i += 3
            } else { out.append(bytes[i]); i += 1 }
        }
        return Data(out)
    }

    /// Parses a `data:` URI, returning a fetcher on success.
    static func parse(_ uri: String) -> DataURIFetcher? {
        guard uri.lowercased().hasPrefix("data:") else { return nil }
        let body = uri.dropFirst(5)

        guard let commaIndex = body.firstIndex(of: ",") else { return nil }
        let metadata = body[body.startIndex..<commaIndex]
        let payload = body[body.index(after: commaIndex)...]

        var isBase64 = false
        var mediaType = String(metadata)
        if let start = mediaType.indices.first(where: { mediaType[$0...].lowercased().hasPrefix(";base64") }) {
            isBase64 = true
            mediaType = String(mediaType[..<start])
        }
        if mediaType.isEmpty { mediaType = "text/plain" }

        let data: Data?
        if isBase64 {
            // Strip whitespace, which is technically illegal but common.
            let sanitized = payload.filter { !$0.isWhitespace }
            data = Data(base64Encoded: String(sanitized))
        } else {
            data = percentDecoded(payload)          // bytes: a picture's are no UTF-8 text
        }
        guard let data else { return nil }
        return DataURIFetcher(payload: data, mimeType: mediaType)
    }
}
