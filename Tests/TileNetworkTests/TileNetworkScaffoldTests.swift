import XCTest
@testable import TileNetwork

final class TileNetworkScaffoldTests: XCTestCase {
    func testVersion() {
        XCTAssertEqual(TileNetworkVersion.current, "0.1.0")
    }
}
