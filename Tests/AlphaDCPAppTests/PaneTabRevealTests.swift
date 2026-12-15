import XCTest
@testable import AlphaDCPApp

/// A tab brought into view in a scrolling tab bar leaves no chip cut at the
/// leading edge: with Inspect chosen in a narrow inspector, "MÉTADONNÉES"
/// showed as "IÉTADONNÉES".
final class PaneTabRevealTests: XCTestCase {
    func testAChipBeyondTheTrailingEndIsShownWithWholeChipsBeforeIt() {
        // Five chips of 100 pt in a 250 pt strip, scrolled to the start.
        let widths: [CGFloat] = [100, 100, 100, 100, 100]
        XCTAssertEqual(PaneTabReveal.target(of: 3, widths: widths, rowMinX: 0, stripWidth: 250), .leading(2))
        XCTAssertEqual(PaneTabReveal.target(of: 4, widths: widths, rowMinX: 0, stripWidth: 250), .leading(3))
    }

    func testAChipInViewMovesNothingAndOneCutAtTheLeadingEndGoesThere() {
        let widths: [CGFloat] = [100, 100, 100, 100, 100]
        XCTAssertEqual(PaneTabReveal.target(of: 1, widths: widths, rowMinX: 0, stripWidth: 250), .none)
        XCTAssertEqual(PaneTabReveal.target(of: 1, widths: widths, rowMinX: -150, stripWidth: 250), .leading(1))
    }

    func testUnmeasuredChipsFallBackToTheShortestScroll() {
        XCTAssertEqual(PaneTabReveal.target(of: 1, widths: [100, 0], rowMinX: 0, stripWidth: 250), .unmeasured)
        XCTAssertEqual(PaneTabReveal.target(of: 1, widths: [100, 100], rowMinX: 0, stripWidth: 0), .unmeasured)
    }
}
