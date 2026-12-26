import XCTest
@testable import TileCore

final class PlatformPrimitivesTests: XCTestCase {
    // MARK: - TileSHA256 (NIST FIPS 180-4 vectors)

    func testSHA256EmptyString() {
        XCTAssertEqual(
            TileSHA256.hex(""),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )
    }

    func testSHA256Abc() {
        XCTAssertEqual(
            TileSHA256.hex("abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
    }

    func testSHA256MultiBlockMessage() {
        // 448-bit message: forces one padding word in a second block.
        XCTAssertEqual(
            TileSHA256.hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        )
    }

    func testSHA256EightBlockMessage() {
        // 896-bit message spanning multiple compression blocks.
        let message = "abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmno"
            + "ijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu"
        XCTAssertEqual(
            TileSHA256.hex(message),
            "cf5b16a778af8380036ce59e7b0492370b249b11e8f07a51afac45037afee9d1"
        )
    }

    func testSHA256MillionA() {
        // One million 'a' characters: 15,625 compression blocks.
        let data = Data(repeating: UInt8(ascii: "a"), count: 1_000_000)
        XCTAssertEqual(
            TileSHA256.hex(data),
            "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"
        )
    }

    func testSHA256HexFromStringMatchesData() {
        XCTAssertEqual(TileSHA256.hex("hello"), TileSHA256.hex(Data("hello".utf8)))
        XCTAssertEqual(
            TileSHA256.hex("hello"),
            "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
        )
    }

    // MARK: - PlatformLock

    private final class Counter: @unchecked Sendable {
        let lock = PlatformLock()
        var value = 0
    }

    func testPlatformLockConcurrentIncrement() {
        let counter = Counter()
        let threads = 8
        let iterations = 10_000

        DispatchQueue.concurrentPerform(iterations: threads) { _ in
            for _ in 0..<iterations {
                counter.lock.withLock { counter.value += 1 }
            }
        }

        XCTAssertEqual(counter.value, threads * iterations)
    }

    func testPlatformLockWithLockReturnsValue() {
        let lock = PlatformLock()
        let result = lock.withLock { 21 * 2 }
        XCTAssertEqual(result, 42)
    }

    // MARK: - AsyncSemaphore

    /// Tracks live/peak concurrent permit holders.
    private final class ConcurrencyProbe: @unchecked Sendable {
        let lock = PlatformLock()
        var current = 0
        var peak = 0

        func enter() {
            lock.withLock {
                current += 1
                peak = max(peak, current)
            }
        }

        func exit() {
            lock.withLock { current -= 1 }
        }
    }

    func testSemaphoreLimitsConcurrency() async {
        let semaphore = AsyncSemaphore(permits: 2)
        let probe = ConcurrencyProbe()

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    _ = try? await semaphore.withPermit {
                        probe.enter()
                        try? await Task.sleep(nanoseconds: 20_000_000)
                        probe.exit()
                    }
                }
            }
        }

        XCTAssertLessThanOrEqual(probe.peak, 2, "semaphore must cap concurrent permit holders")
        XCTAssertEqual(probe.peak, 2, "with 8 tasks and 2 permits the limit must saturate")
    }

    func testSemaphoreWaitCancellation() async throws {
        let semaphore = AsyncSemaphore(permits: 1)

        // Holder keeps the only permit busy.
        let holder = Task {
            try await semaphore.withPermit {
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
        try await Task.sleep(nanoseconds: 50_000_000)

        let waiter = Task {
            try await semaphore.wait()
        }
        try await Task.sleep(nanoseconds: 50_000_000)

        waiter.cancel()
        do {
            try await waiter.value
            XCTFail("expected CancellationError from cancelled wait()")
        } catch let error as CancellationError {
            XCTAssertTrue(error is CancellationError)
        }

        try await holder.value

        // The cancelled waiter consumed no permit: immediate acquisition.
        let acquiredAt = Date()
        try await semaphore.withPermit {}
        XCTAssertLessThan(Date().timeIntervalSince(acquiredAt), 0.1)
    }

    /// A cancel that meets the signal keeps no permit, whichever is first.
    func testCancelRacingSignalLosesNoPermit() async throws {
        let semaphore = AsyncSemaphore(permits: 1)
        for _ in 0..<2_000 {
            try await semaphore.wait()
            let waiter = Task { try await semaphore.wait(); semaphore.signal() }
            await Task.yield()
            async let release: Void = semaphore.signal()
            waiter.cancel()
            await release
            _ = await waiter.result
        }
        let free = expectation(description: "the permit is still there")
        let last = Task { try await semaphore.wait(); free.fulfill() }
        await fulfillment(of: [free], timeout: 5)
        last.cancel()
    }

    func testSemaphoreAllWaitersFinish() async {
        let semaphore = AsyncSemaphore(permits: 3)
        let counter = Counter()

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<40 {
                group.addTask {
                    _ = try? await semaphore.withPermit {
                        counter.lock.withLock { counter.value += 1 }
                    }
                }
            }
        }

        XCTAssertEqual(counter.value, 40)
    }
}
