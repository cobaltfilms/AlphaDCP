import XCTest
import AlphaSubDCPRead
@testable import AlphaDCPKit

/// #30: a reel slot, joined to its row in the Assets bin and the name it has
/// there.
final class DCPReelEssenceTests: XCTestCase {

    private func ref(_ kind: DCPAssetKind, path: String? = nil, annotation: String? = nil,
                     source: UUID? = nil) -> DCPAssetRef {
        var ref = DCPAssetRef(kind: kind, editRateNum: 24, intrinsicDuration: 240, duration: 240,
                              annotation: annotation, filePath: path)
        ref.sourceTrackID = source
        return ref
    }

    func testAPooledFileIsItsBinRowUnderItsBinName() {
        let id = UUID()
        var pool = DCPAssetPool()
        pool.assets = [DCPPoolAsset(id: id, name: "Reel 1 picture", kind: .picture, path: "/tmp/x/pic.mxf")]
        let project = DCPProject(assetPool: pool)
        let reel = DCPReel(picture: ref(.picture, path: "/tmp/x/pic.mxf"))
        XCTAssertEqual(project.essence(.picture, of: reel), DCPReelEssence(binItemID: id, name: "Reel 1 picture"))
    }

    /// A renamed asset is named by its new name; the file keeps its own.
    func testARenameReachesTheSlot() {
        let id = UUID()
        var pool = DCPAssetPool()
        pool.assets = [DCPPoolAsset(id: id, name: "snd.mxf", kind: .sound, path: "/tmp/x/snd.mxf")]
        pool.rename(id: id, to: "Mix 5.1")
        let project = DCPProject(assetPool: pool)
        let reel = DCPReel(sound: ref(.sound, path: "/tmp/x/snd.mxf"))
        XCTAssertEqual(project.essence(.sound, of: reel)?.name, "Mix 5.1")
    }

    /// A file the pool does not hold (an OV's essence) has a name and no row.
    func testAFileOutsideThePoolHasNoRow() {
        let project = DCPProject()
        let reel = DCPReel(picture: ref(.picture, path: "/tmp/x/elsewhere.mxf"))
        XCTAssertEqual(project.essence(.picture, of: reel),
                       DCPReelEssence(binItemID: nil, name: "elsewhere.mxf"))
    }

    func testAnAuthoredSubtitleIsItsSource() {
        let source = DCPSubtitleSource(name: "French subtitles", language: "fr",
                                       origin: .file(path: "/tmp/x/fr.srt", format: "srt"))
        let project = DCPProject(subtitleSources: [source])
        // The output path an authored subtitle carries is not what it is.
        let reel = DCPReel(subtitle: ref(.subtitle, path: "/tmp/x/out.mxf", source: source.id))
        XCTAssertEqual(project.essence(.subtitle, of: reel),
                       DCPReelEssence(binItemID: source.id, name: "French subtitles"))
    }

    func testALinkedSoundIsItsSource() {
        let sound = DCPSoundSource(name: "Mix 5.1", routing: DCPAudioRouting(), durationSeconds: 10)
        let project = DCPProject(soundSources: [sound])
        let reel = DCPReel(sound: ref(.sound, source: sound.id))
        XCTAssertEqual(project.essence(.sound, of: reel), DCPReelEssence(binItemID: sound.id, name: sound.name))
    }

    func testAnAnnotationNamesAnUnknownSlot() {
        let reel = DCPReel(picture: ref(.picture, annotation: "  Picture of reel 2 "))
        XCTAssertEqual(DCPProject().essence(.picture, of: reel), DCPReelEssence(binItemID: nil, name: "Picture of reel 2"))
    }

    func testAnEmptySlotIsNothing() {
        let essences = DCPProject().essences(of: DCPReel())
        XCTAssertNil(essences.picture)
        XCTAssertNil(essences.sound)
        XCTAssertNil(essences[.subtitle])
    }
}
