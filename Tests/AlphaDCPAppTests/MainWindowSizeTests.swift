import XCTest
@testable import AlphaDCPApp

/// A fresh preferences domain opened the main window at its content minimum,
/// 900 × 560, narrower than its three panes' minimums: texts were cut.
final class MainWindowSizeTests: XCTestCase {
    func testTheFirstWindowHoldsThePanesAtTheirIdealSizes() {
        let size = MainWindowSize.initial
        XCTAssertGreaterThanOrEqual(size.width,
            LayoutExtent.navigatorWidth.ideal + AlphaDCPContentView.centreMinimumWidth
                + LayoutExtent.inspectorWidth.ideal)
        XCTAssertGreaterThanOrEqual(size.height,
            LayoutExtent.timelineHeight.ideal + AlphaDCPContentView.playerMinimumHeight)
        XCTAssertLessThanOrEqual(size.width, 1440, "a 13-inch screen holds it")
        XCTAssertLessThanOrEqual(size.height, 860, "a 13-inch screen holds it")
    }
}
