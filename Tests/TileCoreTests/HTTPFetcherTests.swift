#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif
@testable import TileCore
import XCTest


// MARK: - Mock NetworkClient

/// Records requests and returns scripted, per-attempt responses. Thread-safe
/// via `PlatformLock`.
final class MockNetworkClient: NetworkClient, @unchecked Sendable {
    private struct ScriptedResponse {
        var statusCode: Int
        var headers: [String: String]
        var body: Data
    }

    private let lock = PlatformLock()
    private var responses: [ScriptedResponse] = []
    private var cursor = 0
    private(set) var requests: [NetworkRequest] = []
    private(set) var callCount = 0

    private let fallbackStatusCode: Int
    private let fallbackHeaders: [String: String]
    private let fallbackBody: Data

    init(
        fallbackStatusCode: Int = 200,
        fallbackHeaders: [String: String] = ["Cache-Control": "max-age=300"],
        fallbackBody: Data = tinyPNG
    ) {
        self.fallbackStatusCode = fallbackStatusCode
        self.fallbackHeaders = fallbackHeaders
        self.fallbackBody = fallbackBody
    }

    func enqueue(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        lock.withLock {
            responses.append(ScriptedResponse(statusCode: statusCode, headers: headers, body: body))
        }
    }

    var executedRequests: [NetworkRequest] {
        lock.withLock { requests }
    }

    var executedCallCount: Int {
        lock.withLock { callCount }
    }

    func execute(_ request: NetworkRequest) async throws -> NetworkResponse {
        lock.withLock {
            callCount += 1
            requests.append(request)
            cursor += 1
        }
        let scripted = lock.withLock { () -> ScriptedResponse? in
            cursor <= responses.count ? responses[cursor - 1] : nil
        }
        if let scripted {
            return NetworkResponse(
                statusCode: scripted.statusCode,
                headers: scripted.headers,
                body: scripted.body,
                receivedAt: Date()
            )
        }
        return NetworkResponse(
            statusCode: fallbackStatusCode,
            headers: fallbackHeaders,
            body: fallbackBody,
            receivedAt: Date()
        )
    }
}

// MARK: - Fixtures

private let tinyPNG = Data(base64Encoded:
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
)!

private func makeDiskCache() -> RealDiskCache {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("TileNetworkTests-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return RealDiskCache(directory: directory, maxSize: 4 * 1024 * 1024)
}

private func makeLoader(
    diskCache: RealDiskCache,
    client: MockNetworkClient,
    retryPolicy: RetryPolicy = RetryPolicy()
) -> RealImageLoader {
    let builder = ComponentRegistry.Builder()
        .add(keyer: DefaultKeyer())
        .addNetwork(client: client, retryPolicy: retryPolicy)
        .add(decoderFactory: PNGDecoderFactory())
    return ImageLoaderBuilder()
        .memoryCache(nil) // keep memory cache out of the way: these tests pin the disk/network paths
        .diskCache(diskCache)
        .components(builder)
        .build()
}

// MARK: - Tests

final class HTTPFetcherTests: XCTestCase {
    private func pngRequest(url: URL) -> ImageRequest {
        ImageRequest(url: url)
    }

    func test200WritesDiskCacheAndDecodes() async throws {
        let client = MockNetworkClient(fallbackBody: tinyPNG)
        let diskCache = makeDiskCache()
        let loader = makeLoader(diskCache: diskCache, client: client)
        defer { loader.shutdown() }

        let url = URL(string: "https://example.com/a.png")!
        let result = await loader.execute(pngRequest(url: url))

        guard case .success(let success) = result else {
            return XCTFail("expected success, got \(result)")
        }
        XCTAssertEqual(success.dataSource, .disk)
        XCTAssertTrue(client.executedCallCount >= 1)
        // Disk cache entry is written.
        let key = DefaultKeyer().key(for: .url(url), options: DecodeOptions())!
        let snapshot = try diskCache.openSnapshot(key: key)
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(try snapshot?.readData(), tinyPNG)
        snapshot?.close()

        // Decoded via RealImageLoader → PNGDecoder: a 1x1 image.
        let image = success.image
        XCTAssertEqual(image.width, 1)
        XCTAssertEqual(image.height, 1)
    }

    func testFreshMaxAgeServesFromDiskWithoutNetwork() async throws {
        let client = MockNetworkClient(fallbackBody: tinyPNG)
        let diskCache = makeDiskCache()
        let loader = makeLoader(diskCache: diskCache, client: client)
        defer { loader.shutdown() }

        let url = URL(string: "https://example.com/fresh.png")!
        _ = await loader.execute(pngRequest(url: url))
        let firstCalls = client.executedCallCount
        XCTAssertEqual(firstCalls, 1)

        // Second request must be served from disk: no additional network calls.
        let second = await loader.execute(pngRequest(url: url))
        XCTAssertEqual(client.executedCallCount, firstCalls, "fresh entry must not trigger network")
        guard case .success(let success) = second else {
            return XCTFail("expected success")
        }
        XCTAssertEqual(success.dataSource, .disk)
    }

    /// Coil's NetworkFetcher: only-if-cached, max-stale.
    func testWithoutTheNetworkWhatIsStoredHasToDo() async throws {
        let client = MockNetworkClient(fallbackBody: tinyPNG)
        client.enqueue(statusCode: 200, headers: ["Cache-Control": "max-age=0"], body: tinyPNG)
        let loader = makeLoader(diskCache: makeDiskCache(), client: client)
        defer { loader.shutdown() }
        let stored = URL(string: "https://example.com/stored.png")!, unknown = URL(string: "https://example.com/unknown.png")!
        _ = await loader.execute(pngRequest(url: stored))
        XCTAssertEqual(client.executedCallCount, 1)
        let old = await loader.execute(pngRequest(url: stored).networkCachePolicy(.disabled)), none = await loader.execute(pngRequest(url: unknown).networkCachePolicy(.disabled))
        XCTAssertEqual(old.success?.dataSource, .disk)
        XCTAssertNil(none.success)
        XCTAssertEqual(client.executedCallCount, 1)
    }

    func testStaleEntrySendsIfNoneMatchAndHandles304() async throws {
        let client = MockNetworkClient(fallbackBody: tinyPNG)
        client.enqueue(statusCode: 200, headers: ["ETag": "\"v1\"", "Cache-Control": "max-age=0"], body: tinyPNG)
        client.enqueue(statusCode: 304, headers: ["Cache-Control": "max-age=300"])

        let diskCache = makeDiskCache()
        let loader = makeLoader(diskCache: diskCache, client: client)
        defer { loader.shutdown() }

        let url = URL(string: "https://example.com/stale.png")!
        _ = await loader.execute(pngRequest(url: url))

        let second = await loader.execute(pngRequest(url: url))
        XCTAssertEqual(client.executedCallCount, 2)
        // The second request carries the cached ETag.
        let secondRequest = client.executedRequests[1]
        XCTAssertEqual(secondRequest.headers["If-None-Match"], "\"v1\"")

        // 304 Not Modified → cached data served from disk.
        guard case .success(let success) = second else {
            return XCTFail("expected success")
        }
        XCTAssertEqual(success.dataSource, .disk)
        let key = DefaultKeyer().key(for: .url(url), options: DecodeOptions())!
        let snapshot = try diskCache.openSnapshot(key: key)
        XCTAssertEqual(try snapshot?.readData(), tinyPNG)
        let metadata = try XCTUnwrap(try snapshot?.readMetadata())
        let parsed = try XCTUnwrap(CachedHTTPMetadata(json: metadata))
        XCTAssertTrue(parsed.isFresh())
        snapshot?.close()
    }

    func testNoStoreDoesNotWriteDiskCache() async throws {
        let client = MockNetworkClient(
            fallbackStatusCode: 200,
            fallbackHeaders: ["Cache-Control": "no-store"],
            fallbackBody: tinyPNG
        )
        let diskCache = makeDiskCache()
        let loader = makeLoader(diskCache: diskCache, client: client)
        defer { loader.shutdown() }

        let url = URL(string: "https://example.com/nostore.png")!
        let result = await loader.execute(pngRequest(url: url))

        guard case .success(let success) = result else {
            return XCTFail("expected success")
        }
        XCTAssertEqual(success.dataSource, .network)
        XCTAssertEqual(diskCache.size, 0, "no-store must bypass the disk write")
    }

    func test503RetriesThenSucceeds() async throws {
        let client = MockNetworkClient(fallbackBody: tinyPNG)
        client.enqueue(statusCode: 503)
        // fallback: 200 with max-age

        let diskCache = makeDiskCache()
        let loader = makeLoader(
            diskCache: diskCache,
            client: client,
            retryPolicy: RetryPolicy(maxAttempts: 3, baseDelay: 0.01)
        )
        defer { loader.shutdown() }

        let url = URL(string: "https://example.com/retry.png")!
        let result = await loader.execute(pngRequest(url: url))

        guard case .success(let success) = result else {
            return XCTFail("expected success after retry, got \(result)")
        }
        XCTAssertEqual(success.dataSource, .disk)
        XCTAssertEqual(client.executedCallCount, 2, "one 503, then the successful attempt")
        XCTAssertEqual(client.executedRequests[0].url, url)
    }

    func testExhaustedRetriesThrowNetworkError() async throws {
        let client = MockNetworkClient(
            fallbackStatusCode: 503,
            fallbackHeaders: [:],
            fallbackBody: Data()
        )
        let diskCache = makeDiskCache()
        let loader = makeLoader(
            diskCache: diskCache,
            client: client,
            retryPolicy: RetryPolicy(maxAttempts: 2, baseDelay: 0.01)
        )
        defer { loader.shutdown() }

        let url = URL(string: "https://example.com/always503.png")!
        let result = await loader.execute(pngRequest(url: url))

        guard case .failure(let failure) = result else {
            return XCTFail("expected failure")
        }
        guard case .networkError(_, _) = failure.error as? TileError else {
            return XCTFail("expected TileError.networkError, got \(failure.error)")
        }
        XCTAssertEqual(client.executedCallCount, 2, "maxAttempts respected")
    }

    func testCacheControlParsing() {
        let parsed = CacheControl.parse("no-store, max-age=\"600\", must-revalidate, stale-while-revalidate=30")
        XCTAssertTrue(parsed.noStore)
        XCTAssertEqual(parsed.maxAge, 600)
        XCTAssertTrue(parsed.mustRevalidate)
        XCTAssertEqual(parsed.staleWhileRevalidate, 30)
        XCTAssertFalse(parsed.noCache)

        let empty = CacheControl.parse(nil)
        XCTAssertEqual(empty, CacheControl())
    }
}
