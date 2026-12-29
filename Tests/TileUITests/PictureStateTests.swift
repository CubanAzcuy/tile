import XCTest
@testable import TileCore
import SwiftMultiplatformRuntime
import SwiftMultiplatform
@testable import TileUI

/// Answers `execute` when told to, and remembers what it has in memory.
private final class HeldLoader: ImageLoader, @unchecked Sendable {
    let memoryCache: (any MemoryCache)? = nil
    let diskCache: (any DiskCache)? = nil
    let components = ComponentRegistry(interceptors: [], mappers: [], keyers: [], fetcherFactories: [], decoderFactories: [])
    private let lock = PlatformLock()
    private var waiting: [CheckedContinuation<ImageResult, Never>] = []
    private(set) var asked: [ImageRequest] = []
    /// What is in memory, for the size it is asked with.
    var inMemory: (@Sendable (ImageRequest, ImageSize?) -> SuccessResult?)?

    var waitingCount: Int { lock.withLock { waiting.count } }
    var askedCount: Int { lock.withLock { asked.count } }
    func enqueue(_ request: ImageRequest) -> DisposableImageTask { preconditionFailure("not used") }
    func execute(_ request: ImageRequest) async -> ImageResult {
        await withCheckedContinuation { c in lock.withLock { asked.append(request); waiting.append(c) } }
    }
    func answer(_ result: ImageResult) {
        let next = lock.withLock { waiting.removeFirst() }
        next.resume(returning: result)
    }
    func memoryCacheHit(for request: ImageRequest) -> SuccessResult? { inMemory?(request, nil) }
    func memoryCacheHit(for request: ImageRequest, size: ImageSize) -> SuccessResult? { inMemory?(request, size) }
    func shutdown() {}
}

private func picture(_ tag: Int) -> BitmapImage {
    BitmapImage(width: 2, height: 2, pixels: Data(repeating: UInt8(tag), count: 16))
}

#if os(Linux)
/// Pictures are made by Skia, which the first window of an app starts, or the first page of a test.
func startSkia() throws { try runComposeUiTest { t in try t.setContent {} } }
#endif

final class PictureStateTests: XCTestCase {
    #if os(Linux)
    override func setUpWithError() throws { try startSkia() }
    #endif

    private func turn(until done: () -> Bool = { false }, seconds: TimeInterval = 3) {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
    }

    private func shown(_ controller: AsyncImageController) -> TileImage? {
        if case .success(let result) = controller.state.untrackedValue { return result.image }
        return nil
    }

    /// The old picture arrives while the main thread is busy giving the cell another one.
    func testALatePictureDoesNotReplaceTheNewRequests() {
        let loader = HeldLoader(), controller = AsyncImageController()
        let old = ImageRequest(urlString: "old"), new = ImageRequest(urlString: "new"), newPicture = picture(2)
        controller.update(request: old, imageLoader: loader)
        controller.onRemembered()
        turn(until: { loader.waitingCount == 1 })
        loader.answer(.success(SuccessResult(image: picture(1), request: old, dataSource: .network)))
        Thread.sleep(forTimeInterval: 0.1)          // its result is ready, and waits for the main thread
        loader.inMemory = { request, _ in SuccessResult(image: newPicture, request: request, dataSource: .memoryCache) }
        controller.update(request: new, imageLoader: loader)
        turn(seconds: 0.2)
        XCTAssertTrue(shown(controller) === newPicture)
    }

    /// The size comes from layout: a picture in memory is there at once, without waiting for the load.
    func testAPictureInMemoryIsShownInTheFrameThatMeasuresIt() {
        let loader = HeldLoader(), controller = AsyncImageController(), resolver = ConstraintsSizeResolver(), kept = picture(3)
        loader.inMemory = { request, size in
            size == .fixed(200, 300) ? SuccessResult(image: kept, request: request, dataSource: .memoryCache) : nil
        }
        controller.update(request: ImageRequest(urlString: "poster").size(resolver), imageLoader: loader)
        controller.onRemembered()
        XCTAssertNil(shown(controller))
        resolver.setConstraints(width: 200, height: 300)
        XCTAssertTrue(shown(controller) === kept)
        // Another picture in the same cell: the size is known already.
        let next = picture(4)
        loader.inMemory = { request, size in
            size == .fixed(200, 300) ? SuccessResult(image: next, request: request, dataSource: .memoryCache) : nil
        }
        controller.update(request: ImageRequest(urlString: "next").size(resolver), imageLoader: loader)
        XCTAssertTrue(shown(controller) === next)
    }

    func testAnAppWithoutALoaderOfItsOwnKeepsPicturesOnDisk() {
        XCTAssertNotNil(ImageLoaderBuilder().platformDefaults().build().diskCache)
    }

    #if canImport(UIKit) || os(Android) || os(Linux)
    func testComposingAgainLeavesThePictureAsItIs() {
        let loader = HeldLoader(), painter = AsyncImagePainter(), request = ImageRequest(urlString: "a")
        painter.bind(request: request, imageLoader: loader)
        painter.onRemembered()
        turn(until: { loader.waitingCount == 1 })
        loader.answer(.success(SuccessResult(image: picture(5), request: request, dataSource: .network)))
        turn(until: { painter.currentPainter.untrackedValue != nil })
        let first = painter.currentPainter.untrackedValue
        XCTAssertNotNil(first)
        for _ in 0..<10 { painter.bind(request: request, imageLoader: loader) }
        turn(seconds: 0.2)
        XCTAssertTrue(painter.currentPainter.untrackedValue === first)
        XCTAssertEqual(loader.askedCount, 1)
    }

    func testAPictureIsMadeReadyToDrawOnce() {
        let image = picture(6)
        let bitmap = image.keptSwiftMultiplatformBitmap()
        XCTAssertNotNil(bitmap)
        XCTAssertTrue(image.keptSwiftMultiplatformBitmap() === bitmap)
    }

    func testThePainterTakesTheLoaderAroundIt() {
        let loader = HeldLoader(), recomposer = Recomposer()
        let composition = Composition(rootNode: NSObject(), applier: StubApplier(), recomposer: recomposer)
        defer { composition.dispose() }
        composition.setContent {
            CompositionLocalProvider(LocalImageLoader.provides(loader)) {
                _ = rememberAsyncImagePainter(request: ImageRequest(urlString: "b"))
            }
        }
        turn(until: { loader.askedCount == 1 })
        XCTAssertEqual(loader.askedCount, 1)
    }
    #endif
}
