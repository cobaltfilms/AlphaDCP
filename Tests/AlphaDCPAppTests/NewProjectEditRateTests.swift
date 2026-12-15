import XCTest
import AlphaSubCore
import AlphaSubFormats
import AlphaSubDCPRead
import AlphaDCPKit
@testable import AlphaDCPApp

/// #34, through the model: a new project made at the sheet's 24 fps takes 25
/// from its first picture — undoably, before the subtitles of the same drop
/// are conformed, and from the reel editor too.
@MainActor
final class NewProjectEditRateTests: XCTestCase {

    private var folder: URL!

    override func setUpWithError() throws {
        registerAllFormats()
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("editrate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private let picture = DCPPoolAsset(name: "ExampleFilm_pic.mxf", kind: .picture,
                                       path: "/essence/ExampleFilm_pic.mxf",
                                       editRateNum: 25, editRateDen: 1, durationEditUnits: 2500)

    private func newProject() -> AlphaDCPModel {
        let model = AlphaDCPModel()
        model.createProject(title: "ExampleFilm", profile: .smpteBv21, fps: 24)
        return model
    }

    func testTheFirstPictureDecidesAndNewCPLsFollow() throws {
        let model = newProject()
        let said = try XCTUnwrap(model.adoptEditRate(ofFirstPictureIn: [picture], snapshot: true))
        XCTAssertTrue(said.contains("25"), said)
        _ = model.addComposition()
        XCTAssertEqual(model.store?.project.compositions.map(\.editRateNum), [25, 25])
    }

    /// Undo takes the rate back, and nothing else keeps the 25.
    func testUndoRestoresTheRate() throws {
        let model = newProject()
        XCTAssertNotNil(model.adoptEditRate(ofFirstPictureIn: [picture], snapshot: true))
        model.undo()
        XCTAssertEqual(model.store?.project.compositions.map(\.editRateNum), [24])
        _ = model.addComposition()
        XCTAssertEqual(model.store?.project.compositions.map(\.editRateNum), [24, 24])
    }

    /// The finding: an SRT and a 25 fps picture in one drop. The cues used to
    /// be conformed at the sheet's 24 and the CPL then ran at 25.
    func testSubtitlesOfTheSameDropAreConformedAtThePicturesRate() throws {
        let srt = folder.appendingPathComponent("ExampleFilm.srt")
        try "1\n00:00:01,000 --> 00:00:02,000\nA Quiet Sea\n".write(to: srt, atomically: true, encoding: .utf8)
        let mxf = URL(fileURLWithPath: picture.path)
        let model = newProject()
        model.importFiles([srt, mxf], probing: { urls in
            (urls.contains(mxf) ? [self.picture] : [], [])
        })
        let store = try XCTUnwrap(model.store)
        XCTAssertEqual(store.project.compositions.first?.editRateNum, 25)
        let source = try XCTUnwrap(store.project.subtitleSources.first)
        let cue = try XCTUnwrap(store.track(for: source.id)?.subtitles.first)
        // Conformed at 24 first, the cue would sit on the 24 fps grid.
        XCTAssertEqual(cue.startTime.frameRate, .fps25, "the cues are counted at the rate the CPL runs at")
        XCTAssertEqual(cue.startTime.totalFrames, 25)
    }

    /// A picture placed straight from the reel editor, not through the Assets.
    func testTheReelEditorPictureSetsTheRate() throws {
        let model = newProject()
        let document = try XCTUnwrap(model.document)
        let editor = ReelEditorModel(initial: document.dcpCompositions, document: document)
        XCTAssertNil(editor.adoptEditRate(ofEssence: .sound, rateNum: 25, rateDen: 1, named: "snd.mxf"))
        XCTAssertNotNil(editor.adoptEditRate(ofEssence: .picture, rateNum: 25, rateDen: 1, named: "pic.mxf"))
        XCTAssertEqual(document.dcpCompositions.map(\.editRateNum), [25])
    }
}
