import XCTest
import AppKit
@testable import AlphaDCPApp

/// Leaving the picture's full screen gives the menu bar back (#38). Pure:
/// nothing here touches the running application's options.
final class FullscreenPresentationOptionsTests: XCTestCase {

    func testFullscreenHidesMenuBarAndDockTogether() {
        let options = DCPPlayerWindows.optionsForFullscreen([])
        XCTAssertTrue(options.contains(.autoHideMenuBar))
        XCTAssertTrue(options.contains(.autoHideDock),
                      "AppKit refuses an auto-hiding menu bar without an auto-hiding Dock")
    }

    func testClosingTheLastPictureWindowRestoresBoth() {
        let during = DCPPlayerWindows.optionsForFullscreen([])
        let after = DCPPlayerWindows.optionsAfterClosing(during, pictureWindowsOpen: false)
        XCTAssertFalse(after.contains(.autoHideMenuBar))
        XCTAssertFalse(after.contains(.autoHideDock))
        XCTAssertEqual(after, [])
    }

    func testAnotherPictureWindowKeepsThemHidden() {
        let during = DCPPlayerWindows.optionsForFullscreen([])
        XCTAssertEqual(DCPPlayerWindows.optionsAfterClosing(during, pictureWindowsOpen: true), during)
    }

    func testOptionsFullScreenDidNotAddAreLeftAlone() {
        let other: NSApplication.PresentationOptions = [.disableForceQuit]
        let during = DCPPlayerWindows.optionsForFullscreen(other)
        XCTAssertEqual(DCPPlayerWindows.optionsAfterClosing(during, pictureWindowsOpen: false), other)
    }
}
