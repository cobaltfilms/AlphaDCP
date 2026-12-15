import XCTest
import AppKit
@testable import AlphaDCPApp

/// A torn-off panel stays above the main window (#25). The window is made but
/// never ordered in.
@MainActor
final class DetachedPanelWindowTests: XCTestCase {

    func testATornOffPanelFloatsAboveTheMainWindow() {
        let panel = DetachedPanelController.makePanelWindow(title: "Inspect",
                                                            size: CGSize(width: 460, height: 680))
        XCTAssertTrue(panel.isFloatingPanel)
        XCTAssertEqual(panel.level, .floating)
        XCTAssertGreaterThan(panel.level.rawValue, NSWindow.Level.normal.rawValue)
        XCTAssertTrue(panel.hidesOnDeactivate, "it must not float over other applications")
        XCTAssertFalse(panel.isReleasedWhenClosed)
        XCTAssertTrue(panel.styleMask.contains(.titled))
        XCTAssertFalse(panel.styleMask.contains(.fullSizeContentView))
        XCTAssertFalse(panel.isVisible)
    }
}
