import XCTest
import AppKit
@testable import AlphaDCPApp

/// #15: one symbol for the cut.
@MainActor
final class CutSymbolTests: XCTestCase {

    /// The razor tool shows the Split action's scissors.
    func testTheRazorToolAndSplitShareTheScissors() {
        XCTAssertEqual(CutSymbol.name, "scissors")
        XCTAssertNotNil(NSImage(systemSymbolName: CutSymbol.name, accessibilityDescription: nil))
    }
}
