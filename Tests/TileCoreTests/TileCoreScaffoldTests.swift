import XCTest
@testable import TileCore

final class TileCoreScaffoldTests: XCTestCase {
    func testVersion() {
        XCTAssertEqual(TileCoreVersion.current, "0.1.0")
    }
}
