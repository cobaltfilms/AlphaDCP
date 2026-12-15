import XCTest
@testable import AlphaDCPApp

/// News and problems look different at the bottom of the window, and news
/// goes away on its own (#17, #36).
@MainActor
final class StatusMessageKindTests: XCTestCase {

    func testInformationHasItsOwnSignAndClearsItself() async throws {
        let model = AlphaDCPModel()
        model.show("Saved.", duration: 0.05)
        XCTAssertEqual(model.message, "Saved.")
        XCTAssertEqual(model.messageKind, .information)
        XCTAssertNotEqual(model.messageKind.symbolName, AlphaDCPModel.StatusKind.warning.symbolName)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(model.message)
    }

    func testAWarningKeepsTheWarningSignAndStaysLonger() {
        let model = AlphaDCPModel()
        model.warn("That asset can't go on this reel.")
        XCTAssertEqual(model.messageKind, .warning)
        XCTAssertEqual(model.messageKind.symbolName, "exclamationmark.triangle.fill")
        XCTAssertGreaterThan(AlphaDCPModel.StatusKind.warning.defaultDuration,
                             AlphaDCPModel.StatusKind.information.defaultDuration)
    }

    /// A later message replaces the kind as well as the text.
    func testTheKindFollowsTheLatestMessage() {
        let model = AlphaDCPModel()
        model.warn("Something failed.")
        model.show("Saved.")
        XCTAssertEqual(model.messageKind, .information)
        model.post("Linked 2 of 3 assets.", kind: .warning)
        XCTAssertEqual(model.messageKind, .warning)
    }

    /// Importing a file that cannot be read is a warning, kept until clicked:
    /// an import can end while the operator is elsewhere.
    func testAnUnreadableImportIsAWarningThatStays() throws {
        let model = AlphaDCPModel()
        model.createProject(title: "Test", profile: .smpteBv21, fps: 24)
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("StatusMessageKindTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let junk = folder.appendingPathComponent("not-essence.mxf")
        try Data("not an MXF".utf8).write(to: junk)

        model.importFiles([junk])
        XCTAssertNotNil(model.message)
        XCTAssertEqual(model.messageKind, .warning)
        XCTAssertEqual(model.heldMessage?.text, model.message, "kept until clicked")
    }

    /// The failure of an unattended job stays until clicked; a click clears it.
    func testAnUnattendedFailureStaysUntilClicked() async throws {
        let model = AlphaDCPModel()
        model.warnUntilDismissed("The export failed.")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(model.message, "The export failed.")
        XCTAssertEqual(model.messageKind, .warning)
        model.dismissMessage()
        XCTAssertNil(model.message)
        XCTAssertNil(model.heldMessage)
    }

    /// A timed message over a held one gives the banner back to it: the
    /// "Saved." after an export failed does not make the failure disappear.
    func testATimedMessageGivesTheBannerBackToAHeldOne() async throws {
        let model = AlphaDCPModel()
        model.warnUntilDismissed("The export failed.")
        model.show("Saved.", duration: 0.05)
        XCTAssertEqual(model.message, "Saved.")
        XCTAssertEqual(model.messageKind, .information)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(model.message, "The export failed.")
        XCTAssertEqual(model.messageKind, .warning)
    }

    /// The outcome of an export nobody watched, with the information sign.
    func testAHeldOutcomeKeepsTheInformationSign() async throws {
        let model = AlphaDCPModel()
        model.showUntilDismissed("Exported to package.")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(model.message, "Exported to package.")
        XCTAssertEqual(model.messageKind, .information)
    }

    /// A gesture's refusal is still timed.
    func testAWarningForAGestureIsNotHeld() {
        let model = AlphaDCPModel()
        model.warn("That asset can't go on this reel.")
        XCTAssertNil(model.heldMessage)
    }
}
