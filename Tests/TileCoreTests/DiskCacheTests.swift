import XCTest
@testable import TileCore

final class DiskCacheTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TileDiskCacheTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeCache(maxSize: Int64 = 256 * 1024 * 1024) -> RealDiskCache {
        RealDiskCache(directory: directory, maxSize: maxSize)
    }

    // MARK: - Leftovers

    func testLeftoversOfACutOffWriteAreRemovedAtTheStart() throws {
        let first = makeCache()
        guard let editor = try first.openEditor(key: "kept") else { return XCTFail("editor must open") }
        try editor.writeData(Data("payload".utf8))
        try editor.writeMetadata(Data("{}".utf8))
        try editor.commit()
        for name in ["a.tmp", "b.download", "alone.1"] {
            try Data("x".utf8).write(to: directory.appendingPathComponent(name))
        }

        let cache = makeCache()
        let snapshot = try cache.openSnapshot(key: "kept")
        XCTAssertNotNil(snapshot)
        XCTAssertNotNil(try snapshot?.readMetadata())
        snapshot?.close()
        let left = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertFalse(left.contains { $0.hasSuffix(".tmp") || $0.hasSuffix(".download") || $0 == "alone.1" }, "\(left)")
    }

    // MARK: - Editor commit / abort

    func testEditorCommitWritesDataAndMetadata() throws {
        let cache = makeCache()
        let payload = Data("payload".utf8)
        let metadata = Data(#"{"content-type":"image/png"}"#.utf8)

        guard let editor = try cache.openEditor(key: "k") else {
            return XCTFail("editor must open for a fresh key")
        }
        try editor.writeData(payload)
        try editor.writeMetadata(metadata)
        try editor.commit()

        guard let snapshot = try cache.openSnapshot(key: "k") else {
            return XCTFail("committed entry must be readable")
        }
        defer { snapshot.close() }
        XCTAssertEqual(try snapshot.readData(), payload)
        XCTAssertEqual(try snapshot.readMetadata(), metadata)
    }

    func testEditorAbortKeepsPreviousValue() throws {
        let cache = makeCache()
        let first = Data("first".utf8)

        guard let editor1 = try cache.openEditor(key: "k") else {
            return XCTFail("first editor must open")
        }
        try editor1.writeData(first)
        try editor1.commit()

        guard let editor2 = try cache.openEditor(key: "k") else {
            return XCTFail("second editor must open after commit")
        }
        try editor2.writeData(Data("second".utf8))
        editor2.abort()

        guard let snapshot = try cache.openSnapshot(key: "k") else {
            return XCTFail("previously committed entry must survive abort")
        }
        defer { snapshot.close() }
        XCTAssertEqual(try snapshot.readData(), first)
    }

    func testAbortOnFreshKeyLeavesNoEntry() throws {
        let cache = makeCache()
        guard let editor = try cache.openEditor(key: "k") else {
            return XCTFail("editor must open")
        }
        try editor.writeData(Data("x".utf8))
        editor.abort()

        XCTAssertNil(try cache.openSnapshot(key: "k"))
        XCTAssertEqual(cache.size, 0)
    }

    // MARK: - Per-key exclusivity / snapshot isolation

    func testEditorBlockedWhileSnapshotOpen() throws {
        let cache = makeCache()
        guard let editor = try cache.openEditor(key: "k") else {
            return XCTFail("editor must open")
        }
        try editor.writeData(Data("payload".utf8))
        try editor.commitAndOpenSnapshot()

        guard let snapshot = try cache.openSnapshot(key: "k") else {
            return XCTFail("snapshot must open")
        }
        defer { snapshot.close() }

        // A second editor must not open while the snapshot is held.
        XCTAssertNil(try cache.openEditor(key: "k"), "open snapshot must block editors for the key")

        snapshot.close()
        XCTAssertNotNil(try cache.openEditor(key: "k"), "closing the snapshot must free the key")
    }

    func testConcurrentEditorsForSameKeyAreExclusive() throws {
        let cache = makeCache()
        guard let first = try cache.openEditor(key: "k") else {
            return XCTFail("first editor must open")
        }
        XCTAssertNil(try cache.openEditor(key: "k"), "second concurrent editor must be refused")
        try first.writeData(Data("one".utf8))
        try first.commit()

        XCTAssertNotNil(try cache.openEditor(key: "k"), "editor must be available again after commit")
    }

    func testRemoveRespectsOpenSnapshot() throws {
        let cache = makeCache()
        guard let editor = try cache.openEditor(key: "k") else {
            return XCTFail("editor must open")
        }
        try editor.writeData(Data("payload".utf8))
        try editor.commit()

        guard let snapshot = try cache.openSnapshot(key: "k") else {
            return XCTFail("snapshot must open")
        }
        XCTAssertFalse(try cache.remove(key: "k"), "entry with an open snapshot must not be removable")

        snapshot.close()
        XCTAssertTrue(try cache.remove(key: "k"))
        XCTAssertNil(try cache.openSnapshot(key: "k"))
    }

    // MARK: - LRU eviction

    func testLRUEvictionWhenExceedingMaxSize() throws {
        // Three entries of 100 bytes each; budget fits exactly 3.
        let cache = makeCache(maxSize: 300)
        for name in ["a", "b", "c"] {
            guard let editor = try cache.openEditor(key: name) else {
                return XCTFail("editor must open for \(name)")
            }
            try editor.writeData(Data(count: 100))
            try editor.commit()
        }
        XCTAssertEqual(cache.size, 300)

        // Touch "a" so "b" becomes the least recently used.
        let touch = try cache.openSnapshot(key: "a")
        touch?.close()

        guard let editor = try cache.openEditor(key: "d") else {
            return XCTFail("editor must open for d")
        }
        try editor.writeData(Data(count: 100))
        try editor.commit()

        XCTAssertLessThanOrEqual(cache.size, 300)
        XCTAssertNotNil(try cache.openSnapshot(key: "a"), "recently used entry must survive")
        XCTAssertNotNil(try cache.openSnapshot(key: "c"))
        XCTAssertNil(try cache.openSnapshot(key: "b"), "LRU entry must be evicted")
        XCTAssertNotNil(try cache.openSnapshot(key: "d"))
    }

    // MARK: - Persistence across re-instantiation

    func testPersistenceAcrossReinstantiation() throws {
        let payload = Data("persisted".utf8)
        let metadata = Data("meta".utf8)

        do {
            let cache = makeCache(maxSize: 1024)
            guard let editor = try cache.openEditor(key: "k") else {
                return XCTFail("editor must open")
            }
            try editor.writeData(payload)
            try editor.writeMetadata(metadata)
            try editor.commit()
        }

        // Fresh instance over the same directory.
        let reopened = makeCache(maxSize: 1024)
        XCTAssertEqual(reopened.size, Int64(payload.count + metadata.count))
        guard let snapshot = try reopened.openSnapshot(key: "k") else {
            return XCTFail("committed entry must persist across reopen")
        }
        defer { snapshot.close() }
        XCTAssertEqual(try snapshot.readData(), payload)
        XCTAssertEqual(try snapshot.readMetadata(), metadata)
    }

    // MARK: - Keys are hashed

    func testKeysAreHashedToStableFileNames() throws {
        let cache = makeCache()
        guard let editor = try cache.openEditor(key: "hello") else {
            return XCTFail("editor must open")
        }
        try editor.writeData(Data("x".utf8))
        try editor.commit()

        let expectedName = TileSHA256.hex("hello")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(expectedName).0").path)
        )
        XCTAssertNotEqual(expectedName, "hello", "keys must not be stored as plain file names")
    }

    func testClearRemovesEverything() throws {
        let cache = makeCache()
        for name in ["a", "b"] {
            guard let editor = try cache.openEditor(key: name) else {
                return XCTFail("editor must open for \(name)")
            }
            try editor.writeData(Data("data-\(name)".utf8))
            try editor.commit()
        }
        XCTAssertEqual(cache.size, Int64("data-a".utf8.count + "data-b".utf8.count))

        try cache.clear()
        XCTAssertEqual(cache.size, 0)
        XCTAssertNil(try cache.openSnapshot(key: "a"))
        XCTAssertNil(try cache.openSnapshot(key: "b"))
    }

    func testClearWithAnOpenEditorKeepsNothing() throws {
        let cache = makeCache()
        guard let editor = try cache.openEditor(key: "a") else { return XCTFail("editor must open") }
        try editor.writeData(Data("data".utf8))
        try cache.clear()
        try? editor.commit()
        XCTAssertNil(try cache.openSnapshot(key: "a"))
        XCTAssertEqual(cache.size, 0)
    }
}
