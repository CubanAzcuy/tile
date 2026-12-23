import XCTest
@testable import TileComposeCore

final class TileComposeCoreScaffoldTests: XCTestCase {
    func testVersion() {
        XCTAssertEqual(TileComposeCoreVersion.current, "0.1.0")
    }
}
