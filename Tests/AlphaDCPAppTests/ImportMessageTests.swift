import XCTest
@testable import AlphaDCPApp

/// A sentence added by an import (the adopted edit rate) joins the warning
/// already on screen instead of replacing it.
@MainActor
final class ImportMessageTests: XCTestCase {

    func testASentenceJoinsTheWarningOnScreenAndKeepsItsKind() {
        let model = AlphaDCPModel()
        model.warn("2 files are not DCP picture essence — see the warnings.")
        model.addToMessage("Edit rate set to 25 fps.")
        XCTAssertEqual(model.message, "2 files are not DCP picture essence — see the warnings. Edit rate set to 25 fps.")
        XCTAssertEqual(model.messageKind, .warning)
    }

    func testAHeldWarningStaysHeld() {
        let model = AlphaDCPModel()
        model.warnUntilDismissed("Could not read one file.")
        model.addToMessage("Edit rate set to 25 fps.")
        XCTAssertEqual(model.heldMessage?.text, "Could not read one file. Edit rate set to 25 fps.")
        XCTAssertEqual(model.messageKind, .warning)
    }

    func testOnItsOwnWhenNothingIsShown() {
        let model = AlphaDCPModel()
        model.addToMessage("Edit rate set to 25 fps.")
        XCTAssertEqual(model.message, "Edit rate set to 25 fps.")
        XCTAssertEqual(model.messageKind, .information)
    }
}
