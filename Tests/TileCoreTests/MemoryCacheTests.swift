import XCTest
@testable import TileCore

/// Minimal `TileImage` for cache tests; class identity lets us observe weak
/// references dying.
final class TestImage: TileImage, @unchecked Sendable {
    let width: Int
    let height: Int
    let byteCount: Int
    let density: Double = 1
    let hasAlpha = true
    let isShareable = true

    init(width: Int = 1, height: Int = 1, byteCount: Int) {
        self.width = width
        self.height = height
        self.byteCount = byteCount
    }
}

final class MemoryCacheTests: XCTestCase {
    private func key(_ name: String) -> MemoryCacheKey {
        MemoryCacheKey(key: name)
    }

    func testAnEntryPutAgainCountsItsNewSize() {
        let cache = RealMemoryCache(maxSize: 5000)
        cache[key("a")] = MemoryCacheEntry(image: TestImage(byteCount: 100))
        cache[key("a")] = MemoryCacheEntry(image: TestImage(byteCount: 1000))
        cache[key("b")] = MemoryCacheEntry(image: TestImage(byteCount: 10))
        XCTAssertEqual(cache.size, 1010)
        XCTAssertTrue(cache.remove(key("a")))
        XCTAssertEqual(cache.size, 10)
    }

    func testClearFreesThePictures() {
        let cache = RealMemoryCache(maxSize: 5000)
        weak var first: TestImage?, second: TestImage?
        do {
            let a = TestImage(byteCount: 10), b = TestImage(byteCount: 10)
            first = a; second = b
            cache[key("a")] = MemoryCacheEntry(image: a); cache[key("b")] = MemoryCacheEntry(image: b)
        }
        cache.clear()
        XCTAssertNil(first); XCTAssertNil(second)
    }

    // MARK: - LRU eviction order

    func testLRUEvictionOrder() {
        let cache = RealMemoryCache(maxSize: 30)
        cache[key("a")] = MemoryCacheEntry(image: TestImage(byteCount: 10))
        cache[key("b")] = MemoryCacheEntry(image: TestImage(byteCount: 10))
        cache[key("c")] = MemoryCacheEntry(image: TestImage(byteCount: 10))

        // Touch "a" so "b" becomes least recently used.
        _ = cache[key("a")]
        cache[key("d")] = MemoryCacheEntry(image: TestImage(byteCount: 10))

        XCTAssertNil(cache[key("b")], "least recently used entry must be evicted first")
        XCTAssertNotNil(cache[key("a")])
        XCTAssertNotNil(cache[key("c")])
        XCTAssertNotNil(cache[key("d")])
    }

    func testRepeatedAccessRefreshesRecency() {
        let cache = RealMemoryCache(maxSize: 30)
        for name in ["a", "b", "c"] {
            cache[key(name)] = MemoryCacheEntry(image: TestImage(byteCount: 10))
        }
        // Hammer "a" and "b" to keep them fresh.
        for _ in 0..<3 {
            _ = cache[key("a")]
            _ = cache[key("b")]
        }
        cache[key("d")] = MemoryCacheEntry(image: TestImage(byteCount: 10))
        XCTAssertNotNil(cache[key("a")])
        XCTAssertNotNil(cache[key("b")])
        XCTAssertNil(cache[key("c")])
    }

    // MARK: - Byte budget

    func testByteBudgetEnforced() {
        let cache = RealMemoryCache(maxSize: 25)
        for index in 0..<10 {
            cache[key("k\(index)")] = MemoryCacheEntry(image: TestImage(byteCount: 10))
        }
        XCTAssertLessThanOrEqual(cache.size, 25)
        // Strong tier holds at most 2 full entries (10 bytes each, 30 > 25
        // during a transient insert, trimmed right after).
        XCTAssertLessThanOrEqual(cache.keys.count, 3)
    }

    func testTrimToSize() {
        let cache = RealMemoryCache(maxSize: 100)
        for index in 0..<5 {
            cache[key("k\(index)")] = MemoryCacheEntry(image: TestImage(byteCount: 10))
        }
        XCTAssertEqual(cache.size, 50)
        cache.trimToSize(20)
        XCTAssertLessThanOrEqual(cache.size, 20)
    }

    func testOversizedEntryIsHeldWeaklyAndLeavesTheOthers() {
        // One larger than maxSize must not push every other out; it is found while something holds it.
        let cache = RealMemoryCache(maxSize: 10)
        cache[key("small")] = MemoryCacheEntry(image: TestImage(byteCount: 5))
        let big = TestImage(byteCount: 100)
        cache[key("big")] = MemoryCacheEntry(image: big)
        XCTAssertNotNil(cache[key("small")])
        XCTAssertNotNil(cache[key("big")])
        XCTAssertEqual(cache.size, 5)
    }

    // MARK: - Weak tier

    func testWeakTierResurrectionWhenImageStillReferenced() {
        let cache = RealMemoryCache(maxSize: 20)
        let retained = TestImage(byteCount: 10)
        cache[key("a")] = MemoryCacheEntry(image: retained)

        // Two more inserts push "a" out of the strong tier into the weak tier.
        cache[key("b")] = MemoryCacheEntry(image: TestImage(byteCount: 10))
        cache[key("c")] = MemoryCacheEntry(image: TestImage(byteCount: 10))

        // The image is still strongly referenced by the test -> resurrect.
        let resurrected = cache[key("a")]
        XCTAssertNotNil(resurrected, "live weak entry must be resurrected")
        XCTAssertTrue(resurrected?.image === retained)
    }

    func testWeakTierMissWhenImageReleased() {
        autoreleasepool {
            let cache = RealMemoryCache(maxSize: 20)
            var image: TestImage? = TestImage(byteCount: 10)
            weak let weakImage = image
            cache[key("a")] = MemoryCacheEntry(image: image!)
            image = nil

            // Force eviction of "a" from the strong tier.
            cache[key("b")] = MemoryCacheEntry(image: TestImage(byteCount: 10))
            cache[key("c")] = MemoryCacheEntry(image: TestImage(byteCount: 10))

            // No external reference remains: the weak entry is dead.
            XCTAssertNil(weakImage, "evicted image with no external refs must deallocate")
            let lookup = cache[key("a")]
            if lookup != nil {
                XCTFail("dead weak entry must not resurrect")
            }
            cache.clear()
        }
    }

    func testRemoveDropsBothTiers() {
        let cache = RealMemoryCache(maxSize: 20)
        let image = TestImage(byteCount: 10)
        cache[key("a")] = MemoryCacheEntry(image: image)
        cache[key("b")] = MemoryCacheEntry(image: TestImage(byteCount: 10))
        cache[key("c")] = MemoryCacheEntry(image: TestImage(byteCount: 10))
        // "a" is now in the weak tier.

        XCTAssertTrue(cache.remove(key("a")))
        XCTAssertFalse(cache.remove(key("a")), "second remove reports nothing removed")
        XCTAssertNil(cache[key("a")])
        XCTAssertFalse(cache.keys.contains(key("a")))
    }

    // MARK: - Concurrency

    func testConcurrentStress() {
        let cache = RealMemoryCache(maxSize: 1_000)

        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            for step in 0..<500 {
                // Threads share the same key space so the cache stays within
                // its asserted key count under contention. Built directly to
                // avoid capturing the non-Sendable test case in a
                // @Sendable closure.
                let cacheKey = MemoryCacheKey(key: "t\(step % 20)")
                if step % 3 == 0 {
                    cache[cacheKey] = MemoryCacheEntry(image: TestImage(byteCount: 7))
                } else if step % 3 == 1 {
                    _ = cache[cacheKey]
                } else {
                    _ = cache.remove(cacheKey)
                }
            }
        }

        XCTAssertLessThanOrEqual(cache.size, 1_000)
        XCTAssertLessThanOrEqual(cache.keys.count, 20)
        for key in cache.keys {
            XCTAssertNotNil(cache[key], "key reported by keys must be retrievable")
        }
    }
}
