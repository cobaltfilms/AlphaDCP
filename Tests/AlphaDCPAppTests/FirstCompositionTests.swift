import XCTest
import AlphaSubDCPRead
import AlphaDCPKit
@testable import AlphaDCPApp

/// A project with no CPL at all — one saved after its last CPL was deleted —
/// still gets one: from the Composition pane's placeholder, and from the
/// list's "+".
@MainActor
final class FirstCompositionTests: XCTestCase {

    private var model: AlphaDCPModel!

    override func setUp() {
        super.setUp()
        model = AlphaDCPModel()
        model.createProject(title: "Test", profile: .smpteBv21, fps: 25)
        model.document?.dcpCompositions = []
        model.isDirty = false
    }

    override func tearDown() {
        model = nil
        super.tearDown()
    }

    func testThePlaceholdersActionCreatesAndSelectsOne() throws {
        XCTAssertEqual(model.store?.project.compositions.count, 0)
        let selection = try XCTUnwrap(AlphaDCPContentView.addComposition(model))
        let made = try XCTUnwrap(model.store?.project.compositions.first)
        XCTAssertEqual(model.store?.project.compositions.count, 1)
        XCTAssertEqual(selection, .composition(made.uuid))
        XCTAssertEqual(model.selectedCompositionID, made.uuid)
        XCTAssertEqual(made.reels.count, 1, "a CPL that can hold something")
        XCTAssertTrue(model.isDirty)
    }

    /// The list's "+" with no line: a new empty CPL, selected.
    func testTheListsNewEmptyCPLWorksWithNone() throws {
        let document = try XCTUnwrap(model.document)
        let editor = ReelEditorModel(initial: document.dcpCompositions, document: document)
        editor.addEmptyCPL()
        let made = try XCTUnwrap(document.dcpCompositions.first)
        XCTAssertEqual(document.dcpCompositions.count, 1)
        XCTAssertEqual(model.compositionToSelect, made.uuid)
    }
}
