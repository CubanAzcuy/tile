#if TILE_NO_FOUNDATION && (os(Android) || os(Linux))
import SwiftMultiplatformFoundation
#else
import Foundation
#endif
@testable import TileCore
import XCTest

/// Writes the body to the file it is given, as `SwiftMultiplatformHttpNetworkClient` does.
private final class FileClient: StreamingNetworkClient, @unchecked Sendable {
    var status = 200, headers = ["Cache-Control": "max-age=60"], downloads = 0, executes = 0, breaks = false
    let body = Data((0..<100_000).map { UInt8(truncatingIfNeeded: $0) })

    func execute(_ request: NetworkRequest) async throws -> NetworkResponse {
        executes += 1
        return NetworkResponse(statusCode: status, headers: headers, body: body)
    }
    func download(_ request: NetworkRequest, to file: URL) async throws -> NetworkResponse {
        downloads += 1
        if status != 200 { return NetworkResponse(statusCode: status, headers: headers, body: Data()) }
        if breaks {
            try Data(body.prefix(10)).write(to: file, options: [.atomic])
            throw CancellationError()
        }
        try body.write(to: file, options: [.atomic])
        return NetworkResponse(statusCode: status, headers: headers, body: Data())
    }
}

final class StreamingTests: XCTestCase {
    private func run(_ client: FileClient) async throws -> (ImageSource?, [String], URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tile-stream-\(UUID().uuidString)")
        let cache = RealDiskCache(directory: folder)
        let loader = ImageLoaderBuilder().diskCache(cache).build()
        let factory = HTTPFetcherFactory(client: client, retryPolicy: .none)
        let fetcher = factory.create(data: .url(URL(string: "https://example.com/a.png")!), options: DecodeOptions(), imageLoader: loader)!
        var source: ImageSource?
        if case .source(let s, _, _) = try? await fetcher.fetch() { source = s }
        let names = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).map(\.lastPathComponent)
        return (source, names, folder)
    }

    func testTheFileMovesIntoTheCache() async throws {
        let client = FileClient()
        let (source, names, folder) = try await run(client)
        XCTAssertEqual(try source?.readData(), client.body)
        XCTAssertNotNil(source?.fileURL)
        XCTAssertEqual(names.map { String($0.suffix(2)) }.sorted(), [".0", ".1"])
        XCTAssertEqual(RealDiskCache(directory: folder).size > 100_000, true)
        XCTAssertEqual([client.downloads, client.executes], [1, 0])
        source?.close()
        try FileManager.default.removeItem(at: folder)
    }

    func testNoStoreKeepsNothing() async throws {
        let client = FileClient()
        client.headers = ["Cache-Control": "no-store"]
        let (source, names, folder) = try await run(client)
        XCTAssertEqual(try source?.readData(), client.body)
        XCTAssertNil(source?.fileURL)
        XCTAssertEqual(names, [])
        try FileManager.default.removeItem(at: folder)
    }

    func testADownloadThatBreaksHalfWayLeavesNothing() async throws {
        let client = FileClient()
        client.breaks = true
        let (source, names, folder) = try await run(client)
        XCTAssertNil(source)
        XCTAssertEqual(names, [])
        XCTAssertEqual(client.downloads, 1)
        try FileManager.default.removeItem(at: folder)
    }

    func testAFailureLeavesNothing() async throws {
        let client = FileClient()
        client.status = 404
        let (source, names, folder) = try await run(client)
        XCTAssertNil(source)
        XCTAssertEqual(names, [])
        XCTAssertEqual([client.downloads, client.executes], [1, 0], "failed after asking")
        try FileManager.default.removeItem(at: folder)
    }
}
