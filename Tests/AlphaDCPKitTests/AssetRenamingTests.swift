import XCTest
import AlphaSubDCPRead
@testable import AlphaDCPKit

/// A DCP names its essence after a UUID, so the Bin shows
/// "AUDIO_4c603bb2-c94c-4f2f-8dc5-dd414071a548.mxf" for every mix in the
/// project. An operator can give a pooled asset a name they can read.
///
/// The name is project state and must stay there: the package keeps the file
/// names it has, and nothing the writer emits may carry it. The tests below
/// cover both halves — that the name reaches every place the project shows the
/// asset, and that it reaches nothing the exporter writes.
final class AssetRenamingTests: XCTestCase {

    private func asset(_ fileName: String,
                       kind: DCPAssetKind = .picture,
                       dir: String = "/dcp") -> DCPPoolAsset {
        DCPPoolAsset(name: fileName, kind: kind, path: "\(dir)/\(fileName)",
                     editRateNum: 25, editRateDen: 1, durationEditUnits: 100000,
                     assetUUID: UUID(), essenceTypeLabel: "JPEG 2000 pictures")
    }

    // MARK: The rename itself

    func testRenamingChangesOnlyTheDisplayName() {
        var pool = DCPAssetPool(assets: [asset("VIDEO_19cb9192-c714-4be8-b5bb-bbd1a70a274c.mxf")])
        let id = pool.assets[0].id
        let path = pool.assets[0].path

        pool.rename(id: id, to: "Reel 1 — picture")

        XCTAssertEqual(pool.assets[0].name, "Reel 1 — picture")
        XCTAssertEqual(pool.assets[0].path, path, "the file is not moved")
        XCTAssertEqual(pool.assets[0].fileName,
                       "VIDEO_19cb9192-c714-4be8-b5bb-bbd1a70a274c.mxf",
                       "the file keeps its own name")
        XCTAssertTrue(pool.assets[0].isRenamed)
    }

    func testAnEmptyNameResetsToTheFileName() {
        var pool = DCPAssetPool(assets: [asset("VIDEO_abc.mxf")])
        let id = pool.assets[0].id
        pool.rename(id: id, to: "Reel 1")
        pool.rename(id: id, to: "   ")
        XCTAssertEqual(pool.assets[0].name, "VIDEO_abc.mxf")
        XCTAssertFalse(pool.assets[0].isRenamed)
    }

    func testRenamingAnUnknownIDChangesNothing() {
        var pool = DCPAssetPool(assets: [asset("VIDEO_abc.mxf")])
        pool.rename(id: UUID(), to: "Something else")
        XCTAssertEqual(pool.assets[0].name, "VIDEO_abc.mxf")
    }

    func testAFreshlyImportedAssetIsNotConsideredRenamed() {
        let a = asset("AUDIO_4c603bb2.mxf", kind: .sound)
        XCTAssertFalse(a.isRenamed, "the seeded name is the file name")
    }

    // MARK: Everywhere it is called

    /// Reel slots and the composition outline know a path and nothing else.
    func testTheNameResolvesFromAPath() {
        var pool = DCPAssetPool(assets: [asset("VIDEO_19cb9192.mxf"),
                                         asset("AUDIO_4c603bb2.mxf", kind: .sound)])
        pool.rename(id: pool.assets[0].id, to: "Reel 1 — picture")

        XCTAssertEqual(pool.displayName(forPath: "/dcp/VIDEO_19cb9192.mxf"), "Reel 1 — picture")
        XCTAssertEqual(pool.displayName(forPath: "/dcp/AUDIO_4c603bb2.mxf"), "AUDIO_4c603bb2.mxf",
                       "an un-renamed asset still reads as its file")
    }

    /// An OV's essence is referenced but never pooled, so there is no name to
    /// resolve — the file's own is the honest answer, not a blank.
    func testEssenceOutsideThePoolFallsBackToItsFileName() {
        let pool = DCPAssetPool(assets: [asset("VIDEO_19cb9192.mxf")])
        XCTAssertEqual(pool.displayName(forPath: "/elsewhere/OV_VIDEO_1e03571f.mxf"),
                       "OV_VIDEO_1e03571f.mxf")
    }

    func testTheNameSurvivesSavingAndReopeningTheProject() throws {
        var pool = DCPAssetPool(assets: [asset("VIDEO_19cb9192.mxf")])
        pool.rename(id: pool.assets[0].id, to: "Reel 1 — picture")

        let reloaded = try JSONDecoder().decode(DCPAssetPool.self,
                                                from: JSONEncoder().encode(pool))
        XCTAssertEqual(reloaded.assets[0].name, "Reel 1 — picture")
    }

    // MARK: Nothing of it reaches the package

    /// The ref is everything the writer is given about an asset. If the name
    /// is not on it, no CPL, PKL or ASSETMAP can carry it — this is the test
    /// that keeps a cosmetic feature cosmetic.
    func testTheRefTheWriterSeesCarriesNoDisplayName() {
        var pool = DCPAssetPool(assets: [asset("VIDEO_19cb9192.mxf")])
        pool.rename(id: pool.assets[0].id, to: "Reel 1 — picture")

        let ref = pool.assets[0].assetRef()
        XCTAssertNil(ref.annotation,
                     "AnnotationText is written from this and would put the name in the CPL")
        XCTAssertEqual(ref.filePath, "/dcp/VIDEO_19cb9192.mxf",
                       "the writer still reads the real file")

        // Belt and braces: no field on the ref holds the typed name at all.
        let mirrored = Mirror(reflecting: ref).children.compactMap { $0.value as? String }
        XCTAssertFalse(mirrored.contains("Reel 1 — picture"))
    }

    /// Renaming after placement must not retroactively taint a ref either.
    func testRenamingAfterPlacementLeavesThePlacedRefAlone() {
        var pool = DCPAssetPool(assets: [asset("VIDEO_19cb9192.mxf")])
        let ref = pool.assets[0].assetRef()
        pool.rename(id: pool.assets[0].id, to: "Reel 1 — picture")

        XCTAssertNil(ref.annotation)
        XCTAssertEqual(ref.filePath, "/dcp/VIDEO_19cb9192.mxf")
    }
}
