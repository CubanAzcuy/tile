#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif

/// Retry policy for transient network failures and status codes.
public struct RetryPolicy: Sendable {
    public var maxAttempts: Int
    public var baseDelay: TimeInterval
    public var retryableStatusCodes: Set<Int>

    public init(
        maxAttempts: Int = 3,
        baseDelay: TimeInterval = 0.25,
        retryableStatusCodes: Set<Int> = [408, 429, 500, 502, 503, 504]
    ) {
        self.maxAttempts = maxAttempts
        self.baseDelay = baseDelay
        self.retryableStatusCodes = retryableStatusCodes
    }

    /// No retries: exactly one attempt, no delay.
    public static let none = RetryPolicy(maxAttempts: 1, baseDelay: 0, retryableStatusCodes: [])
}

// MARK: - HTTPFetcher

/// Fetcher for `http`/`https` URLs with disk-cache freshness checks,
/// conditional revalidation (`ETag` / `Last-Modified` → `304`), and bounded
/// retries of transient failures.
public struct HTTPFetcher: Fetcher {
    private let request: ImageRequest
    private let url: URL
    private let diskCacheKey: String?
    private let client: any NetworkClient
    private let retryPolicy: RetryPolicy
    private let imageLoader: any ImageLoader

    init(
        request: ImageRequest,
        url: URL,
        diskCacheKey: String?,
        client: any NetworkClient,
        retryPolicy: RetryPolicy,
        imageLoader: any ImageLoader
    ) {
        self.request = request
        self.url = url
        self.diskCacheKey = diskCacheKey
        self.client = client
        self.retryPolicy = retryPolicy
        self.imageLoader = imageLoader
    }

    public func fetch() async throws -> FetchResult {
        let mimeType = MimeGuesser.fromExtension(url.pathExtension)
        guard let diskCache = imageLoader.diskCache, let key = diskCacheKey else {
            return try await performNetworkFetch(mimeType: mimeType, conditionalHeaders: [:])
        }

        // 1. Disk cache fast path (when reads are enabled).
        if request.diskCachePolicy.readEnabled,
           let snapshot = try? diskCache.openSnapshot(key: key) {
            if let metadata = decodeMetadata(snapshot) {
                // Without the network what is stored has to do, old or not (Coil: only-if-cached, max-stale).
                if metadata.isFresh() || metadata.hasNoCacheRules || !request.networkCachePolicy.readEnabled {
                    return .source(
                        .file(snapshot.dataURL, diskCacheSnapshot: snapshot, mimeType: mimeType),
                        mimeType: mimeType,
                        dataSource: .disk
                    )
                }
                // Stale → conditional revalidation with If-None-Match / If-Modified-Since.
                let conditional = metadata.conditionalHeaders()
                if !conditional.isEmpty {
                    return try await performNetworkFetch(
                        mimeType: mimeType,
                        conditionalHeaders: conditional,
                        snapshot: snapshot,
                        existingMetadata: metadata
                    )
                }
            }
            snapshot.close()
        }
        return try await performNetworkFetch(mimeType: mimeType, conditionalHeaders: [:])
    }

    /// An error that another try can't change.
    private func isPermanent(_ error: any Error) -> Bool {
        #if !TILE_NO_FOUNDATION || !(os(Android) || os(Linux))
        switch (error as? URLError)?.code {
        case .badURL, .unsupportedURL, .userAuthenticationRequired, .appTransportSecurityRequiresSecureConnection, .serverCertificateUntrusted,
             .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid: return true
        default: return false
        }
        #else
        return false
        #endif
    }

    private func performNetworkFetch(
        mimeType: String?,
        conditionalHeaders: [String: String],
        snapshot: DiskCacheSnapshot? = nil,
        existingMetadata: CachedHTTPMetadata? = nil
    ) async throws -> FetchResult {
        guard request.networkCachePolicy.readEnabled else {
            throw TileError.networkError(statusCode: 504, message: "The request may not use the network, and the picture isn't stored")
        }
        var requestHeaders = request.headers
        for (name, value) in conditionalHeaders {
            requestHeaders[name] = value
        }
        let networkRequest = NetworkRequest(url: url, method: "GET", headers: requestHeaders)

        // A client that streams writes the body to a file in the cache folder, which then moves into its entry.
        var streaming: (client: any StreamingNetworkClient, file: URL)?
        if let client = client as? any StreamingNetworkClient, let key = diskCacheKey, let diskCache = imageLoader.diskCache,
           request.diskCachePolicy.writeEnabled {
            let name = "\(TileSHA256.hex(key)).\(UInt64.random(in: .min ... .max)).download"
            streaming = (client, diskCache.directory.appendingPathComponent(name))
        }
        defer { if let file = streaming?.file { try? FileManager.default.removeItem(at: file) } }

        var response: NetworkResponse
        var attempt = 0
        while true {
            attempt += 1
            try Task.checkCancellation()
            do {
                if let streaming {
                    response = try await streaming.client.download(networkRequest, to: streaming.file)
                } else {
                    response = try await client.execute(networkRequest)
                }
            } catch is CancellationError {
                throw TileError.cancelled
            } catch {
                if Task.isCancelled { throw TileError.cancelled }          // URLSession reports it as an error of its own
                if attempt >= retryPolicy.maxAttempts || isPermanent(error) {
                    throw TileError.networkError(statusCode: nil, message: String(describing: error))
                }
                try await retryDelay(attempt)
                continue
            }
            if response.statusCode == 304, let snapshot, let existingMetadata {
                // Not Modified: refresh metadata, serve cached bytes from disk.
                let merged = existingMetadata.merged(
                    with304Headers: response.headers,
                    receivedAt: response.receivedAt
                )
                // The snapshot goes before an editor can open; what comes back holds the entry again while it is decoded.
                snapshot.close()
                let held = refreshMetadata(merged, key: diskCacheKey, diskCache: imageLoader.diskCache)
                    ?? diskCacheKey.flatMap { try? imageLoader.diskCache?.openSnapshot(key: $0) } ?? snapshot
                return .source(
                    .file(held.dataURL, diskCacheSnapshot: held, mimeType: mimeType),
                    mimeType: mimeType,
                    dataSource: .disk
                )
            }
            if retryPolicy.retryableStatusCodes.contains(response.statusCode),
               attempt < retryPolicy.maxAttempts {
                try await retryDelay(attempt)
                continue
            }
            break
        }

        guard (200...299).contains(response.statusCode) else {
            snapshot?.close()
            throw TileError.networkError(
                statusCode: response.statusCode,
                message: "HTTP \(response.statusCode) for \(url.absoluteString)"
            )
        }

        let control = CacheControl.parse(response.header("Cache-Control"))
        let staged = streaming.map(\.file).flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        if let key = diskCacheKey, let diskCache = imageLoader.diskCache,
           request.diskCachePolicy.writeEnabled, !control.noStore {
            let metadata = CachedHTTPMetadata(
                statusCode: response.statusCode,
                headers: response.headers,
                receivedAt: response.receivedAt
            )
            let metadataJSON = metadata.jsonData()
            if let editor = try? diskCache.openEditor(key: key) {
                do {
                    if let staged { try editor.moveData(from: staged) } else { try editor.writeData(response.body) }
                    try editor.writeMetadata(metadataJSON)
                    if let newSnapshot = try editor.commitAndOpenSnapshot() {
                        return .source(
                            .file(newSnapshot.dataURL, diskCacheSnapshot: newSnapshot, mimeType: mimeType),
                            mimeType: mimeType,
                            dataSource: .disk
                        )
                    }
                    // Committed; only the snapshot is missing (taken by another, or too large to keep).
                } catch {
                    editor.abort()
                }
            }
        }

        // Disk cache unavailable, disabled, or `no-store`: memory source.
        var body = response.body
        if let staged, let data = try? Data(contentsOf: staged) {
            body = data
        } else if body.isEmpty && streaming != nil {
            // The file went into an entry that then failed to commit: ask once more.
            body = try await client.execute(networkRequest).body
        }
        return .source(.memory(body, mimeType: mimeType), mimeType: mimeType, dataSource: .network)
    }

    private func retryDelay(_ attempt: Int) async throws {
        let delay = retryPolicy.baseDelay * Double(sign: .plus, exponent: attempt - 1, significand: 1)
        do {
            try await Task.sleep(nanoseconds: UInt64(max(delay, 0) * 1_000_000_000))
        } catch {
            throw TileError.cancelled
        }
    }

    private func decodeMetadata(_ snapshot: DiskCacheSnapshot) -> CachedHTTPMetadata? {
        guard let metadataData = try? snapshot.readMetadata(), !metadataData.isEmpty else { return nil }
        return CachedHTTPMetadata(json: metadataData)
    }

    /// Snapshots are read-only handles, so refreshed `304` metadata is written
    /// through a fresh editor once the snapshot is closed. The body stays as it is.
    private func refreshMetadata(
        _ metadata: CachedHTTPMetadata,
        key: String?,
        diskCache: (any DiskCache)?
    ) -> DiskCacheSnapshot? {
        guard let key, let diskCache, let editor = try? diskCache.openEditor(key: key) else { return nil }
        do {
            try editor.writeMetadata(metadata.jsonData())
            return try editor.commitAndOpenSnapshot()
        } catch {
            editor.abort()
            return nil
        }
    }
}

// MARK: - HTTPFetcherFactory

public final class HTTPFetcherFactory: FetcherFactory, @unchecked Sendable {
    private let client: any NetworkClient
    private let retryPolicy: RetryPolicy

    public init(client: any NetworkClient = PlatformNetworkClient(), retryPolicy: RetryPolicy = RetryPolicy()) {
        self.client = client
        self.retryPolicy = retryPolicy
    }

    public func create(
        data: ImageData,
        options: DecodeOptions,
        imageLoader: any ImageLoader
    ) -> (any Fetcher)? {
        guard case .url(let url) = data, url.scheme == "http" || url.scheme == "https" else { return nil }
        let request = options.request ?? ImageRequest(url: url)
        let diskCacheKey = request.diskCacheKey
            ?? imageLoader.components.keyers.lazy.compactMap { $0.key(for: data, options: options) }.first
            ?? DefaultKeyer().key(for: data, options: options)
        return HTTPFetcher(
            request: request,
            url: url,
            diskCacheKey: diskCacheKey,
            client: client,
            retryPolicy: retryPolicy,
            imageLoader: imageLoader
        )
    }
}

// MARK: - Builder extension

public extension ComponentRegistry.Builder {
    @discardableResult
    func addNetwork(
        client: any NetworkClient = PlatformNetworkClient(),
        retryPolicy: RetryPolicy = RetryPolicy()
    ) -> ComponentRegistry.Builder {
        add(fetcherFactory: HTTPFetcherFactory(client: client, retryPolicy: retryPolicy))
    }
}
