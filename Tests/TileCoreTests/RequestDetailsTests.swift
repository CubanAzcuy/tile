#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif
import XCTest
#if canImport(ImageIO)
import CoreGraphics
import ImageIO
#endif
@testable import TileCore

private let onePixelPNG = Data(base64Encoded:
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
)!

/// Takes its time, also when it is cancelled, as a running decode does.
private struct StubbornFetcher: Fetcher, FetcherFactory {
    let started: AsyncSemaphore
    func create(data: ImageData, options: DecodeOptions, imageLoader: any ImageLoader) -> (any Fetcher)? { self }
    func fetch() async throws -> FetchResult {
        started.signal()
        await Task.detached { try? await Task.sleep(for: .milliseconds(200)) }.value
        try Task.checkCancellation()
        return .image(BitmapImage(width: 2, height: 2), isSampled: false, dataSource: .memory)
    }
}

final class RequestDetailsTests: XCTestCase {
    private let url = URL(string: "https://example.com/private.png")!

    private func folder() -> RealDiskCache {
        RealDiskCache(directory: FileManager.default.temporaryDirectory.appendingPathComponent("TileRequestTests-\(UInt64.random(in: 0 ... .max))"))
    }

    private func loader(_ client: MockNetworkClient, _ disk: RealDiskCache, policy: CachePolicy = .enabled) -> RealImageLoader {
        let builder = ImageLoaderBuilder().memoryCache(nil).diskCache(disk)
            .components(ComponentRegistry.Builder().add(keyer: DefaultKeyer()).addNetwork(client: client).add(decoderFactory: PNGDecoderFactory()))
        builder.defaultDiskCachePolicy = policy
        return builder.build()
    }

    func testTheHeadersOfARequestAreSent() async {
        let client = MockNetworkClient(fallbackBody: onePixelPNG)
        let result = await loader(client, folder()).execute(ImageRequest(url: url).addHeader(name: "Authorization", value: "Bearer x"))
        XCTAssertNotNil(result.success)
        XCTAssertEqual(client.executedRequests.first?.headers["Authorization"], "Bearer x")
    }

    func testARequestThatMustNotBeStoredIsNot() async {
        let client = MockNetworkClient(fallbackBody: onePixelPNG), disk = folder()
        let result = await loader(client, disk).execute(ImageRequest(url: url).diskCachePolicy(.disabled))
        XCTAssertNotNil(result.success)
        XCTAssertEqual(disk.size, 0)
        // The loader's own setting counts the same.
        let other = await loader(client, disk, policy: .disabled).execute(ImageRequest(url: url))
        XCTAssertNotNil(other.success)
        XCTAssertEqual(disk.size, 0)
    }

    func testThePictureIsStoredUnderTheKeyOfTheRequest() async throws {
        let client = MockNetworkClient(fallbackBody: onePixelPNG), disk = folder()
        _ = await loader(client, disk).execute(ImageRequest(url: url).diskCacheKey("mine"))
        let stored = try disk.openSnapshot(key: "mine")
        XCTAssertNotNil(stored)
        stored?.close()
    }

    func testWhoComesBackAfterEveryoneLeftGetsThePicture() async throws {
        let started = AsyncSemaphore(permits: 0)
        let loader = ImageLoaderBuilder().memoryCache(nil)
            .components(ComponentRegistry.Builder().add(keyer: DefaultKeyer()).add(fetcherFactory: StubbornFetcher(started: started))).build()
        let request = ImageRequest(url: url)
        let first = Task { await loader.execute(request) }
        try await started.wait()
        first.cancel()
        _ = await first.value
        let second = await loader.execute(request)          // the first one is still unwinding
        XCTAssertNotNil(second.success)
    }

    #if canImport(ImageIO)
    private func jpeg(_ width: Int, _ height: Int, orientation: Int = 1) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let data = NSMutableData()
        let target = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(target, try XCTUnwrap(context.makeImage()), [kCGImagePropertyOrientation: orientation] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(target))
        return data as Data
    }

    private func decoded(_ data: Data, _ size: ImageSize, _ scale: Scale) async throws -> DecodeResult {
        let decoder = try XCTUnwrap(ImageIODecoderFactory().create(source: .memory(data, mimeType: "image/jpeg"),
                                                                   options: DecodeOptions(size: size, scale: scale)))
        return try await decoder.decode()
    }

    func testAPictureThatFillsItsBoxIsLargeEnoughForIt() async throws {
        let data = try jpeg(2000, 1000)
        let fill = try await decoded(data, .fixed(200, 300), .fill)
        XCTAssertEqual([fill.image.width, fill.image.height], [600, 300])
        XCTAssertTrue(MemoryCacheEntry(image: fill.image, extras: [MemoryCacheEntry.sampledKey: "1"])
            .isLargeEnough(for: .fixed(200, 300), scale: .fill, precision: .automatic))
        let fit = try await decoded(data, .fixed(200, 300), .fit)
        XCTAssertEqual([fit.image.width, fit.image.height], [200, 100])
        // Never larger than the source.
        let large = try await decoded(data, .fixed(4000, 4000), .fill)
        XCTAssertEqual([large.image.width, large.image.height], [2000, 1000])
        XCTAssertFalse(large.isSampled)
    }

    func testAPhotoOnItsSideIsMeasuredAsItIsShown() async throws {
        let data = try jpeg(2000, 1000, orientation: 6)         // shown as 1000 x 2000
        let fill = try await decoded(data, .fixed(200, 300), .fill)
        XCTAssertEqual([fill.image.width, fill.image.height], [200, 400])
        let whole = try await decoded(data, .original, .fit)
        XCTAssertEqual([whole.image.width, whole.image.height], [1000, 2000])
        XCTAssertFalse(whole.isSampled)
    }
    #endif
}
