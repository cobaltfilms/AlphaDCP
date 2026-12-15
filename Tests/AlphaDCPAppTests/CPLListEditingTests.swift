import XCTest
import AlphaSubDCPRead
import AlphaDCPKit
@testable import AlphaDCPApp

/// Naming a CPL from its line in the Composition pane's list: written through
/// the reel editor's own rename (`ReelEditorModel.setTitle`), a pending edit
/// while it is typed, dropped by Escape.
@MainActor
final class CPLListEditingTests: XCTestCase {

    private var model: AlphaDCPModel!
    private var document: AlphaDCPDocument!
    private var editor: ReelEditorModel!
    private var draft: AssetRenameDraft!

    override func setUp() {
        super.setUp()
        model = AlphaDCPModel()
        model.createProject(title: "Test", profile: .smpteBv21, fps: 25)
        document = model.document!
        document.dcpCompositions = ["First", "Second"].map { DCPComposition(standard: .smpte, title: $0) }
        editor = ReelEditorModel(initial: document.dcpCompositions, document: document)
        draft = AssetRenameDraft()
        model.isDirty = false
    }

    override func tearDown() {
        draft = nil
        editor = nil
        document = nil
        model = nil
        super.tearDown()
    }

    private var titles: [String] { document.dcpCompositions.map(\.title) }

    private func begin(_ index: Int) {
        let composition = document.dcpCompositions[index]
        CPLListEditing.begin(draft, compositionID: composition.uuid, title: composition.title,
                             editor: editor, registry: model.pendingEdits)
    }

    func testReturnWritesTheNameOfThatCPLOnly() {
        begin(1)
        XCTAssertEqual(draft.text, "Second", "the field opens on the whole name")
        draft.text = "Second_FTR_EN-FR"
        draft.commit()
        XCTAssertEqual(titles, ["First", "Second_FTR_EN-FR"])
        XCTAssertTrue(model.isDirty)
        XCTAssertTrue(model.pendingEdits.isEmpty)
        XCTAssertFalse(draft.isEditing)
    }

    /// Renamed elsewhere while the line's field is open, untouched: leaving
    /// the field (focus loss commits) must not put the old title back.
    func testAFieldLeftAsItOpenedDoesNotUndoARenameMadeElsewhere() {
        begin(1)
        let id = document.dcpCompositions[1].uuid
        editor.setTitle("Renamed in the Metadata tab", ofComposition: id)
        draft.commit()
        XCTAssertEqual(titles, ["First", "Renamed in the Metadata tab"])
        XCTAssertTrue(model.pendingEdits.isEmpty)
        XCTAssertFalse(draft.isEditing)
    }

    /// The same, but the operator typed: what they typed is the explicit
    /// act, and it is written.
    func testWhatTheOperatorTypedWinsOverARenameMadeElsewhere() {
        begin(1)
        let id = document.dcpCompositions[1].uuid
        editor.setTitle("Renamed in the Metadata tab", ofComposition: id)
        draft.text = "Typed in the list"
        draft.commit()
        XCTAssertEqual(titles, ["First", "Typed in the list"])
    }

    func testEscapeWritesNothing() {
        begin(0)
        draft.text = "Typed then abandoned"
        draft.cancel()
        XCTAssertEqual(titles, ["First", "Second"])
        XCTAssertFalse(model.isDirty)
        XCTAssertTrue(model.pendingEdits.isEmpty, "nothing left for a save to write")
    }

    /// An export, a save or a duplicate with the field still open writes
    /// what is in it, as the Content Title field's draft does.
    func testWhatIsTypedIsAPendingEditUntilWritten() {
        begin(0)
        draft.text = "Renamed before export"
        XCTAssertFalse(model.pendingEdits.isEmpty)
        model.commitPendingEdits()
        XCTAssertEqual(titles, ["Renamed before export", "Second"])
        XCTAssertFalse(draft.isEditing)
    }

    /// The rename is the tabs': one undo step, and none for an unchanged name.
    func testItIsTheReelEditorsRenameOneUndoStep() {
        begin(0)
        draft.commit()
        XCTAssertFalse(model.isDirty, "an unchanged name is no edit")

        begin(0)
        draft.text = "Renamed"
        draft.commit()
        XCTAssertEqual(titles.first, "Renamed")
        model.undo()
        XCTAssertEqual(titles.first, "First")
    }

    /// Opening another line's field writes the first one, to its own CPL.
    func testOpeningAnotherLineWritesTheFirst() {
        begin(0)
        draft.text = "First renamed"
        begin(1)
        XCTAssertEqual(titles, ["First renamed", "Second"])
        XCTAssertEqual(draft.text, "Second")
    }
}
