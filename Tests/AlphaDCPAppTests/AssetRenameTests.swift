import XCTest
import AppKit
import AlphaSubDCPRead
import AlphaDCPKit
@testable import AlphaDCPApp

/// #16: a double-click on a Bin asset renames it, through the same path as
/// Rename… — a pending edit from the moment the field opens.
@MainActor
final class AssetRenameTests: XCTestCase {

    private var model: AlphaDCPModel!
    private var store: DCPProjectStore { model.store! }
    private let assetID = UUID()

    override func setUp() {
        super.setUp()
        model = AlphaDCPModel()
        model.createProject(title: "Test", profile: .smpteBv21, fps: 25)
        _ = store.addPoolAsset(DCPPoolAsset(id: assetID, name: "PICTURE_example.mxf", kind: .picture,
                                            path: "/tmp/AlphaDCPTests/PICTURE_example.mxf",
                                            durationEditUnits: 250))
    }

    override func tearDown() {
        model = nil
        super.tearDown()
    }

    private var assetName: String? { store.project.assetPool.asset(id: assetID)?.name }

    /// The draft wired exactly as BinView wires it for Rename… and for a
    /// double-click.
    private func opening() -> AssetRenameDraft {
        let draft = AssetRenameDraft()
        let store = store, model = model!
        draft.begin(assetID: assetID, name: assetName ?? "", registry: model.pendingEdits) { id, name in
            BinView.applyRename(id, to: name, store: store, model: model)
        }
        return draft
    }

    func testTheSecondClickOfADoubleClickRenames() {
        XCTAssertEqual(BinRowClick.action(clickCount: 1), .select)
        XCTAssertEqual(BinRowClick.action(clickCount: 2), .rename)
        XCTAssertEqual(BinRowClick.action(clickCount: 3), .select, "a triple-click does not reopen it")
    }

    /// A save with the field still open writes what was typed: the open
    /// field is a pending edit.
    func testAnOpenRenameIsWrittenBeforeTheProjectIsRead() {
        let draft = opening()
        XCTAssertFalse(model.pendingEdits.isEmpty, "pending from the moment the field opens")
        draft.text = "Reel 1 picture"
        XCTAssertEqual(assetName, "PICTURE_example.mxf", "not written per keystroke")
        model.commitPendingEdits()
        XCTAssertEqual(assetName, "Reel 1 picture")
        XCTAssertTrue(model.isDirty)
        XCTAssertFalse(draft.isEditing)
        XCTAssertTrue(model.pendingEdits.isEmpty)
    }

    func testReturnWritesOnceAndLeavesNothingPending() {
        let draft = opening()
        draft.text = "Main picture"
        draft.commit()
        XCTAssertEqual(assetName, "Main picture")
        XCTAssertTrue(model.pendingEdits.isEmpty)
        model.commitPendingEdits()
        XCTAssertEqual(assetName, "Main picture")
    }

    func testEscapeDropsTheDraft() {
        let draft = opening()
        draft.text = "Not this"
        draft.cancel()
        XCTAssertTrue(model.pendingEdits.isEmpty)
        model.commitPendingEdits()
        XCTAssertEqual(assetName, "PICTURE_example.mxf")
        XCTAssertFalse(model.isDirty)
    }

    /// Leaving the name as it was is not an edit.
    func testAnUnchangedNameIsNotAnEdit() {
        let draft = opening()
        draft.commit()
        XCTAssertFalse(model.isDirty)
        XCTAssertFalse(store.canUndo)
    }

    /// Opening another asset's name writes the first, as leaving its field
    /// would have.
    func testOpeningAnotherRenameWritesTheFirst() {
        let other = UUID()
        _ = store.addPoolAsset(DCPPoolAsset(id: other, name: "SOUND_example.mxf", kind: .sound,
                                            path: "/tmp/AlphaDCPTests/SOUND_example.mxf"))
        let draft = opening()
        draft.text = "Picture"
        let store = store, model = model!
        draft.begin(assetID: other, name: "SOUND_example.mxf", registry: model.pendingEdits) { id, name in
            BinView.applyRename(id, to: name, store: store, model: model)
        }
        XCTAssertEqual(assetName, "Picture")
        XCTAssertEqual(draft.assetID, other)
        XCTAssertEqual(draft.text, "SOUND_example.mxf")
    }

    /// An emptied field goes back to the file name, as Reset Name does.
    func testAnEmptiedNameResetsToTheFileName() {
        store.renamePoolAsset(assetID, to: "Something")
        let draft = opening()
        draft.text = "  "
        draft.commit()
        XCTAssertEqual(assetName, "PICTURE_example.mxf")
    }

    /// The Bin that owns the draft goes away (the navigator switches to
    /// Compositions) with the name half typed: a save still writes it.
    func testANameTypedInABinThatWentAwayIsStillSaved() {
        var draft: AssetRenameDraft? = opening()
        draft?.text = "Typed then left"
        weak let gone = draft
        draft = nil
        XCTAssertNotNil(gone, "the pending edit keeps the draft")
        model.commitPendingEdits()
        XCTAssertEqual(assetName, "Typed then left")
    }

    /// A double-click on the row's icon while its field is open keeps what
    /// was typed.
    func testReopeningTheSameAssetKeepsTheTypedText() {
        let draft = opening()
        draft.text = "Half typ"
        let store = store, model = model!
        draft.begin(assetID: assetID, name: "PICTURE_example.mxf", registry: model.pendingEdits) { id, name in
            BinView.applyRename(id, to: name, store: store, model: model)
        }
        XCTAssertEqual(draft.text, "Half typ")
        XCTAssertEqual(assetName, "PICTURE_example.mxf", "nothing written by the second open")
    }

    /// A row activated from the keyboard or by VoiceOver has no click
    /// count to read; asking a key event for one raises.
    func testANonMouseActivationCountsOneClick() throws {
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                 timestamp: 0, windowNumber: 0, context: nil, characters: " ",
                                                 charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        XCTAssertEqual(BinRowClick.clickCount(of: key), 1)
        XCTAssertEqual(BinRowClick.clickCount(of: nil), 1)
        let double = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [],
                                                      timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
                                                      clickCount: 2, pressure: 0))
        XCTAssertEqual(BinRowClick.clickCount(of: double), 2)
    }
}
