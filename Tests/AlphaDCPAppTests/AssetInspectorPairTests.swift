import XCTest
@testable import AlphaDCPApp

/// The inspector showed a picture's stored pairs as the MXF writes them,
/// "2048 858" and "24 1", which read as two unrelated numbers.
final class AssetInspectorPairTests: XCTestCase {
    func testAStoredPairIsShownWithItsSeparator() {
        XCTAssertEqual(AssetInspector.pair("2048 858", joinedBy: " × "), "2048 × 858")
        XCTAssertEqual(AssetInspector.pair("24 1", joinedBy: "/"), "24/1")
        XCTAssertEqual(AssetInspector.pair("24000  1001", joinedBy: "/"), "24000/1001")
    }

    func testAnythingElseIsShownAsItIs() {
        XCTAssertEqual(AssetInspector.pair("1.85", joinedBy: "/"), "1.85")
        XCTAssertEqual(AssetInspector.pair("2048 858 1", joinedBy: " × "), "2048 858 1")
        XCTAssertEqual(AssetInspector.pair("", joinedBy: "/"), "")
    }
}
