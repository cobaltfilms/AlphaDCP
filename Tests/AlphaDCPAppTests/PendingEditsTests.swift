import XCTest
import AlphaSubDCPRead
import AlphaDCPKit
@testable import AlphaDCPApp

/// A CPL title still being typed reaches the project before anything reads
/// it — save, export, duplicate — and loses to a change made elsewhere.
/// The field keeps focus through a toolbar click or a menu command, so
/// "editing ended" never came, and ⌘S saved the previous title.
@MainActor
final class PendingEditsTests: XCTestCase {

    private var model: AlphaDCPModel!
    private var document: AlphaDCPDocument!
    private var editor: ReelEditorModel!
    private var folder: URL?

    override func setUp() {
        super.setUp()
        model = AlphaDCPModel()
        model.createProject(title: "Test", profile: .smpteBv21, fps: 25)
        document = model.document!
        document.dcpCompositions = [DCPComposition(standard: .smpte, title: "First")]
        editor = ReelEditorModel(initial: document.dcpCompositions, document: document)
    }

    override func tearDown() {
        if let folder { try? FileManager.default.removeItem(at: folder) }
        editor = nil
        document = nil
        model = nil
        super.tearDown()
    }

    private var firstID: UUID { document.dcpCompositions[0].uuid }

    /// A draft wired the way `CommittedTitleField` wires it, with a delay long
    /// enough that only an explicit commit writes it.
    private func typing(_ text: String, idle: Duration = .seconds(60)) -> TitleDraft {
        let draft = TitleDraft()
        draft.idleDelay = idle
        draft.start(title: document.dcpCompositions[0].title, compositionID: firstID,
                    registry: model.pendingEdits) { [editor] id, title in
            editor?.setTitle(title, ofComposition: id)
        }
        draft.text = text
        draft.edited()
        return draft
    }

    func testCommitPendingEditsWritesTheDraft() {
        let draft = typing("Renamed")
        XCTAssertEqual(document.dcpCompositions[0].title, "First", "not written per keystroke")
        XCTAssertFalse(model.pendingEdits.isEmpty)
        model.commitPendingEdits()
        XCTAssertEqual(document.dcpCompositions[0].title, "Renamed")
        XCTAssertTrue(model.pendingEdits.isEmpty)
        XCTAssertFalse(draft.hasPendingEdit)
    }

    /// ⌘S with the cursor still in the field saves what is in the field.
    func testSaveWritesTheTitleStillBeingTyped() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("PendingEditsTests-\(UUID().uuidString)")
        self.folder = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        model.fileURL = folder.appendingPathComponent("p.\(DCPProjectArchive.fileExtension)")
        _ = typing("Saved title")

        model.save()

        let saved = try DCPProjectArchive.read(from: XCTUnwrap(model.fileURL)).project
        XCTAssertEqual(saved.compositions.map(\.title), ["Saved title"])
        XCTAssertFalse(model.isDirty)
    }

    /// Opening the Export window builds package names from the titles.
    func testOpeningExportCommitsFirst() {
        _ = typing("Export title")
        model.requestExport()
        XCTAssertTrue(model.showingExport)
        XCTAssertEqual(document.dcpCompositions[0].title, "Export title")
    }

    /// The duplicate carries the title being typed, and so does the original.
    func testDuplicateCarriesTheTitleBeingTyped() {
        _ = typing("Typed")
        model.duplicateComposition(firstID)
        XCTAssertEqual(document.dcpCompositions.count, 2)
        XCTAssertEqual(document.dcpCompositions[0].title, "Typed")
    }

    /// The idle commit: written a moment after the last keystroke, as one
    /// undo step however many keystrokes it took.
    func testThePauseAfterTypingCommitsOnce() async throws {
        let undoBefore = model.store!.canUndo
        let draft = typing("R", idle: .milliseconds(50))
        draft.text = "Re"; draft.edited()
        draft.text = "Ren"; draft.edited()
        XCTAssertEqual(document.dcpCompositions[0].title, "First")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(document.dcpCompositions[0].title, "Ren")
        XCTAssertTrue(model.pendingEdits.isEmpty)
        XCTAssertTrue(model.store!.canUndo)
        model.undo()
        XCTAssertEqual(document.dcpCompositions[0].title, "First", "one step back is the whole rename")
        XCTAssertEqual(model.store!.canUndo, undoBefore)
    }

    /// A title changed elsewhere while the field has focus wins: the draft
    /// takes it and has nothing left to write over it.
    func testAnExternalChangeReplacesTheDraft() {
        let draft = typing("Old draft")
        document.dcpCompositions[0].title = "From the naming helper"
        draft.projectTitleChanged(to: "From the naming helper", for: firstID)
        XCTAssertEqual(draft.text, "From the naming helper")
        XCTAssertTrue(model.pendingEdits.isEmpty)
        model.commitPendingEdits()
        XCTAssertEqual(document.dcpCompositions[0].title, "From the naming helper")
    }

    /// The draft's own commit coming back is not an external change: what
    /// was typed after it stays.
    func testTheEchoOfItsOwnCommitKeepsLaterTyping() {
        let draft = typing("Ren")
        draft.flush()
        draft.text = "Renamed"
        draft.edited()
        draft.projectTitleChanged(to: "Ren", for: firstID)
        XCTAssertEqual(draft.text, "Renamed")
        XCTAssertTrue(draft.hasPendingEdit)
    }

    /// Another CPL's title arriving (a tab switch) is not this draft's business.
    func testAnotherCompositionsTitleIsIgnored() {
        let draft = typing("Mine")
        draft.projectTitleChanged(to: "Other", for: UUID())
        XCTAssertEqual(draft.text, "Mine")
    }
}
