import XCTest
import SwiftUI
import AlphaSubUI
@testable import AlphaDCPApp

/// #20: what the player paints around the picture.
@MainActor
final class ViewerSurroundTests: XCTestCase {

    /// "Dark grey" is the panels' surface, not #2E2E2E.
    func testDarkGreyIsThePanelSurface() {
        XCTAssertEqual(PlayerArea.surround(for: .darkGrey), Theme.panel)
        XCTAssertNotEqual(PlayerArea.surround(for: .darkGrey), ViewerBackground.darkGrey.color)
    }

    /// "Black" stays true black: the report was about dark grey only, and
    /// black and dark grey must not end up differing by a shadow alone.
    func testBlackStaysBlack() {
        XCTAssertEqual(PlayerArea.surround(for: .black), Color.black)
        XCTAssertNotEqual(PlayerArea.surround(for: .black), PlayerArea.surround(for: .darkGrey))
    }

    /// Mid grey is chosen to see the frame's edge against something light;
    /// the panel grey would undo that.
    func testMidGreyKeepsItsLightSurround() {
        XCTAssertEqual(PlayerArea.surround(for: .midGrey), ViewerBackground.midGrey.color)
    }
}
