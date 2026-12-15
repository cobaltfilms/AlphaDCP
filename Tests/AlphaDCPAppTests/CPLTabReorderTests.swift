import XCTest
import AlphaSubDCPRead
import AlphaDCPKit
@testable import AlphaDCPApp

/// Reordering the CPL tabs (GitHub issue cobaltfilms/AlphaDCP#44): a dropped
/// tab is one move, saved with the project, one undo step, and the selected
/// CPL stays selected. The tab menu's Move Left / Move Right go the same way.
@MainActor
final class CPLTabReorderTests: XCTestCase {

    private var model: AlphaDCPModel!
    private var document: AlphaDCPDocument!
    private var editor: ReelEditorModel!
    private var folder: URL?

    override func setUp() {
        super.setUp()
        makeProject()
    }

    /// Four CPLs, A to D, and nothing unsaved.
    private func makeProject() {
        model = AlphaDCPModel()
        model.createProject(title: "Test", profile: .smpteBv21, fps: 25)
        document = model.document!
        document.dcpCompositions = ["A", "B", "C", "D"].map {
            DCPComposition(standard: .smpte, title: "AQuietSea \($0)")
        }
        editor = ReelEditorModel(initial: document.dcpCompositions, document: document)
        model.isDirty = false
    }

    override func tearDown() {
        if let folder { try? FileManager.default.removeItem(at: folder) }
        editor = nil
        document = nil
        model = nil
        super.tearDown()
    }

    private var order: [String] {
        document.dcpCompositions.map { String($0.title.suffix(1)) }
    }

    private func select(_ letter: String) {
        editor.selectedCPL = document.dcpCompositions.firstIndex { $0.title.hasSuffix(letter) }!
    }

    private var selectedLetter: String { String(editor.composition.title.suffix(1)) }

    func testADropMovesTheTabToWhereItWasDropped() {
        let cases: [(from: Int, to: Int, expected: String, line: UInt)] = [
            (0, 2, "BCAD", #line),
            (3, 0, "DABC", #line),
            (1, 2, "ACBD", #line),
            (2, 3, "ABDC", #line),
        ]
        for c in cases {
            makeProject()
            editor.moveCPL(from: c.from, to: c.to)
            XCTAssertEqual(order.joined(), c.expected, line: c.line)
            XCTAssertTrue(model.isDirty, line: c.line)
        }
    }

    /// Let go on its own place, or past either end: no move, no undo step,
    /// no unsaved change.
    func testADropOnItselfChangesNothing() {
        let canUndo = model.store!.canUndo
        editor.moveCPL(from: 1, to: 1)
        editor.moveCPL(from: 0, to: -1)
        editor.moveCPL(from: 3, to: 4)
        editor.moveCPL(at: 0, by: -1)
        XCTAssertEqual(order.joined(), "ABCD")
        XCTAssertEqual(model.store!.canUndo, canUndo)
        XCTAssertFalse(model.isDirty)
    }

    func testTheSelectedCPLStaysSelected() {
        select("B")
        // The selected tab itself is dragged…
        editor.moveCPL(from: 1, to: 3)
        XCTAssertEqual(order.joined(), "ACDB")
        XCTAssertEqual(selectedLetter, "B")
        // …and another tab is dragged past it.
        editor.moveCPL(from: 0, to: 3)
        XCTAssertEqual(order.joined(), "CDBA")
        XCTAssertEqual(selectedLetter, "B")
        // The menu's one step, on a tab that is not the selected one.
        editor.moveCPL(at: 0, by: 1)
        XCTAssertEqual(order.joined(), "DCBA")
        XCTAssertEqual(selectedLetter, "B")
        XCTAssertEqual(model.selectedCompositionID, editor.composition.uuid,
                       "the navigator follows the same CPL")
    }

    /// One drop, one ⌘Z — and the edit after it is a step of its own.
    func testEachDropIsOneUndoStep() {
        editor.moveCPL(from: 0, to: 3)
        editor.moveCPL(from: 0, to: 2)
        XCTAssertEqual(order.joined(), "CDBA")
        editor.compositions[0].editRateNum = 48
        model.undo()
        XCTAssertEqual(document.dcpCompositions[0].editRateNum, 24, "the edit is undone alone")
        XCTAssertEqual(order.joined(), "CDBA")
        model.undo()
        XCTAssertEqual(order.joined(), "BCDA")
        model.undo()
        XCTAssertEqual(order.joined(), "ABCD")
    }

    /// The menu's Move Left / Move Right are the same operation, one step.
    func testMoveLeftAndRightFromTheMenu() {
        editor.moveCPL(at: 2, by: -1)
        XCTAssertEqual(order.joined(), "ACBD")
        editor.moveCPL(at: 0, by: 1)
        XCTAssertEqual(order.joined(), "CABD")
        model.undo()
        XCTAssertEqual(order.joined(), "ACBD")
    }

    /// A title still being typed is committed before the move, as the
    /// arrows did: the move's undo step does not swallow the rename.
    func testATitleBeingTypedIsCommittedFirst() {
        let id = document.dcpCompositions[0].uuid
        let draft = TitleDraft()
        draft.idleDelay = .seconds(60)
        draft.start(title: document.dcpCompositions[0].title, compositionID: id,
                    registry: model.pendingEdits) { [editor] id, title in
            editor?.setTitle(title, ofComposition: id)
        }
        draft.text = "ExampleFilm"
        draft.edited()

        editor.moveCPL(from: 0, to: 1)
        XCTAssertEqual(document.dcpCompositions[1].title, "ExampleFilm")
        XCTAssertTrue(model.pendingEdits.isEmpty)
        model.undo()
        XCTAssertEqual(document.dcpCompositions[0].title, "ExampleFilm", "undoing the move keeps the rename")
    }

    /// The order is the project's: it is what Save writes.
    func testTheOrderIsSavedWithTheProject() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("CPLTabReorderTests-\(UUID().uuidString)")
        self.folder = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        model.fileURL = folder.appendingPathComponent("p.\(DCPProjectArchive.fileExtension)")

        editor.moveCPL(from: 3, to: 1)
        model.save()

        let saved = try DCPProjectArchive.read(from: XCTUnwrap(model.fileURL)).project
        XCTAssertEqual(saved.compositions.map { String($0.title.suffix(1)) }.joined(), "ADBC")
    }
}
