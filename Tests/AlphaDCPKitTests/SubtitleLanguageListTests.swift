import XCTest
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite
@testable import AlphaDCPKit

/// #43: the Metadata tab's main subtitle language stayed empty after a French
/// track was added, while the export wrote "fr" into the CPL. The tab now shows
/// `DCPSubtitleLanguageList`, and these tests hold it to what the planner hands
/// the writer and what the writer puts in the CPL.
final class SubtitleLanguageListTests: XCTestCase {

    private func track(_ id: UUID, language: String) -> Track {
        var track = Track(id: id, name: "Subtitles", language: LanguageCode(language))
        track.subtitles = [Subtitle(startTime: Timecode(totalFrames: 24, frameRate: .fps24),
                                    endTime: Timecode(totalFrames: 72, frameRate: .fps24),
                                    textBlocks: [TextBlock(plainText: "A Quiet Sea")])]
        return track
    }

    private func reel(subtitleTrack id: UUID?) -> DCPReel {
        var reel = DCPReel(uuid: UUID())
        reel.picture = DCPAssetRef(kind: .picture, editRateNum: 24, editRateDen: 1,
                                   intrinsicDuration: 240, duration: 240)
        if let id {
            reel.subtitle = .projectSubtitle(trackID: id, editRateNum: 24, duration: 240)
        }
        return reel
    }

    private func project(trackLanguage: String?, reels: Int = 1,
                         metadata: (inout DCPCPLMetadata) -> Void = { _ in })
        -> (DCPProject, DCPComposition, [UUID: Track]) {
        let id = UUID()
        let hasTrack = trackLanguage != nil
        let composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "ExampleFilm",
                                         editRateNum: 24, editRateDen: 1,
                                         reels: (0..<reels).map { _ in reel(subtitleTrack: hasTrack ? id : nil) })
        let sources = hasTrack
            ? [DCPSubtitleSource(id: id, name: "FR", language: trackLanguage ?? "",
                                 origin: .embedded(entry: "subtitles/\(id.uuidString).json"))]
            : []
        var project = DCPProject(title: "ExampleFilm", compositions: [composition],
                                 subtitleSources: sources)
        metadata(&project.cplMetadata)
        let tracks = hasTrack ? [id: track(id, language: trackLanguage ?? "")] : [:]
        return (project, composition, tracks)
    }

    /// What the writer takes as the main language: `DCPPackageWriter.write`
    /// picks the first reel whose planned subtitle states one.
    private func writersMainLanguage(_ project: DCPProject, _ tracks: [UUID: Track]) throws -> String? {
        guard case .success(let plan) = DCPExportPlanner.plan(project: project, tracks: tracks,
                                                              packageName: "ExampleFilm")
        else { XCTFail("no plan"); return nil }
        return plan.request.versions.first?.reels
            .first(where: { !$0.track.language.rawValue.isEmpty })?.track.language.rawValue
    }

    private func cplList(_ project: DCPProject, _ composition: DCPComposition,
                         mainLanguage: String?) -> String? {
        var request = DCPExportPlanner.updateRequest(project: project, composition: composition)
        request.metadata = DCPExportPlanner.compositionMetadata(from: project, composition: composition,
                                                                packageName: composition.title)
        // The metadata asset is written only with a picture raster to state.
        request.metadata?.pictureWidth = 1998
        request.metadata?.pictureHeight = 1080
        let xml = DCPPackageWriter.buildCPL(request: request, cplName: composition.title,
                                            cplUUID: composition.uuid,
                                            subtitleRefs: composition.reels.map(\.subtitle),
                                            subtitleLanguage: mainLanguage,
                                            firstReelDuration: 240,
                                            reelUUIDs: composition.reels.map(\.uuid))
        return xml.components(separatedBy: "<meta:MainSubtitleLanguageList>").dropFirst().first?
            .components(separatedBy: "</meta:MainSubtitleLanguageList>").first
    }

    func testAnAddedTracksLanguageIsTheMainSubtitleLanguage() throws {
        let (project, composition, tracks) = project(trackLanguage: "fr")
        let list = DCPSubtitleLanguageList.resolve(for: composition, in: project, tracks: tracks)
        XCTAssertEqual(list.main, "fr")
        XCTAssertEqual(list.origin, .track(name: "FR"))
        XCTAssertEqual(list.written, ["fr"])

        let writers = try writersMainLanguage(project, tracks)
        XCTAssertEqual(writers, list.main, "the tab and the export give one answer")
        XCTAssertEqual(cplList(project, composition, mainLanguage: writers), "fr")
    }

    /// Added languages follow the main one, once each; the list an imported
    /// package declared (`mainSubtitleLanguages`) is not written, so it is not
    /// shown as if it were.
    func testAddedLanguagesFollowAndTheImportedListIsNotWritten() throws {
        let (project, composition, tracks) = project(trackLanguage: "fr") {
            $0.additionalSubtitleLanguages = ["nl", "FR"]
            $0.mainSubtitleLanguages = ["de"]
        }
        let list = DCPSubtitleLanguageList.resolve(for: composition, in: project, tracks: tracks)
        XCTAssertEqual(list.written, ["fr", "nl"])
        let writers = try writersMainLanguage(project, tracks)
        XCTAssertEqual(cplList(project, composition, mainLanguage: writers),
                       list.written.joined(separator: " "))
    }

    func testACompositionWithoutSubtitlesListsNothing() throws {
        let (project, composition, tracks) = project(trackLanguage: nil) {
            $0.additionalSubtitleLanguages = ["nl"]
        }
        let list = DCPSubtitleLanguageList.resolve(for: composition, in: project, tracks: tracks)
        XCTAssertEqual(list.origin, .noSubtitles)
        XCTAssertEqual(list.written, [])
        XCTAssertNil(cplList(project, composition, mainLanguage: nil))
    }

    /// A track that states no language: the CPL lists only what was added,
    /// and the tab says why the main language is missing.
    func testATrackWithoutALanguageIsReportedAsUnknown() throws {
        let (project, composition, tracks) = project(trackLanguage: "") {
            $0.additionalSubtitleLanguages = ["nl"]
        }
        let list = DCPSubtitleLanguageList.resolve(for: composition, in: project, tracks: tracks)
        XCTAssertNil(list.main)
        XCTAssertEqual(list.origin, .unknown)
        XCTAssertEqual(list.written, ["nl"])
        XCTAssertNil(try writersMainLanguage(project, tracks))
    }

    /// A source whose cues are not loaded is not written; it states nothing.
    func testATrackWithoutItsCuesStatesNothing() {
        let (project, composition, _) = project(trackLanguage: "fr")
        let list = DCPSubtitleLanguageList.resolve(for: composition, in: project, tracks: [:])
        XCTAssertEqual(list.origin, .noSubtitles)
    }

    /// An imported package's subtitle file: its own tag, else the language its
    /// CPL name gave the composition — what the planner hands the writer.
    func testAReferencedSubtitleFileFallsBackToTheCompositionsLanguage() throws {
        var composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "ExampleFilm",
                                         editRateNum: 24, editRateDen: 1, reels: [reel(subtitleTrack: nil)])
        var slot = DCPAssetRef(kind: .subtitle, editRateNum: 24, editRateDen: 1,
                               intrinsicDuration: 240, duration: 240)
        slot.filePath = "/nonexistent/sub.mxf"
        composition.reels[0].subtitle = slot
        composition.language = "NL"
        let project = DCPProject(title: "ExampleFilm", compositions: [composition])
        let list = DCPSubtitleLanguageList.resolve(for: composition, in: project, tracks: [:])
        XCTAssertEqual(list.main, "nl")
        XCTAssertEqual(list.origin, .subtitleFile)
        XCTAssertEqual(try writersMainLanguage(project, [:]), list.main)
    }

    /// #43: Update DCP took the asset's own tag only, so a package
    /// whose MainSubtitle states no language and whose name says NL was
    /// updated without the list the tab announced. It now asks the same rule.
    func testUpdateDCPWritesTheLanguageTheTabShows() {
        var composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "ExampleFilm",
                                         editRateNum: 24, editRateDen: 1, reels: [reel(subtitleTrack: nil)])
        var slot = DCPAssetRef(kind: .subtitle, editRateNum: 24, editRateDen: 1,
                               intrinsicDuration: 240, duration: 240)
        slot.filePath = "/nonexistent/sub.mxf"
        composition.reels[0].subtitle = slot
        composition.language = "NL"
        let project = DCPProject(title: "ExampleFilm", compositions: [composition])
        let shown = DCPSubtitleLanguageList.resolve(for: composition, in: project, tracks: [:])
        XCTAssertEqual(DCPSubtitleLanguageList.mainLanguageForUpdate(of: composition, in: project, tracks: [:]),
                       shown.main)
        XCTAssertEqual(shown.main, "nl")
    }

    /// The tab works the list out from track languages alone, off the main
    /// thread; it is the same answer.
    func testTheLanguagesAloneGiveTheSameList() {
        let (project, composition, tracks) = project(trackLanguage: "fr") {
            $0.additionalSubtitleLanguages = ["nl"]
        }
        XCTAssertEqual(DCPSubtitleLanguageList.resolve(for: composition, in: project, tracks: tracks),
                       DCPSubtitleLanguageList.resolve(for: composition, in: project,
                                                       trackLanguages: tracks.mapValues { $0.language.rawValue }))
    }

    /// Reel 1 untagged, reel 2 `fr-BE`, name FR. `main` wrote
    /// `fr-BE` on Update DCP; the tagged reel comes before the name's
    /// language again. An export from the Export window still writes `fr`
    /// (its planner fills reel 1 from the name), and the list says so.
    func testAReelsOwnTagComesBeforeTheNamesLanguage() {
        func passthrough(_ language: String?) -> DCPReel {
            var reel = reel(subtitleTrack: nil)
            var slot = DCPAssetRef(kind: .subtitle, editRateNum: 24, editRateDen: 1,
                                   intrinsicDuration: 240, duration: 240, language: language)
            slot.filePath = "/nonexistent/sub-\(language ?? "none").mxf"
            reel.subtitle = slot
            return reel
        }
        var composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "ExampleFilm",
                                         editRateNum: 24, editRateDen: 1,
                                         reels: [passthrough(nil), passthrough("fr-BE")])
        composition.language = "FR"
        let project = DCPProject(title: "ExampleFilm", compositions: [composition])
        let list = DCPSubtitleLanguageList.resolve(for: composition, in: project, tracks: [:])
        XCTAssertEqual(list.main, "fr-BE")
        XCTAssertEqual(list.written.first, "fr-BE")
        XCTAssertEqual(list.exportMain, "fr")
        XCTAssertEqual(DCPSubtitleLanguageList.mainLanguageForUpdate(of: composition, in: project, tracks: [:]),
                       "fr-BE")
    }
}
