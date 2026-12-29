import XCTest
import TileCore
import SwiftMultiplatformRuntime
@testable import TileUI

// MARK: - Test doubles

private func makeImage(tag: Int) -> BitmapImage {
    BitmapImage(width: 2, height: 2, pixels: Data(repeating: UInt8(tag), count: 4 * 4))
}

private func makeSuccess(tag: Int, dataSource: DataSource = .memory, request: ImageRequest) -> SuccessResult {
    SuccessResult(image: makeImage(tag: tag), request: request, dataSource: dataSource)
}

/// Suspends `execute` until released; observes cancellation.
private final class Gate: @unchecked Sendable {
    func wait() async throws {
        try await semaphore.wait()
    }

    func release() {
        semaphore.signal()
    }

    private let semaphore = AsyncSemaphore(permits: 0)
}

private final class StubImageLoader: ImageLoader, @unchecked Sendable {
    let memoryCache: (any MemoryCache)? = nil
    let diskCache: (any DiskCache)? = nil
    let components = ComponentRegistry(
        interceptors: [], mappers: [], keyers: [], fetcherFactories: [], decoderFactories: []
    )

    var hit: SuccessResult?
    var result: ImageResult
    var answer: (@Sendable (ImageRequest) -> ImageResult)?
    var gate: Gate?
    var onStart: (@Sendable () -> Void)?

    private let lock = PlatformLock()
    private nonisolated(unsafe) var startCount = 0
    private nonisolated(unsafe) var cancelCount = 0
    var cancelledCount: Int { lock.withLock { cancelCount } }

    init(result: ImageResult) {
        self.result = result
    }

    var startedCount: Int {
        lock.withLock { startCount }
    }

    func enqueue(_ request: ImageRequest) -> DisposableImageTask {
        preconditionFailure("enqueue is not used by AsyncImageController")
    }

    func execute(_ request: ImageRequest) async -> ImageResult {
        lock.withLock {
            startCount += 1
        }
        onStart?()
        if let gate {
            do {
                try await gate.wait()
            } catch {
                lock.withLock { cancelCount += 1 }
                return .failure(ErrorResult(image: nil, request: request, error: TileError.cancelled))
            }
        }
        return answer?(request) ?? result
    }

    func memoryCacheHit(for request: ImageRequest) -> SuccessResult? {
        hit
    }

    func shutdown() {}
}

final class StubApplier: Applier {
    func onBeginChanges() {}
    func insert(parent: AnyObject, index: Int, node: AnyObject) {}
    func insertTopDown(parent: AnyObject, index: Int, node: AnyObject) {}
    func insertBottomUp(parent: AnyObject, index: Int, node: AnyObject) {}
    func remove(parent: AnyObject, index: Int, count: Int) {}
    func move(parent: AnyObject, from: Int, to: Int, count: Int) {}
    func onEndChanges() {}
    func clear() {}
}

// MARK: - ConstraintsSizeResolver

final class ConstraintsSizeResolverTests: XCTestCase {
    func testSuspendsUntilConstraintsAreSet() async {
        let resolver = ConstraintsSizeResolver()
        async let size = resolver.size()
        try? await Task.sleep(nanoseconds: 50_000_000)
        resolver.setConstraints(width: 200, height: 100)
        let resolved = await size
        XCTAssertEqual(resolved, .fixed(200, 100))
    }

    func testReturnsImmediatelyWhenConstraintsAlreadySet() async {
        let resolver = ConstraintsSizeResolver()
        resolver.setConstraints(width: 200, height: 100)
        let resolved = await resolver.size()
        XCTAssertEqual(resolved, .fixed(200, 100))
    }

    func testResolvesToOriginalOnCancellation() async {
        let resolver = ConstraintsSizeResolver()
        let task = Task { await resolver.size() }
        try? await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        let resolved = await task.value
        XCTAssertEqual(resolved, .original)
    }
}

// MARK: - SingletonImageLoader

final class SingletonImageLoaderTests: XCTestCase {
    func testSetSafeSetAndReset() {
        SingletonImageLoader.reset()
        defer { SingletonImageLoader.reset() }

        // Lazily builds a default.
        let first = SingletonImageLoader.get()
        XCTAssertTrue(SingletonImageLoader.get() === first)

        // After reset, setSafe installs only when nothing is set yet.
        SingletonImageLoader.reset()
        let custom = StubImageLoader(result: .failure(ErrorResult(
            image: nil, request: ImageRequest(urlString: "stub"), error: TileError.cancelled
        )))
        XCTAssertTrue(SingletonImageLoader.setSafe { custom })
        XCTAssertTrue(SingletonImageLoader.get() === custom)

        XCTAssertFalse(SingletonImageLoader.setSafe { custom })
        XCTAssertTrue(SingletonImageLoader.get() === custom)

        // set replaces unconditionally.
        let replacement = StubImageLoader(result: .success(makeSuccess(tag: 0, request: ImageRequest(urlString: "x"))))
        SingletonImageLoader.set(replacement)
        XCTAssertTrue(SingletonImageLoader.get() === replacement)

        // reset drops the explicit loader; get() builds a fresh default.
        SingletonImageLoader.reset()
        let after = SingletonImageLoader.get()
        XCTAssertFalse(after === custom)
        XCTAssertFalse(after === replacement)
        XCTAssertFalse(after === first)
    }
}

// MARK: - AsyncImageController

final class AsyncImageControllerTests: XCTestCase {
    private func waitUntil(
        _ condition: @autoclosure () -> Bool,
        timeout: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(condition(), "timed out waiting for condition", file: file, line: line)
    }

    /// Runs the main run loop briefly so scheduled `@MainActor` work executes.
    private func pumpMain(seconds: TimeInterval) {
        RunLoop.main.run(until: .init(timeIntervalSinceNow: seconds))
    }

    func testLoadingThenSuccess() async {
        let request = ImageRequest(urlString: "success")
        let gate = Gate()
        let loader = StubImageLoader(result: .success(makeSuccess(tag: 1, request: request)))
        loader.gate = gate
        let controller = AsyncImageController()
        let sawSuccess = expectation(description: "success state")
        controller.onState = { state in
            if case .success = state { sawSuccess.fulfill() }
        }

        controller.update(request: request, imageLoader: loader)
        controller.onRemembered()
        await waitUntil(loader.startedCount == 1)
        if case .loading = controller.state.value {} else {
            XCTFail("expected loading, got \(controller.state.value)")
        }

        gate.release()
        await fulfillment(of: [sawSuccess], timeout: 5)
        if case .success(let result) = controller.state.value {
            XCTAssertEqual(result.dataSource, .memory)
        } else {
            XCTFail("expected success, got \(controller.state.value)")
        }
    }

    func testLoadingThenError() async {
        let request = ImageRequest(urlString: "error")
        let loader = StubImageLoader(result: .failure(ErrorResult(
            image: nil, request: request, error: TileError.networkError(statusCode: 500, message: "boom")
        )))
        let controller = AsyncImageController()
        let sawError = expectation(description: "error state")
        controller.onState = { state in
            if case .error = state { sawError.fulfill() }
        }

        controller.update(request: request, imageLoader: loader)
        controller.onRemembered()
        await fulfillment(of: [sawError], timeout: 5)
        if case .error(let result) = controller.state.value {
            XCTAssertTrue(result.error is TileError)
        } else {
            XCTFail("expected error, got \(controller.state.value)")
        }
    }

    func testSynchronousMemoryCacheHitNeverEntersLoading() {
        let request = ImageRequest(urlString: "warm")
        let loader = StubImageLoader(result: .failure(ErrorResult(
            image: nil, request: request, error: TileError.cancelled
        )))
        loader.hit = makeSuccess(tag: 2, dataSource: .memoryCache, request: request)
        let controller = AsyncImageController()
        final class Flag: @unchecked Sendable { var value = false }
        let sawLoading = Flag()
        controller.onState = { state in
            if case .loading = state { sawLoading.value = true }
        }

        controller.update(request: request, imageLoader: loader)
        if case .success(let result) = controller.state.value {
            XCTAssertEqual(result.dataSource, .memoryCache)
        } else {
            XCTFail("expected immediate success, got \(controller.state.value)")
        }
        controller.onRemembered()
        if case .success = controller.state.value {} else {
            XCTFail("expected success after onRemembered, got \(controller.state.value)")
        }
        XCTAssertFalse(sawLoading.value, "must never flash .loading on a warm-cache hit")
        XCTAssertEqual(loader.startedCount, 0)
    }

    func testOnForgottenCancelsInFlightLoad() async {
        let request = ImageRequest(urlString: "forget")
        let gate = Gate()
        let loader = StubImageLoader(result: .success(makeSuccess(tag: 3, request: request)))
        loader.gate = gate
        let controller = AsyncImageController()
        controller.update(request: request, imageLoader: loader)
        controller.onRemembered()
        await waitUntil(loader.startedCount == 1)

        controller.onForgotten()
        await waitUntil(loader.cancelledCount == 1)        // before the gate opens: the load was cancelled, not only ignored
        gate.release()
        try? await Task.sleep(nanoseconds: 100_000_000)
        if case .loading = controller.state.value {} else {
            XCTFail("forgotten controller must not advance past .loading, got \(controller.state.value)")
        }
    }

    func testUpdateWithNewRequestRestartsAndEquivalentRequestDoesNot() async {
        let first = ImageRequest(urlString: "a")
        let second = ImageRequest(urlString: "b")
        let gate = Gate()
        let loader = StubImageLoader(result: .success(makeSuccess(tag: 4, request: first)))
        loader.gate = gate
        let controller = AsyncImageController()
        controller.update(request: first, imageLoader: loader)
        controller.onRemembered()
        await waitUntil(loader.startedCount == 1)

        // An equivalent request does not restart.
        let equivalent = ImageRequest(urlString: "a").headers(["ignored": "no"]) // differs only via delegate below
        controller.update(
            request: equivalent,
            imageLoader: loader,
            equalityDelegate: LenientURLDelegate()
        )
        try? await Task.sleep(nanoseconds: 100_000_000)          // a wrong restart has the time to start
        XCTAssertEqual(loader.startedCount, 1, "equivalent request must not restart")

        // A different request cancels the previous load and starts a new one.
        loader.result = .success(makeSuccess(tag: 5, dataSource: .network, request: second))
        let sawNewResult = expectation(description: "second result")
        controller.onState = { state in
            if case .success(let result) = state, result.dataSource == .network {
                sawNewResult.fulfill()
            }
        }
        controller.update(request: second, imageLoader: loader)
        await waitUntil(loader.startedCount == 2)

        gate.release()
        await fulfillment(of: [sawNewResult], timeout: 5)
        if case .success(let result) = controller.state.value {
            XCTAssertEqual(result.dataSource, .network)
        } else {
            XCTFail("expected second request's success, got \(controller.state.value)")
        }
    }

    /// Each result must be its own request's: an old one must not be shown over a newer one.
    func testQuickChangesEndOnTheLastRequest() async {
        let loader = StubImageLoader(result: .success(makeSuccess(tag: 0, request: ImageRequest(urlString: "0"))))
        loader.answer = { .success(makeSuccess(tag: 1, request: $0)) }
        let controller = AsyncImageController()
        controller.update(request: ImageRequest(urlString: "0"), imageLoader: loader)
        controller.onRemembered()
        for i in 1...200 {
            controller.update(request: ImageRequest(urlString: "\(i)"), imageLoader: loader)
            if i % 7 == 0 { await Task.yield() }
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        guard case .success(let shown) = controller.state.value else { return XCTFail("got \(controller.state.value)") }
        XCTAssertEqual(shown.request.data, ImageRequest(urlString: "200").data)
    }

    func testRestartReloadsCurrentRequest() async {
        let request = ImageRequest(urlString: "restart")
        let loader = StubImageLoader(result: .success(makeSuccess(tag: 6, request: request)))
        let controller = AsyncImageController()
        let firstSuccess = stateIsSuccess(controller)
        controller.update(request: request, imageLoader: loader)
        controller.onRemembered()
        await waitUntil(loader.startedCount == 1)
        await fulfillment(of: [firstSuccess], timeout: 5)

        let reloaded = expectation(description: "reloaded")
        controller.onState = { state in
            if case .success = state { reloaded.fulfill() }
        }
        controller.restart()
        await waitUntil(loader.startedCount == 2)
        await fulfillment(of: [reloaded], timeout: 5)
    }

    private func stateIsSuccess(_ controller: AsyncImageController) -> XCTestExpectation {
        let e = expectation(description: "success")
        controller.onState = { state in
            if case .success = state { e.fulfill() }
        }
        return e
    }
}

/// Compares requests by URL string only, so header-only differences count as equivalent.
private struct LenientURLDelegate: AsyncImageModelEqualityDelegate {
    func equals(_ lhs: ImageRequest, _ rhs: ImageRequest) -> Bool {
        lhs.url == rhs.url
    }
}

// MARK: - Composition integration

final class CompositionIntegrationTests: XCTestCase {
    func testLocalImageLoaderAndRememberAsyncImageControllerInsideComposition() {
        let request = ImageRequest(urlString: "compose")
        let defaultLoader = StubImageLoader(result: .failure(ErrorResult(
            image: nil, request: request, error: TileError.cancelled
        )))
        let providedLoader = StubImageLoader(result: .success(makeSuccess(tag: 7, request: request)))
        SingletonImageLoader.set(defaultLoader)
        defer { SingletonImageLoader.reset() }

        let composition = Composition(
            rootNode: NSObject(),
            applier: StubApplier(),
            recomposer: Recomposer()
        )
        defer { composition.dispose() }

        final class Capture: @unchecked Sendable {
            var localLoader: (any ImageLoader)?
            var controller: AsyncImageController?
        }
        let capture = Capture()

        composition.setContent {
            capture.localLoader = LocalImageLoader.current
            let controller = rememberAsyncImageController(
                request: request,
                imageLoader: providedLoader,
                onState: { _ in }
            )
            capture.controller = controller
        }

        XCTAssertTrue(capture.localLoader === defaultLoader, "LocalImageLoader must default to the singleton")
        XCTAssertNotNil(capture.controller)

        // onRemembered ran after apply; the success result lands on the main actor.
        let deadline = Date().addingTimeInterval(0.5)
        while Date() < deadline {
            if case .success = capture.controller?.state.value { break }
            RunLoop.main.run(until: .init(timeIntervalSinceNow: 0.01))
        }
        if case .success(let result) = capture.controller?.state.value {
            XCTAssertEqual(result.dataSource, .memory)
        } else {
            XCTFail("expected controller success inside composition, got \(String(describing: capture.controller?.state.value))")
        }
        // Providing a custom LocalImageLoader is observable.
        final class Read: @unchecked Sendable {
            var loader: (any ImageLoader)?
        }
        let read = Read()
        composition.setContent {
            CompositionLocalProvider(LocalImageLoader.provides(providedLoader)) {
                read.loader = LocalImageLoader.current
            }
        }
        XCTAssertTrue(read.loader === providedLoader)
    }
}

// MARK: - AsyncImagePainter

// The painter exists on iOS, tvOS, Catalyst, Android and Linux only: these cases don't run with `swift test` on a Mac.
#if canImport(UIKit) || os(Android) || os(Linux)
import SwiftMultiplatform

@MainActor
final class AsyncImagePainterTests: XCTestCase {
    #if os(Linux)
    override func setUpWithError() throws { try startSkia() }
    #endif
    private func shown(_ painter: AsyncImagePainter, result: ImageResult) async {
        let loader = StubImageLoader(result: result)
        painter.bind(request: ImageRequest(urlString: "p"), imageLoader: loader)
        painter.onRemembered()
        for _ in 0..<500 {
            if case .success = painter.state.value { break }
            if case .error = painter.state.value { break }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        try? await Task.sleep(nanoseconds: 100_000_000)          // the conversion
    }

    func testAFailureShowsTheErrorPainter() async {
        let bad = ColorPainter(Color(0xFFFF0000))
        let painter = AsyncImagePainter(error: bad)
        await shown(painter, result: .failure(ErrorResult(image: nil, request: ImageRequest(urlString: "p"), error: TileError.cancelled)))
        XCTAssertTrue(painter.currentPainter.value === bad)
    }

    func testAFailureWithoutAnErrorPainterShowsTheFallback() async {
        let fallback = ColorPainter(Color(0xFF00FF00))
        let painter = AsyncImagePainter(fallback: fallback)
        await shown(painter, result: .failure(ErrorResult(image: nil, request: ImageRequest(urlString: "p"), error: TileError.cancelled)))
        XCTAssertTrue(painter.currentPainter.value === fallback)
    }

    func testASuccessShowsThePicture() async {
        let painter = AsyncImagePainter(placeholder: ColorPainter(Color(0xFF0000FF)))
        await shown(painter, result: .success(makeSuccess(tag: 9, dataSource: .network, request: ImageRequest(urlString: "p"))))
        // From the network it fades in first; the picture alone is what stays.
        for _ in 0..<200 where !(painter.currentPainter.value is BitmapPainter) { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(painter.currentPainter.value is BitmapPainter, "\(String(describing: painter.currentPainter.value))")
    }
}
#endif
