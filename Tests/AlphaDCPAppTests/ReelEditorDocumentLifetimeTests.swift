import XCTest
import AlphaSubCore
import AlphaSubDCPRead
@testable import AlphaDCPApp

/// The reel editor outliving the document it was made for.
///
/// Opening a project builds a new `AlphaDCPDocument`, but the reel pane kept its
/// identity and so its @StateObject editor, which held the old document
/// `unowned`. The old document was freed, and the next CPL-tab click aborted in
/// `swift_abortRetainUnowned` — crash reports from 1.0.6 and 1.1.0b10 both.
@MainActor
final class ReelEditorDocumentLifetimeTests: XCTestCase {

    private var model: AlphaDCPModel!

    override func tearDown() {
        model = nil
        super.tearDown()
    }

    func testAnEditorSurvivesItsDocumentBeingReplaced() {
        model = AlphaDCPModel()
        model.createProject(title: "First", profile: .smpte422, fps: 25)
        var editor: ReelEditorModel? = {
            let document = model.document!
            document.dcpCompositions = [DCPComposition(standard: .smpte, title: "A"),
                                        DCPComposition(standard: .smpte, title: "B")]
            return ReelEditorModel(initial: document.dcpCompositions, document: document)
        }()

        // Opening another project replaces the model's document; the app then
        // holds nothing of the first one but the editor.
        model.createProject(title: "Second", profile: .smpte422, fps: 25)

        // The exact path of the crash: a CPL tab, clicked.
        editor?.selectedCPL = 1
        XCTAssertEqual(editor?.compositions.map(\.title), ["A", "B"])
        editor = nil
    }
}
