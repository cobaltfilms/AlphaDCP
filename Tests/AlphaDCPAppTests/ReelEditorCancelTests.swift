import XCTest
import AlphaSubCore
import AlphaSubDCPRead
@testable import AlphaDCPApp

/// Cancel in the reel editor must undo *this editor's* edits and nothing else.
///
/// It used to write the composition set captured when the sheet opened back
/// over the document wholesale. Anything that changed the CPL set from
/// somewhere else while the sheet was up — a CPL added in the Compositions
/// navigator, an asset placed from the Bin, an undo — was reverted along with
/// the user's edits, silently. It is the same whole-array-write-back bug the
/// `compositions` property was fixed for, which had survived in the cancel path.
@MainActor
final class ReelEditorCancelTests: XCTestCase {

    /// `AlphaDCPDocument` holds its model `unowned`, so the test has to keep
    /// the model alive for as long as the document it hands out.
    private var model: AlphaDCPModel!

    override func tearDown() {
        model = nil
        super.tearDown()
    }

    private func makeDocument() -> AlphaDCPDocument {
        model = AlphaDCPModel()
        model.createProject(title: "Test", profile: .smpteBv21, fps: 25)
        return model.document!
    }

    private func composition(_ title: String) -> DCPComposition {
        DCPComposition(standard: .smpte, title: title)
    }

    /// The editor's own edits are undone.
    func testCancelRevertsThisEditorsEdit() {
        let document = makeDocument()
        document.dcpCompositions = [composition("Original")]
        let editor = ReelEditorModel(initial: document.dcpCompositions, document: document)

        editor.compositions[0].title = "Edited"
        XCTAssertEqual(document.dcpCompositions.first?.title, "Edited")

        editor.cancel()
        XCTAssertEqual(document.dcpCompositions.first?.title, "Original")
    }

    /// The bug: a CPL added elsewhere while the sheet was open must survive.
    func testCancelKeepsACompositionAddedElsewhere() {
        let document = makeDocument()
        document.dcpCompositions = [composition("First")]
        let editor = ReelEditorModel(initial: document.dcpCompositions, document: document)

        editor.compositions[0].title = "First edited"
        // …meanwhile, the navigator adds a CPL.
        document.dcpCompositions.append(composition("Added in navigator"))

        editor.cancel()

        XCTAssertEqual(document.dcpCompositions.count, 2,
                       "the navigator's CPL must not be discarded by Cancel")
        XCTAssertEqual(document.dcpCompositions.map(\.title),
                       ["First", "Added in navigator"],
                       "our edit is reverted; theirs is left alone")
    }

    /// An edit made elsewhere to a CPL this editor never touched also survives.
    func testCancelKeepsAnEditMadeElsewhereToAnUntouchedComposition() {
        let document = makeDocument()
        document.dcpCompositions = [composition("A"), composition("B")]
        let editor = ReelEditorModel(initial: document.dcpCompositions, document: document)

        editor.compositions[0].title = "A edited"
        // Something else renames B while the sheet is open.
        var live = document.dcpCompositions
        live[1].title = "B renamed elsewhere"
        document.dcpCompositions = live

        editor.cancel()

        XCTAssertEqual(document.dcpCompositions.map(\.title), ["A", "B renamed elsewhere"])
    }

    /// A CPL this editor created is removed again.
    func testCancelDropsACompositionThisEditorCreated() {
        let document = makeDocument()
        document.dcpCompositions = [composition("Kept")]
        let editor = ReelEditorModel(initial: document.dcpCompositions, document: document)

        editor.compositions.append(composition("Made in the editor"))
        XCTAssertEqual(document.dcpCompositions.count, 2)

        editor.cancel()
        XCTAssertEqual(document.dcpCompositions.map(\.title), ["Kept"])
    }

    /// A CPL this editor removed comes back, in its original position.
    func testCancelReinstatesACompositionThisEditorRemoved() {
        let document = makeDocument()
        document.dcpCompositions = [composition("A"), composition("B"), composition("C")]
        let editor = ReelEditorModel(initial: document.dcpCompositions, document: document)

        editor.compositions.remove(at: 1)
        XCTAssertEqual(document.dcpCompositions.map(\.title), ["A", "C"])

        editor.cancel()
        XCTAssertEqual(document.dcpCompositions.map(\.title), ["A", "B", "C"],
                       "restored where it was, not appended")
    }

    /// Cancel with no edits touches nothing — in particular it must not stamp
    /// the document dirty or revert a concurrent change.
    func testCancelWithoutEditsIsANoOp() {
        let document = makeDocument()
        document.dcpCompositions = [composition("A")]
        let editor = ReelEditorModel(initial: document.dcpCompositions, document: document)

        document.dcpCompositions.append(composition("Added elsewhere"))
        editor.cancel()

        XCTAssertEqual(document.dcpCompositions.map(\.title), ["A", "Added elsewhere"])
    }
}
