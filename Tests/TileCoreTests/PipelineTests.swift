import XCTest
@testable import TileCore

// MARK: - Test helpers

private final class FetchCounter: @unchecked Sendable {
    private let lock = PlatformLock()
    private var fetches = 0
    private var cancelledFetches = 0
    private var startedContinuations: [CheckedContinuation<Void, Never>] = []

    var fetchCount: Int {
        lock.withLock { fetches }
    }

    var cancelledCount: Int {
        lock.withLock { cancelledFetches }
    }

    func recordFetch() {
        lock.withLock {
            fetches += 1
            let continuations = startedContinuations
            startedContinuations.removeAll()
            return continuations
        }.forEach { $0.resume() }
    }

    func recordCancellation() {
        lock.withLock { cancelledFetches += 1 }
    }

    /// Resumes once the first fetch has begun.
    func waitUntilStarted() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            // Looked at and waited for under one lock, or a start in between would be missed.
            let started = lock.withLock { () -> Bool in
                if fetches > 0 { return true }
                startedContinuations.append(continuation)
                return false
            }
            if started { continuation.resume() }
        }
    }
}

/// Counting fetcher: returns a fixed image after `delay`, recording
/// cancellation if the underlying task is torn down mid-flight.
private struct MockFetcher: Fetcher {
    let counter: FetchCounter
    let delay: Duration

    func fetch() async throws -> FetchResult {
        counter.recordFetch()
        do {
            try await Task.sleep(for: delay)
        } catch {
            counter.recordCancellation()
            throw error
        }
        let pixels = Data(count: 2 * 2 * 4)
        let image = BitmapImage(width: 2, height: 2, pixels: pixels)
        return .image(image, isSampled: false, dataSource: .memory)
    }
}

private struct MockFetcherFactory: FetcherFactory {
    let counter: FetchCounter
    let delay: Duration

    func create(data: ImageData, options: DecodeOptions, imageLoader: any ImageLoader) -> (any Fetcher)? {
        guard case .url(let url) = data, url.scheme == "mock" else { return nil }
        return MockFetcher(counter: counter, delay: delay)
    }
}

private func mockLoader(counter: FetchCounter, delay: Duration, cache: (any MemoryCache)? = nil) -> RealImageLoader {
    let registry = ComponentRegistry.newBuilder()
        .add(mapper: StringToURLMapper())
        .add(keyer: DefaultKeyer())
        .add(fetcherFactory: MockFetcherFactory(counter: counter, delay: delay))
    return ImageLoaderBuilder()
        .components(registry)
        .memoryCache(cache)
        .build()
}

private func mockRequest() -> ImageRequest {
    ImageRequest(urlString: "mock://shared-image")
}

/// Tiny 2x2 binary PPM (P6): header + 12 gray pixels.
private enum TestImages {
    static var ppm2x2: Data {
        var data = Data("P6\n2 2\n255\n".utf8)
        data.append(Data(repeating: 128, count: 12))
        return data
    }

    /// 2x2 24-bit bottom-up BMP, all pixels mid-gray.
    static var bmp2x2: Data {
        func le16(_ value: UInt16) -> [UInt8] { [UInt8(value & 0xFF), UInt8(value >> 8)] }
        func le32(_ value: UInt32) -> [UInt8] {
            [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8(value >> 24)]
        }
        func le32i(_ value: Int32) -> [UInt8] { le32(UInt32(bitPattern: value)) }

        var data = Data()
        let rowSize = 8 // 2 px * 3 bytes, padded to 4-byte boundary
        let pixelDataSize = rowSize * 2
        let fileSize = 54 + pixelDataSize

        // BITMAPFILEHEADER (14 bytes)
        data.append(contentsOf: [0x42, 0x4D]) // "BM"
        data.append(contentsOf: le32(UInt32(fileSize)))
        data.append(contentsOf: [0, 0, 0, 0])
        data.append(contentsOf: le32(54))
        // BITMAPINFOHEADER (40 bytes)
        data.append(contentsOf: le32(40))
        data.append(contentsOf: le32i(2))   // width
        data.append(contentsOf: le32i(2))   // height
        data.append(contentsOf: le16(1))    // planes
        data.append(contentsOf: le16(24))   // bits per pixel
        data.append(contentsOf: le32(0))    // BI_RGB
        data.append(contentsOf: le32(UInt32(pixelDataSize)))
        data.append(contentsOf: le32i(2835))
        data.append(contentsOf: le32i(2835))
        data.append(contentsOf: le32(0))
        data.append(contentsOf: le32(0))
        // Pixel data: bottom-up rows, mid-gray, 2 bytes row padding.
        for _ in 0..<2 {
            data.append(contentsOf: [128, 128, 128, 128, 128, 128, 0, 0])
        }
        return data
    }
}

// MARK: - Tests

final class PipelineTests: XCTestCase {

    // MARK: Coalescing

    func testCoalescingSingleFetch() async {
        let counter = FetchCounter()
        let loader = mockLoader(counter: counter, delay: .milliseconds(200))

        let results = await withTaskGroup(of: ImageResult.self) { group in
            for _ in 0..<10 {
                group.addTask { await loader.execute(mockRequest()) }
            }
            var all: [ImageResult] = []
            for await result in group { all.append(result) }
            return all
        }

        XCTAssertEqual(results.count, 10)
        for result in results {
            XCTAssertNotNil(result.success)
        }
        XCTAssertEqual(counter.fetchCount, 1, "10 identical concurrent requests must share one fetch")
        loader.shutdown()
    }

    func testPartialCancellationKeepsFetchAlive() async throws {
        let counter = FetchCounter()
        let loader = mockLoader(counter: counter, delay: .milliseconds(300))

        let taskA = Task { await loader.execute(mockRequest()) }
        await counter.waitUntilStarted()

        let taskB = Task { await loader.execute(mockRequest()) }
        // Give B a moment to subscribe before A goes away, otherwise the
        // fetch is legitimately torn down (B was never an active subscriber).
        try await Task.sleep(for: .milliseconds(50))
        taskA.cancel()

        let resultA = await taskA.value
        let resultB = await taskB.value

        guard let error = resultA.failure?.error as? TileError, error == .cancelled else {
            XCTFail("subscriber A must fail with .cancelled, got \(resultA)")
            return
        }
        XCTAssertNotNil(resultB.success, "subscriber B must still succeed")
        XCTAssertEqual(counter.cancelledCount, 0, "underlying fetch must not be cancelled while B is active")
        loader.shutdown()
    }

    func testFullCancellationCancelsUnderlyingFetch() async {
        let counter = FetchCounter()
        let loader = mockLoader(counter: counter, delay: .milliseconds(300))

        let taskA = Task { await loader.execute(mockRequest()) }
        await counter.waitUntilStarted()
        let taskB = Task { await loader.execute(mockRequest()) }

        taskA.cancel()
        taskB.cancel()

        let resultA = await taskA.value
        let resultB = await taskB.value
        XCTAssertNotNil(resultA.failure)
        XCTAssertNotNil(resultB.failure)

        // Give the underlying task a moment to observe cancellation.
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(counter.cancelledCount, 1, "underlying fetch must be cancelled once all subscribers cancel")
        loader.shutdown()
    }

    // MARK: Memory cache

    func testMemoryCacheHitSkipsFetcher() async {
        let counter = FetchCounter()
        let loader = mockLoader(
            counter: counter,
            delay: .milliseconds(0),
            cache: RealMemoryCache(maxSize: 1024 * 1024)
        )

        let first = await loader.execute(mockRequest())
        XCTAssertNotNil(first.success)
        XCTAssertEqual(counter.fetchCount, 1)

        let second = await loader.execute(mockRequest())
        XCTAssertNotNil(second.success)
        XCTAssertEqual(second.success?.dataSource, .memoryCache)
        XCTAssertEqual(counter.fetchCount, 1, "second load must be served from the memory cache")

        let hit = loader.memoryCacheHit(for: mockRequest())
        XCTAssertNotNil(hit, "synchronous fast path must find the cached image")
        XCTAssertEqual(hit?.dataSource, .memoryCache)
        loader.shutdown()
    }

    // MARK: Custom components

    private struct RecordingInterceptor: Interceptor {
        let log: LogBox
        let label: String

        func intercept(_ chain: any InterceptorChain) async -> ImageResult {
            log.append(label)
            return await chain.proceed()
        }
    }

    private struct PrefixMapper: Mapper {
        let log: LogBox
        func map(_ data: ImageData, options: DecodeOptions) -> ImageData? {
            guard case .urlString = data else { return nil }
            log.append("mapper")
            // Rewrite the URL so the keyer hashes different data.
            return .url(URL(string: "mock://rewritten-image")!)
        }
    }

    private struct CustomKeyer: Keyer {
        let log: LogBox
        func key(for data: ImageData, options: DecodeOptions) -> String? {
            log.append("keyer")
            return "custom-key"
        }
    }

    /// Sendable string log box shared across pipeline stages.
    private final class LogBox: @unchecked Sendable {
        private let lock = PlatformLock()
        private var items: [String] = []

        func append(_ item: String) {
            lock.withLock { items.append(item) }
        }

        var all: [String] {
            lock.withLock { items }
        }
    }

    func testCustomInterceptorMapperKeyerRunInOrder() async {
        let counter = FetchCounter()
        let log = LogBox()
        let registry = ComponentRegistry.newBuilder()
            .add(interceptor: RecordingInterceptor(log: log, label: "interceptor"))
            .add(mapper: PrefixMapper(log: log))
            .add(keyer: CustomKeyer(log: log))
            .add(fetcherFactory: MockFetcherFactory(counter: counter, delay: .milliseconds(0)))

        let loader = ImageLoaderBuilder()
            .components(registry)
            .memoryCache(RealMemoryCache(maxSize: 1024 * 1024))
            .build()

        let result = await loader.execute(mockRequest())
        XCTAssertNotNil(result.success)
        XCTAssertEqual(counter.fetchCount, 1)

        // Mapper/keyer also re-run for the coalescing key and the engine's
        // post-coalesce cache re-lookup; the interceptor runs exactly once
        // per execute.
        let logAll = log.all
        XCTAssertGreaterThanOrEqual(logAll.count, 4)
        XCTAssertEqual(Array(logAll.prefix(3)), ["interceptor", "mapper", "keyer"], "components must run in order")

        // The custom keyer's key must back the memory cache entry: a second
        // request hits the cache without a new fetch.
        let second = await loader.execute(mockRequest())
        XCTAssertNotNil(second.success)
        XCTAssertEqual(second.success?.dataSource, .memoryCache)
        XCTAssertEqual(counter.fetchCount, 1)

        // One interceptor pass per execute; on the second execute the interceptor
        // runs before the engine's memory-cache lookup (which invokes mapper+keyer).
        let finalLog = log.all
        XCTAssertEqual(finalLog.filter { $0 == "interceptor" }.count, 2, "interceptor runs once per execute")
        XCTAssertEqual(Array(finalLog.suffix(3)), ["interceptor", "mapper", "keyer"], "second execute hits cache after interceptor -> mapper -> keyer")
        loader.shutdown()
    }

    // MARK: Sizes in the memory cache

    /// A thumbnail that is in memory must not be handed out for a larger request, and a larger image serves a smaller one.
    func testSampledImageIsNotReusedForLargerSize() async {
        var ppm = Data("P6\n64 64\n255\n".utf8)
        ppm.append(Data(repeating: 90, count: 64 * 64 * 3))
        let loader = ImageLoaderBuilder().build()
        func load(_ side: Int?) async -> SuccessResult? {
            let request = ImageRequest(urlString: "data:image/x-portable-pixmap;base64,\(ppm.base64EncodedString())")
            return await loader.execute(side.map { request.size(FixedSizeResolver(size: .fixed($0, $0))) } ?? request).success
        }
        let small = await load(16), again = await load(16), large = await load(48), smaller = await load(20), full = await load(nil)
        XCTAssertEqual(small?.image.width, 16)
        XCTAssertEqual(again?.dataSource, .memoryCache)
        XCTAssertEqual(large?.image.width, 48)
        XCTAssertEqual(smaller?.dataSource, .memoryCache)
        XCTAssertEqual(full?.image.width, 64)
        loader.shutdown()
    }

    func testDefaultLoaderCanFetchFromTheNetwork() {
        let loader = ImageLoaderBuilder().build()
        let fetchers = loader.components.fetcherFactories.compactMap {
            $0.create(data: .url(URL(string: "https://example.com/a.png")!), options: DecodeOptions(), imageLoader: loader)
        }
        XCTAssertEqual(fetchers.count, 1)
        loader.shutdown()
    }

    // MARK: Built-in fetchers, end to end

    func testDataURIFetcherEndToEndWithPPM() async {
        let loader = ImageLoaderBuilder().build()
        let base64 = TestImages.ppm2x2.base64EncodedString()
        let request = ImageRequest(urlString: "data:image/x-portable-pixmap;base64,\(base64)")

        let result = await loader.execute(request)
        guard let success = result.success else {
            XCTFail("data URI load failed: \(String(describing: result.failure?.error))")
            return
        }
        XCTAssertEqual(success.image.width, 2)
        XCTAssertEqual(success.image.height, 2)
        XCTAssertEqual(success.dataSource, .memory)
        XCTAssertNotNil(loader.memoryCacheHit(for: request), "loaded image must be cached under a derived key")
        loader.shutdown()
    }

    func testFileFetcherEndToEndWithBMP() async throws {
        let loader = ImageLoaderBuilder().build()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tile-pipeline-\(UUID().uuidString).bmp")
        try TestImages.bmp2x2.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let result = await loader.execute(ImageRequest(filePath: url.path))
        guard let success = result.success else {
            XCTFail("file load failed: \(String(describing: result.failure?.error))")
            return
        }
        XCTAssertEqual(success.image.width, 2)
        XCTAssertEqual(success.image.height, 2)
        XCTAssertEqual(success.dataSource, .disk)

        // file:// URL form goes through the same fetcher.
        let urlResult = await loader.execute(ImageRequest(url: URL(fileURLWithPath: url.path)))
        XCTAssertNotNil(urlResult.success)

        // Missing files surface as .fileNotFound.
        let missing = await loader.execute(ImageRequest(filePath: "/nonexistent/tile-missing.bmp"))
        XCTAssertEqual(
            missing.failure?.error as? TileError,
            .fileNotFound("/nonexistent/tile-missing.bmp")
        )
        loader.shutdown()
    }
}

/// What layout gives: not a `FixedSizeResolver`, so the plain lookup can't know the size.
private struct LaidOutSize: SizeResolver { func size() async -> ImageSize { .fixed(16, 16) } }

final class SynchronousLookupTests: XCTestCase {
    func testADownSampledPictureIsFoundWithTheSizeLayoutGave() async {
        var ppm = Data("P6\n64 64\n255\n".utf8)
        ppm.append(Data(repeating: 90, count: 64 * 64 * 3))
        let loader = ImageLoaderBuilder().diskCache(nil).build()
        let request = ImageRequest(urlString: "data:image/x-portable-pixmap;base64,\(ppm.base64EncodedString())").size(LaidOutSize())
        guard case .success(let loaded) = await loader.execute(request) else { return XCTFail("not loaded") }
        XCTAssertEqual(loaded.image.width, 16)
        XCTAssertNotNil(loader.memoryCacheHit(for: request, size: .fixed(16, 16)))
        // Without it the thumbnail may be too small for the original size, and is left to the asynchronous path.
        XCTAssertNil(loader.memoryCacheHit(for: request))
    }

    func testATransformedPictureIsNotHandedToAPlainRequest() async throws {
        var ppm = Data("P6\n4 2\n255\n".utf8)
        ppm.append(Data(repeating: 90, count: 4 * 2 * 3))
        let loader = ImageLoaderBuilder().build()
        let plain = ImageRequest(urlString: "data:image/x-portable-pixmap;base64,\(ppm.base64EncodedString())")
        for (request, width) in [(plain.transformations([CircleCropTransformation()]), 2), (plain, 4), (plain, 4)] {
            guard case .success(let result) = await loader.execute(request) else { return XCTFail("\(width)") }
            XCTAssertEqual((result.image as? BitmapImage)?.width, width)
        }
    }
}
