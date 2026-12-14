import XCTest
import AlphaSubCore
import AlphaSubDCPRead
@testable import AlphaDCPKit

/// `DCPSubtitleSource.unwrappableMXF(in:)` answers "which file on disk can
/// this subtitle be unwrapped back into?".
///
/// It is worth pinning because the answer is never the obvious one: a package
/// import parses the reel's MXF into an EMBEDDED source and re-points the reel
/// slot at the parsed track, so by the time the Bin draws the row, neither the
/// origin nor the composition names the file any more. That is how the
/// "Unwrap Essence" item silently disappeared from every imported subtitle.
final class SubtitleSourceUnwrapTests: XCTestCase {

    private var directory = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("unwrap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// A file that exists, so the resolver's existence check passes.
    private func makeFile(_ name: String) -> String {
        let url = directory.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: Data("x".utf8))
        return url.path
    }

    private func makeReel(subtitle: DCPAssetRef?) -> DCPReel {
        var reel = DCPReel(uuid: UUID())
        reel.picture = DCPAssetRef(kind: .picture, editRateNum: 24,
                                   intrinsicDuration: 240, duration: 240)
        reel.subtitle = subtitle
        return reel
    }

    private func fileSubtitle(path: String) -> DCPAssetRef {
        DCPAssetRef(kind: .subtitle, editRateNum: 24, intrinsicDuration: 240,
                    duration: 240, filePath: path)
    }

    private func makeProject(reels: [DCPReel],
                             compositionID: UUID = UUID()) -> (DCPProject, UUID) {
        let composition = DCPComposition(uuid: compositionID, standard: .smpte,
                                         title: "Film", reels: reels)
        var project = DCPProject(title: "Film")
        project.compositions = [composition]
        return (project, compositionID)
    }

    // MARK: Origin and recorded path

    func testPassthroughOriginIsUnwrappable() {
        let path = makeFile("passthrough.mxf")
        let source = DCPSubtitleSource(name: "DE", origin: .mxf(path: path))

        XCTAssertEqual(source.unwrappableMXF(in: nil)?.path, path)
    }

    /// The package-import case: the cues live in the project archive, and only
    /// `sourceAssetPath` remembers where they were read from.
    func testEmbeddedSourceUnwrapsViaRecordedAssetPath() {
        let path = makeFile("reel1_sub.mxf")
        let source = DCPSubtitleSource(name: "FR",
                                       origin: .embedded(entry: "subtitles/x.json"),
                                       sourceAssetPath: path)

        XCTAssertEqual(source.unwrappableMXF(in: nil)?.path, path)
    }

    func testMissingFileIsNotOffered() {
        let source = DCPSubtitleSource(
            name: "FR", origin: .embedded(entry: "subtitles/x.json"),
            sourceAssetPath: directory.appendingPathComponent("gone.mxf").path)

        XCTAssertNil(source.unwrappableMXF(in: nil),
                     "offering to unwrap a file that is not there only fails later, in a sheet")
    }

    func testNonMXFSourceIsNotOffered() {
        let path = makeFile("subs.srt")
        let source = DCPSubtitleSource(name: "FR",
                                       origin: .embedded(entry: "subtitles/x.json"),
                                       sourceAssetPath: path)

        XCTAssertNil(source.unwrappableMXF(in: nil))
    }

    // MARK: Reel-slot fallback

    /// A project saved before `sourceAssetPath` existed: the reel slot still
    /// names the file, and the slot names this source's track.
    func testReelSlotNamingThisSourceIsUsed() {
        let path = makeFile("named.mxf")
        let id = UUID()
        var ref = fileSubtitle(path: path)
        ref.sourceTrackID = id
        let (project, _) = makeProject(reels: [makeReel(subtitle: ref)])
        let source = DCPSubtitleSource(id: id, name: "FR",
                                       origin: .embedded(entry: "subtitles/x.json"))

        XCTAssertEqual(source.unwrappableMXF(in: project)?.path, path)
    }

    func testReelBoundToThisSourceIsUsed() {
        let path = makeFile("reel2.mxf")
        let compID = UUID()
        let (project, _) = makeProject(
            reels: [makeReel(subtitle: fileSubtitle(path: makeFile("reel1.mxf"))),
                    makeReel(subtitle: fileSubtitle(path: path))],
            compositionID: compID)
        let source = DCPSubtitleSource(
            name: "FR", origin: .embedded(entry: "subtitles/x.json"),
            binding: .reelLocal(compositionID: compID, reelIndex: 1),
            compositionID: compID)

        XCTAssertEqual(source.unwrappableMXF(in: project)?.path, path,
                       "reel 2's source must unwrap reel 2's essence, not reel 1's")
    }

    /// The single-reel merged import: nothing stamps a track id on the slot,
    /// but that composition has exactly one subtitle, so it is unambiguous.
    func testSingleSubtitleOfItsCompositionIsUsed() {
        let path = makeFile("only.mxf")
        let compID = UUID()
        let (project, _) = makeProject(reels: [makeReel(subtitle: fileSubtitle(path: path))],
                                       compositionID: compID)
        let source = DCPSubtitleSource(name: "FR",
                                       origin: .embedded(entry: "subtitles/x.json"),
                                       compositionID: compID)

        XCTAssertEqual(source.unwrappableMXF(in: project)?.path, path)
    }

    /// The mirror case: an unattributed slot in a composition this source does
    /// not belong to must not be offered — handing back another reel's essence
    /// is worse than offering nothing.
    func testUnrelatedReelIsNotOffered() {
        let compID = UUID()
        let (project, _) = makeProject(
            reels: [makeReel(subtitle: fileSubtitle(path: makeFile("r1.mxf"))),
                    makeReel(subtitle: fileSubtitle(path: makeFile("r2.mxf")))],
            compositionID: compID)
        let source = DCPSubtitleSource(name: "FR",
                                       origin: .embedded(entry: "subtitles/x.json"),
                                       compositionID: compID)

        XCTAssertNil(source.unwrappableMXF(in: project),
                     "two candidate reels and nothing tying either to this source")
    }
}
