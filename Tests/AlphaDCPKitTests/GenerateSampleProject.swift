import XCTest
import AlphaSubCore
import AlphaSubDCPRead
@testable import AlphaDCPKit

/// Writes a realistic `.alphadcp` for manual UI testing.
///
/// Skipped unless `ALPHADCP_FIXTURE_OUT` names a destination, so it never runs
/// in CI. It exists because hand-writing the JSON is a trap: `DCPProject`
/// contains enums with associated values and a `[UUID: String]` dictionary,
/// and Swift encodes both in shapes that are easy to guess wrong (non-String
/// dictionary keys become a *flat array*, not an object). Generating through
/// the real encoder is the only way to be sure the fixture matches what the app
/// will actually read.
///
/// Mirrors `Tests/DCPTests/GenerateSampleVF.swift`, which does the same for DCPs.
///
///     ALPHADCP_FIXTURE_OUT=/tmp/Fixture.alphadcp \
///       swift test --filter GenerateSampleProject
final class GenerateSampleProject: XCTestCase {

    func testWriteSampleProject() throws {
        guard let out = ProcessInfo.processInfo.environment["ALPHADCP_FIXTURE_OUT"] else {
            throw XCTSkip("Set ALPHADCP_FIXTURE_OUT to write a sample project.")
        }

        let compositionID = UUID()
        let reels = (0..<3).map { _ -> DCPReel in
            var reel = DCPReel(uuid: UUID())
            reel.picture = DCPAssetRef(kind: .picture, editRateNum: 24,
                                       intrinsicDuration: 14_400, duration: 14_400)
            reel.sound = DCPAssetRef(kind: .sound, editRateNum: 24,
                                     intrinsicDuration: 14_400, duration: 14_400)
            return reel
        }

        let composition = DCPComposition(
            uuid: compositionID, standard: .smpte,
            title: "AQuietSea_FTR-1_F_FR-XX_INT_51_2K_20260805_OV",
            contentKind: "feature", reels: reels)

        // Deliberately hostile style values — the exporter's bare "1.5" rather
        // than the settings sheet's "1.50", and a lowercase colour — so the
        // inspector shows whether anything is quietly reformatting them.
        var french = DCPSubtitleSource(
            name: "Français", language: "fr-FR",
            origin: .embedded(entry: "subtitles/placeholder.json"),
            cachedCueCount: 412)
        french.origin = .embedded(entry: DCPProjectArchive.embeddedEntry(for: french.id))
        french.style = DCPSubtitleStyle(raw: [
            "dcp_font_size": "42",
            "dcp_font_effectSize": "1.5",
            "dcp_font_color": "ffabcdef",
        ])

        var dutch = DCPSubtitleSource(
            name: "Nederlands", language: "nl-NL",
            origin: .embedded(entry: "subtitles/placeholder.json"),
            cachedCueCount: 398)
        dutch.origin = .embedded(entry: DCPProjectArchive.embeddedEntry(for: dutch.id))

        var project = DCPProject(
            title: "Une mer calme",
            standard: .smpte,
            compositions: [composition],
            subtitleSources: [french, dutch])
        project.cplMetadata.contentTitleText = composition.title
        project.cplMetadata.annotationText = composition.title
        project.cplMetadata.contentKind = "feature"
        project.naming.filmTitle = "AQuietSea"
        project.naming.language = "FR-XX"

        func track(_ source: DCPSubtitleSource, lines: [String]) -> Track {
            var t = Track(id: source.id, name: source.name,
                          language: LanguageCode(source.language))
            t.subtitles = lines.enumerated().map { i, line in
                Subtitle(startTime: Timecode(h: 0, m: 0, s: i * 3, f: 0, frameRate: .fps24),
                         endTime: Timecode(h: 0, m: 0, s: i * 3 + 2, f: 12, frameRate: .fps24),
                         textBlocks: [TextBlock(plainText: line)])
            }
            return t
        }

        let tracks: [UUID: Track] = [
            french.id: track(french, lines: ["La mer était calme.", "Trop calme."]),
            dutch.id: track(dutch, lines: ["De zee was kalm.", "Te kalm."]),
        ]

        let url = URL(fileURLWithPath: out)
        try? FileManager.default.removeItem(at: url)
        try DCPProjectArchive.write(project: project, embeddedTracks: tracks, to: url)

        // Prove it round-trips before handing it to the UI, so a failure there
        // is unambiguously a UI problem.
        let (back, backTracks) = try DCPProjectArchive.read(from: url)
        XCTAssertEqual(back.compositions.count, 1)
        XCTAssertEqual(back.subtitleSources.count, 2)
        XCTAssertEqual(backTracks.count, 2)
        print("wrote sample project to \(out)")
    }
}
