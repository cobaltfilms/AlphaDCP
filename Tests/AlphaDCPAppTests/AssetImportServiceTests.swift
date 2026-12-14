import XCTest
import AlphaSubCore
import AlphaSubDCPRead
import AlphaDCPKit
@testable import AlphaDCPApp

/// Asset classification and the DCP-import → asset-pool bridge.
///
/// `poolAssets(fromCompositions:)` is the testable core of
/// `poolAssets(from:packageURL:)` — `DCPPackageReader.ImportResult` has no
/// public memberwise init (it lives in AlphaSubDCPRead), so the public entry
/// point flattens compositions and delegates here.
final class AssetImportServiceTests: XCTestCase {

    // MARK: Fixtures

    private func ref(_ kind: DCPAssetKind, path: String?, uuid: UUID = UUID()) -> DCPAssetRef {
        DCPAssetRef(uuid: uuid, kind: kind, editRateNum: 24, editRateDen: 1,
                    intrinsicDuration: 240, entryPoint: 0, duration: 240,
                    filePath: path)
    }

    private func reel(picture: DCPAssetRef? = nil,
                      sound: DCPAssetRef? = nil,
                      subtitle: DCPAssetRef? = nil) -> DCPReel {
        DCPReel(picture: picture, sound: sound, subtitle: subtitle)
    }

    private func composition(reels: [DCPReel]) -> DCPComposition {
        DCPComposition(standard: .smpte, title: "Test CPL", reels: reels)
    }

    // MARK: Dedupe

    /// A 6-reel reference-mode package points every reel at the same MXFs:
    /// the pool must hold ONE entry per file, not one per reel reference.
    func testPoolAssetsDeduplicatesSharedMXFAcrossReels() {
        let picture = ref(.picture, path: "/dcp/pic.mxf")
        let sound = ref(.sound, path: "/dcp/snd.mxf")
        let reels = (0..<3).map { _ in reel(picture: picture, sound: sound) }

        let assets = AssetImportService.poolAssets(fromCompositions: [composition(reels: reels)])

        XCTAssertEqual(assets.count, 2, "three reels sharing two files must yield two pool assets")
        XCTAssertEqual(assets.filter { $0.kind == .picture }.count, 1)
        XCTAssertEqual(assets.filter { $0.kind == .sound }.count, 1)
    }

    /// All three asset kinds an imported package references appear in the pool.
    func testPoolAssetsIncludesAllThreeKinds() {
        let reels = [reel(picture: ref(.picture, path: "/dcp/pic.mxf"),
                          sound: ref(.sound, path: "/dcp/snd.mxf"),
                          subtitle: ref(.subtitle, path: "/dcp/sub.xml"))]

        let assets = AssetImportService.poolAssets(fromCompositions: [composition(reels: reels)])

        XCTAssertEqual(Set(assets.map(\.kind)), [.picture, .sound, .subtitle])
        XCTAssertEqual(assets.map(\.name), ["pic.mxf", "snd.mxf", "sub.xml"])
    }

    /// Refs without a file path are OV-references into another package or
    /// project-authored subtitle slots — there is no file to pool.
    func testPoolAssetsSkipsRefsWithoutFilePath() {
        let reels = [reel(picture: ref(.picture, path: "/dcp/pic.mxf"),
                          subtitle: ref(.subtitle, path: nil)),
                     reel(subtitle: ref(.subtitle, path: ""))]

        let assets = AssetImportService.poolAssets(fromCompositions: [composition(reels: reels)])

        XCTAssertEqual(assets.count, 1)
        XCTAssertEqual(assets.first?.kind, .picture)
        XCTAssertFalse(assets.contains { $0.kind == .subtitle })
    }

    /// Multi-CPL packages share picture/sound across compositions while
    /// carrying per-CPL subtitles: dedupe spans compositions, not just reels.
    func testPoolAssetsDeduplicatesAcrossCompositions() {
        let sharedPicture = ref(.picture, path: "/dcp/pic.mxf")
        let cplA = composition(reels: [reel(picture: sharedPicture,
                                            subtitle: ref(.subtitle, path: "/dcp/sub_fr.xml"))])
        let cplB = composition(reels: [reel(picture: sharedPicture,
                                            subtitle: ref(.subtitle, path: "/dcp/sub_nl.xml"))])

        let assets = AssetImportService.poolAssets(fromCompositions: [cplA, cplB])

        XCTAssertEqual(assets.count, 3, "shared MXF once, one subtitle per CPL")
        XCTAssertEqual(assets.filter { $0.kind == .picture }.count, 1)
        XCTAssertEqual(assets.filter { $0.kind == .subtitle }.count, 2)
    }

    /// Encryption state and the CPL-declared key id are carried into the pool
    /// entry — a KDM-less package must still show its reels as encrypted.
    func testPoolAssetsCarriesEncryptionFlags() {
        let keyID = UUID()
        var picture = ref(.picture, path: "/dcp/pic.mxf")
        picture.keyID = keyID

        let assets = AssetImportService.poolAssets(
            fromCompositions: [composition(reels: [reel(picture: picture)])])

        XCTAssertEqual(assets.first?.isEncrypted, true)
        XCTAssertEqual(assets.first?.keyID, keyID)
    }

    // MARK: Loose-file classification

    /// `.xml` is timed text by declaration — a CPL/PKL dropped here is a user
    /// error the import surfaces, not something to guess around.
    func testKindForFileAtTreatsXMLAsSubtitle() {
        XCTAssertEqual(AssetImportService.kind(forFileAt: URL(fileURLWithPath: "/tmp/subs.xml")),
                       .subtitle)
    }

    /// An extension nobody recognises is `nil`, never a guessed kind — a wrong
    /// guess would put a file on a reel it does not belong on.
    func testKindForFileAtReturnsNilForUnknownExtension() {
        XCTAssertNil(AssetImportService.kind(forFileAt: URL(fileURLWithPath: "/tmp/readme.xyz")))
        XCTAssertNil(AssetImportService.kind(forFileAt: URL(fileURLWithPath: "/tmp/noextension")))
    }

    /// An MXF that cannot be probed (missing/corrupt) is `nil`, not a guess —
    /// the extension says nothing about the essence inside.
    func testKindForFileAtReturnsNilForUnproebableMXF() {
        XCTAssertNil(AssetImportService.kind(forFileAt: URL(fileURLWithPath: "/tmp/nonexistent.mxf")))
    }

    /// WAV is sound without needing a probe.
    func testKindForFileAtClassifiesWAVAsSound() {
        XCTAssertEqual(AssetImportService.kind(forFileAt: URL(fileURLWithPath: "/tmp/audio.wav")),
                       .sound)
    }
}

// MARK: - Imported subtitle timing
//
// A multi-reel package imports one subtitle track PER REEL, each counting from
// its own zero — ST 428-7 requires every reel's timed-text asset to start at
// 00:00:00:ZeroE. `DCPPackageReader` records that in the track's metadata.
// Ignoring it and calling every imported track composition-time put reel 2's
// subtitles at the top of the film: visible, but in the wrong reel and out of
// sync with the picture.

final class ImportedSubtitleBindingTests: XCTestCase {

    private func composition(reels: Int) -> DCPComposition {
        var composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "CPL")
        composition.editRateNum = 24
        composition.editRateDen = 1
        composition.reels = (0..<reels).map { _ in
            var reel = DCPReel(uuid: UUID())
            reel.picture = DCPAssetRef(uuid: UUID(), kind: .picture,
                                       editRateNum: 24, editRateDen: 1,
                                       intrinsicDuration: 240, entryPoint: 0, duration: 240)
            return reel
        }
        return composition
    }

    private func reelLocalTrack(reel: Int, cpl: UUID) -> Track {
        var track = Track(id: UUID(), name: "sub", language: LanguageCode("fr"))
        track.metadata[DCPPackageReader.reelLocalMetadataKey] = "1"
        track.metadata[DCPPackageReader.reelIndexMetadataKey] = String(reel)
        track.metadata[DCPPackageReader.reelCompositionMetadataKey] = cpl.uuidString
        return track
    }

    @MainActor
    func testAReelLocalTrackBindsToItsReel() {
        let model = AlphaDCPModel()
        let cpl = composition(reels: 3)
        let track = reelLocalTrack(reel: 2, cpl: cpl.uuid)

        let binding = model.importedBinding(for: track, in: [cpl])
        XCTAssertEqual(binding, .reelLocal(compositionID: cpl.uuid, reelIndex: 2),
                       "reel 2's subtitles must be timed against reel 2, not the film's start")
    }

    @MainActor
    func testAMergedTrackStaysCompositionTime() {
        let model = AlphaDCPModel()
        let cpl = composition(reels: 1)
        // No reel-local stamps: the reader merged and rebased it already.
        let track = Track(id: UUID(), name: "sub", language: LanguageCode("fr"))

        XCTAssertEqual(model.importedBinding(for: track, in: [cpl]), .compositionTime)
    }

    /// A stamp naming a reel that does not exist must not produce a binding
    /// that points off the end of the composition.
    @MainActor
    func testAnOutOfRangeReelFallsBackRatherThanDangling() {
        let model = AlphaDCPModel()
        let cpl = composition(reels: 2)
        let track = reelLocalTrack(reel: 7, cpl: cpl.uuid)

        XCTAssertEqual(model.importedBinding(for: track, in: [cpl]), .compositionTime)
    }

    @MainActor
    func testAStampForAnotherCPLIsIgnored() {
        let model = AlphaDCPModel()
        let cpl = composition(reels: 2)
        let track = reelLocalTrack(reel: 1, cpl: UUID())

        XCTAssertEqual(model.importedBinding(for: track, in: [cpl]), .compositionTime)
    }
}
