import XCTest
import AlphaSubCore
import AlphaSubDCPRead
@testable import AlphaDCPKit

/// #34: a project made from existing essence takes the edit rate of its first
/// picture, instead of the New Project sheet's default — and only then.
final class EditRateFromFirstPictureTests: XCTestCase {

    private func picture(_ num: Int, _ den: Int = 1, name: String = "ExampleFilm_pic.mxf") -> DCPPoolAsset {
        DCPPoolAsset(name: name, kind: .picture, path: "/essence/\(name)",
                     editRateNum: num, editRateDen: den, durationEditUnits: 2400)
    }

    private func sound() -> DCPPoolAsset {
        DCPPoolAsset(name: "ExampleFilm_snd.mxf", kind: .sound, path: "/essence/ExampleFilm_snd.mxf",
                     editRateNum: 48, editRateDen: 1, durationEditUnits: 2400)
    }

    /// What New Project makes: "CPL 1" at the sheet's rate, one empty reel.
    private func newProjectStore(rate: Int = 24) -> DCPProjectStore {
        let store = DCPProjectStore(project: DCPProject(title: "ExampleFilm"))
        let id = store.addComposition(title: "CPL 1", editRateNum: rate)
        _ = store.addReel(to: id)
        return store
    }

    func testTheFirstPictureSetsTheRateOfAnEmptyProject() {
        let store = newProjectStore()
        let adopted = store.adoptEditRate(ofFirstPictureIn: [sound(), picture(25)])
        XCTAssertEqual(adopted?.num, 25)
        XCTAssertEqual(store.project.compositions.first?.editRateNum, 25)
        XCTAssertEqual(store.project.compositions.first?.editRateDen, 1)
    }

    func testAFractionalRateIsKeptWhole() {
        let store = newProjectStore()
        store.adoptEditRate(ofFirstPictureIn: [picture(24000, 1001)])
        XCTAssertEqual(store.project.compositions.first?.editRateNum, 24000)
        XCTAssertEqual(store.project.compositions.first?.editRateDen, 1001)
    }

    func testTheSameRateChangesNothing() {
        let store = newProjectStore(rate: 24)
        XCTAssertNil(store.adoptEditRate(ofFirstPictureIn: [picture(24)]))
    }

    func testSoundAloneDecidesNothing() {
        let store = newProjectStore()
        XCTAssertNil(store.adoptEditRate(ofFirstPictureIn: [sound()]))
        XCTAssertEqual(store.project.compositions.first?.editRateNum, 24)
    }

    /// Once a picture is in the bin, the next one is checked, not obeyed.
    func testASecondPictureNeverChangesTheRate() {
        let store = newProjectStore()
        let first = picture(25)
        store.adoptEditRate(ofFirstPictureIn: [first])
        store.addPoolAsset(first)
        XCTAssertNil(store.adoptEditRate(ofFirstPictureIn: [picture(24, name: "Other.mxf")]))
        XCTAssertEqual(store.project.compositions.first?.editRateNum, 25)
    }

    /// #34: subtitles already imported were conformed to the rate in
    /// force; the picture that follows does not move it under them.
    func testImportedSubtitlesKeepTheRate() {
        let store = newProjectStore()
        _ = store.addSource(DCPSubtitleSource(id: UUID(), name: "FR", language: "fr",
                                          origin: .embedded(entry: "subtitles/fr.json")),
                        track: Track(name: "FR", language: "fr"))
        XCTAssertNil(store.adoptEditRate(ofFirstPictureIn: [picture(25)]))
        XCTAssertEqual(store.project.compositions.first?.editRateNum, 24)
    }

    /// Anything placed on a reel already states the rate.
    func testAProjectWithContentKeepsItsRate() {
        let store = newProjectStore()
        var project = store.project
        project.compositions[0].reels[0].picture = DCPAssetRef(kind: .picture, editRateNum: 24,
                                                               intrinsicDuration: 240, duration: 240)
        let placed = DCPProjectStore(project: project)
        XCTAssertNil(placed.adoptEditRate(ofFirstPictureIn: [picture(25)]))
        XCTAssertEqual(placed.project.compositions.first?.editRateNum, 24)
    }
}
