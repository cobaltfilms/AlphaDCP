import XCTest
import SwiftUI
import AppKit
@testable import AlphaDCPApp

/// The title bar says which project is open and whether it is saved.
///
/// It said neither: the accessory draws "AlphaDCP", and
/// the window's own title was blanked on every update so the name was not
/// drawn twice — which also blanked the project name and "— Edited" that
/// `.navigationTitle` had put there.
@MainActor
final class TitleBarTests: XCTestCase {

    private func window(showing installer: TitlebarBadgeInstaller) -> (NSWindow, NSHostingView<AnyView>) {
        let host = NSHostingView(rootView: AnyView(Color.clear.frame(width: 600, height: 300)
            .background(installer.frame(width: 0, height: 0))))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        return (window, host)
    }

    func testTheWindowCarriesTheProjectNameAndItsEditedState() {
        let (window, host) = window(showing: TitlebarBadgeInstaller(title: "Film — Edited", isEdited: true))
        defer { window.close() }
        XCTAssertEqual(window.title, "Film — Edited")
        XCTAssertTrue(window.isDocumentEdited, "the dot in the close button")

        // SwiftUI puts the scene's title back on every reconfigure; the
        // window's next update restores the project's.
        window.title = "AlphaDCP"
        window.update()
        XCTAssertEqual(window.title, "Film — Edited")

        // Saved.
        host.rootView = AnyView(Color.clear.frame(width: 600, height: 300)
            .background(TitlebarBadgeInstaller(title: "Film", isEdited: false).frame(width: 0, height: 0)))
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(window.title, "Film")
        XCTAssertFalse(window.isDocumentEdited)
    }

    /// Nothing open: the accessory already says AlphaDCP, so the centre is
    /// blank rather than a second copy of the name.
    func testWithNothingOpenTheCentreIsBlank() {
        let (window, _) = window(showing: TitlebarBadgeInstaller())
        defer { window.close() }
        XCTAssertEqual(window.title, "")
        XCTAssertFalse(window.isDocumentEdited)
    }

    func testTheModelNamesAnUntitledAndAnEditedProject() {
        let model = AlphaDCPModel()
        XCTAssertFalse(model.isLoaded)
        model.createProject(title: "Film", profile: .interop, fps: 24)
        XCTAssertTrue(model.isLoaded)
        XCTAssertEqual(model.windowTitle, "Film")
        model.markDirty()
        XCTAssertEqual(model.windowTitle, "Film — Edited")
    }
}
