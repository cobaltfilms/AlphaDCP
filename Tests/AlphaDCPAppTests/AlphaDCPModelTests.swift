import XCTest
import AlphaSubCore
import AlphaSubDCPNaming
import AlphaDCPKit
@testable import AlphaDCPApp

/// The app-model lifecycle and the sheet-visibility invariants behind the two
/// shipped UI bugs. Both bugs lived in view composition, but the model-level
/// facts they depended on are testable — and are pinned down here.
@MainActor
final class AlphaDCPModelTests: XCTestCase {

    // MARK: Sheet visibility

    /// The welcome-screen invariant: New Project must be able to raise its
    /// sheet with NO project open. This is the model half of the bug where the
    /// sheet was attached inside the `loaded(store)` branch — the button on
    /// the welcome screen set the flag, and nothing rendered because the
    /// attachment point only existed once a store was loaded.
    func testNewProjectSetsFlagWithNoStoreLoaded() {
        let model = AlphaDCPModel()
        XCTAssertFalse(model.isLoaded)
        model.newProject()
        XCTAssertTrue(model.showingNewProject)
        XCTAssertFalse(model.isLoaded, "asking for the sheet must not load anything")
    }

    /// The sheet is dismissible in the same no-store state (the Cancel path).
    func testNewProjectCancelClearsFlagWithNoStoreLoaded() {
        let model = AlphaDCPModel()
        model.newProject()
        model.showingNewProject = false   // what NewProjectSheet.onCancel does
        XCTAssertFalse(model.showingNewProject)
        XCTAssertNil(model.store)
    }

    // MARK: createProject

    func testCreateProjectBuildsStoreWithChosenProfileTitleAndRate() {
        let model = AlphaDCPModel()
        model.newProject()
        model.createProject(title: "Mon Film", profile: .smpteBv21, fps: 25)

        XCTAssertTrue(model.isLoaded)
        XCTAssertEqual(model.project?.title, "Mon Film")
        XCTAssertEqual(model.project?.profile, .smpteBv21)
        XCTAssertEqual(model.defaultEditRate, 25)
    }

    func testCreateProjectClearsDirtyAndSheetState() {
        let model = AlphaDCPModel()
        model.newProject()
        model.markDirty()
        XCTAssertTrue(model.isDirty)

        model.createProject(title: "", profile: .interop, fps: 24)

        XCTAssertFalse(model.isDirty)
        XCTAssertFalse(model.showingNewProject)
        XCTAssertNil(model.fileURL)
        XCTAssertNil(model.message)
        XCTAssertEqual(model.project?.title, "Untitled", "empty title falls back")
    }

    // MARK: Opening a second project

    /// Whatever belonged to the old project must not leak into the new one:
    /// content keys are re-read per package, and a playback pipeline aimed at
    /// the old reels would show the wrong frames.
    func testOpeningSecondProjectResetsContentKeysAndPlayback() {
        let model = AlphaDCPModel()
        model.createProject(title: "First", profile: .smpte422, fps: 24)
        let firstDocument = model.document
        XCTAssertNotNil(firstDocument)

        // Stage the session state a DCP import would have produced.
        model.contentKeys = [UUID(): Data([0x00]), UUID(): Data([0x01])]

        model.createProject(title: "Second", profile: .interop, fps: 30)

        XCTAssertTrue(model.contentKeys.isEmpty,
                      "content keys of the previous package must not survive a project switch")
        XCTAssertNil(model.dcpPicture, "playback of the old project must be stopped")
        XCTAssertFalse(model.isOpeningPicture)
        XCTAssertTrue(firstDocument !== model.document,
                      "the panel adapter must be rebuilt for the new store")
    }

    // MARK: Export gating

    /// The Export menu item is `.disabled(!model.canExport)` — the logic half
    /// of the CommandGroup bug is this gate, and it must say "no" precisely
    /// when there is nothing to write.
    func testCanExportRequiresLoadedProjectWithAComposition() {
        let model = AlphaDCPModel()
        XCTAssertFalse(model.canExport, "no project — nothing to export")

        model.createProject(title: "Empty", profile: .smpte422, fps: 24)
        XCTAssertTrue(model.canExport, "a new project starts with CPL 1")

        // Remove the starter CPL: a project with no CPL has nothing to write.
        for composition in model.store?.project.compositions ?? [] {
            model.store?.removeComposition(composition.uuid)
        }
        XCTAssertFalse(model.canExport, "a project with no CPL has nothing to write")

        _ = model.store?.addComposition(title: "CPL 1", editRateNum: 24, editRateDen: 1)
        XCTAssertTrue(model.canExport)
    }

    func testCreateProjectStartsWithOneCPLAndOneReel() {
        let model = AlphaDCPModel()
        model.createProject(title: "Fresh", profile: .smpteBv21, fps: 25)

        let compositions = model.store?.project.compositions ?? []
        XCTAssertEqual(compositions.count, 1)
        XCTAssertEqual(compositions.first?.title, "CPL 1")
        XCTAssertEqual(compositions.first?.reels.count, 1, "a CPL with no reel can hold nothing")
        XCTAssertEqual(compositions.first?.editRateNum, 25, "the rate chosen at creation")
        XCTAssertEqual(model.selectedCompositionID, compositions.first?.uuid)
        XCTAssertFalse(model.isDirty, "a fresh project has nothing to save yet")
        XCTAssertFalse(model.canUndo, "nothing before the starter CPL to go back to")

        // The outline's "+" numbers on from there.
        model.addComposition()
        XCTAssertEqual(model.store?.project.compositions.map(\.title), ["CPL 1", "CPL 2"])
        XCTAssertTrue(model.canUndo)
    }

    // MARK: Window title

    func testWindowTitleReflectsProjectAndDirtyState() {
        let model = AlphaDCPModel()
        XCTAssertEqual(model.windowTitle, "AlphaDCP")

        model.createProject(title: "Feature", profile: .smpte422, fps: 24)
        XCTAssertEqual(model.windowTitle, "Feature")

        model.markDirty()
        XCTAssertEqual(model.windowTitle, "Feature — Edited")
    }
}
