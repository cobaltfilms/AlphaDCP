import XCTest
import AlphaSubCore
import AlphaSubDCPNaming
import AlphaSubDCPRead
@testable import AlphaDCPKit

/// Migration runs once per legacy project and is unattended, so its failures
/// are silent by nature: a dropped reel binding does not crash, it just exports
/// a reel with no subtitles. These tests pin the two properties that prevent
/// that — identity preservation, and degrading loudly rather than pointing a
/// binding at nothing.
final class DCPProjectMigratorTests: XCTestCase {

    // MARK: Fixtures

    private func reel(duration: Int = 1000, subtitleFrom trackID: UUID? = nil) -> DCPReel {
        var r = DCPReel(uuid: UUID())
        r.picture = DCPAssetRef(kind: .picture, editRateNum: 24,
                                intrinsicDuration: duration, duration: duration)
        if let trackID {
            r.subtitle = .projectSubtitle(trackID: trackID, editRateNum: 24, duration: duration)
        }
        return r
    }

    private func composition(reels: [DCPReel],
                             standard: DCPStandard = .smpte,
                             title: String = "MyFilm") -> DCPComposition {
        DCPComposition(uuid: UUID(), standard: standard, title: title, reels: reels)
    }

    private func document(compositions: [DCPComposition],
                          tracks: [Track],
                          useSingularKey: Bool = false) -> SubtitleDocument {
        let encoder = JSONEncoder()
        var feature: [String: Data] = [:]
        if useSingularKey, let first = compositions.first {
            feature[DCPProjectMigrator.LegacyFeatureKey.composition] = try! encoder.encode(first)
        } else {
            feature[DCPProjectMigrator.LegacyFeatureKey.compositionSet] = try! encoder.encode(compositions)
        }
        return SubtitleDocument(tracks: tracks, featureMetadata: feature)
    }

    private func track(_ name: String,
                       id: UUID = UUID(),
                       metadata: [String: String] = [:]) -> Track {
        Track(id: id, name: name, language: "fr", metadata: metadata)
    }

    // MARK: Detection

    func testDetectsCompositionSet() {
        let doc = document(compositions: [composition(reels: [reel()])], tracks: [])
        XCTAssertTrue(DCPProjectMigrator.containsDCPState(doc))
    }

    /// Single-composition projects used the singular key.
    func testDetectsSingularCompositionKey() {
        let doc = document(compositions: [composition(reels: [reel()])],
                           tracks: [], useSingularKey: true)
        XCTAssertTrue(DCPProjectMigrator.containsDCPState(doc))
        XCTAssertEqual(DCPProjectMigrator.compositions(in: doc).count, 1)
    }

    func testPlainProjectHasNoDCPState() {
        XCTAssertFalse(DCPProjectMigrator.containsDCPState(SubtitleDocument(tracks: [track("EN")])))
    }

    func testGarbageFeatureMetadataIsToleratedNotCrashed() {
        let doc = SubtitleDocument(
            tracks: [],
            featureMetadata: [DCPProjectMigrator.LegacyFeatureKey.compositionSet:
                                Data("not json".utf8)])
        XCTAssertFalse(DCPProjectMigrator.containsDCPState(doc))
    }

    // MARK: Identity — the property that keeps composition JSON valid

    /// `DCPAssetRef.sourceTrackID` already points at `Track.id`. If migration
    /// minted new ids, every authored reel would quietly lose its subtitle.
    func testSourceIDsAreSeededFromTrackIDsSoAssetRefsStillResolve() {
        let trackID = UUID()
        let comp = composition(reels: [reel(subtitleFrom: trackID)])
        let doc = document(compositions: [comp], tracks: [track("FR", id: trackID)])

        let result = DCPProjectMigrator.migrate(doc, title: "MyFilm")

        XCTAssertEqual(result.project.subtitleSources.map(\.id), [trackID])
        let ref = result.project.compositions[0].reels[0].subtitle?.sourceTrackID
        XCTAssertEqual(ref, trackID)
        XCTAssertNotNil(result.project.subtitleSource(ref!),
                        "the migrated asset reference must resolve to a source")
        XCTAssertTrue(result.warnings.isEmpty, "clean project should migrate without warnings")
    }

    func testDanglingAssetReferenceIsReportedNotSilentlyDropped() {
        let comp = composition(reels: [reel(subtitleFrom: UUID())])   // no matching track
        let doc = document(compositions: [comp], tracks: [track("FR")])

        let result = DCPProjectMigrator.migrate(doc, title: "MyFilm")

        XCTAssertTrue(result.warnings.contains { $0.contains("will export without subtitles") },
                      "got \(result.warnings)")
    }

    // MARK: Binding recovery

    func testReelLocalBindingIsRecovered() {
        let trackID = UUID()
        let comp = composition(reels: [reel(), reel()])
        let doc = document(compositions: [comp], tracks: [
            track("FR", id: trackID, metadata: [
                "dcp_reel_local": "1",
                "dcp_reel_index": "1",
                "dcp_reel_cpl": comp.uuid.uuidString,
            ])
        ])

        let result = DCPProjectMigrator.migrate(doc, title: "MyFilm")
        XCTAssertEqual(result.project.subtitleSources[0].binding,
                       .reelLocal(compositionID: comp.uuid, reelIndex: 1))
    }

    /// Single-composition projects often omitted the CPL id — it was unambiguous.
    func testMissingCPLIDIsInferredWhenThereIsOnlyOneComposition() {
        let comp = composition(reels: [reel(), reel()])
        let doc = document(compositions: [comp], tracks: [
            track("FR", metadata: ["dcp_reel_local": "1", "dcp_reel_index": "0"])
        ])

        let result = DCPProjectMigrator.migrate(doc, title: "MyFilm")
        XCTAssertEqual(result.project.subtitleSources[0].binding,
                       .reelLocal(compositionID: comp.uuid, reelIndex: 0))
        XCTAssertTrue(result.warnings.isEmpty)
    }

    func testMissingCPLIDIsAmbiguousWithSeveralCompositions() {
        let a = composition(reels: [reel()]), b = composition(reels: [reel()])
        let doc = document(compositions: [a, b], tracks: [
            track("FR", metadata: ["dcp_reel_local": "1", "dcp_reel_index": "0"])
        ])

        let result = DCPProjectMigrator.migrate(doc, title: "MyFilm")
        XCTAssertEqual(result.project.subtitleSources[0].binding, .compositionTime)
        XCTAssertTrue(result.warnings.contains { $0.contains("did not say which CPL") })
    }

    /// Each of these is a partially-written binding. All must degrade to
    /// composition time *with a warning* — never to a binding pointing nowhere.
    func testMalformedBindingsDegradeLoudly() {
        let comp = composition(reels: [reel()])
        let cases: [(String, [String: String])] = [
            ("no index",        ["dcp_reel_local": "1"]),
            ("unparseable index", ["dcp_reel_local": "1", "dcp_reel_index": "x",
                                   "dcp_reel_cpl": comp.uuid.uuidString]),
            ("bad cpl id",      ["dcp_reel_local": "1", "dcp_reel_index": "0",
                                 "dcp_reel_cpl": "not-a-uuid"]),
            ("unknown cpl",     ["dcp_reel_local": "1", "dcp_reel_index": "0",
                                 "dcp_reel_cpl": UUID().uuidString]),
            ("reel out of range", ["dcp_reel_local": "1", "dcp_reel_index": "9",
                                   "dcp_reel_cpl": comp.uuid.uuidString]),
        ]
        for (label, metadata) in cases {
            let doc = document(compositions: [comp], tracks: [track("FR", metadata: metadata)])
            let result = DCPProjectMigrator.migrate(doc, title: "MyFilm")
            XCTAssertEqual(result.project.subtitleSources[0].binding, .compositionTime,
                           "\(label) should degrade to composition time")
            XCTAssertFalse(result.warnings.isEmpty, "\(label) should warn")
        }
    }

    func testTrackWithoutReelFlagIsCompositionRelative() {
        let doc = document(compositions: [composition(reels: [reel()])],
                           tracks: [track("FR")])
        XCTAssertEqual(DCPProjectMigrator.migrate(doc, title: "x")
            .project.subtitleSources[0].binding, .compositionTime)
    }

    // MARK: Metadata hand-off

    /// The binding keys are consumed into `Binding`; leaving them on the track
    /// would give two sources of truth that can disagree.
    func testLegacyBindingKeysAreStrippedFromTheMigratedTrack() {
        let comp = composition(reels: [reel()])
        let trackID = UUID()
        let doc = document(compositions: [comp], tracks: [
            track("FR", id: trackID, metadata: [
                "dcp_reel_local": "1", "dcp_reel_index": "0",
                "dcp_reel_cpl": comp.uuid.uuidString,
                "dcp_font_size": "42",
            ])
        ])

        let result = DCPProjectMigrator.migrate(doc, title: "MyFilm")
        let migrated = result.tracks[trackID]!
        for key in DCPProjectMigrator.LegacyKey.all {
            XCTAssertNil(migrated.metadata[key], "\(key) should be consumed into Binding")
        }
        XCTAssertEqual(migrated.metadata["dcp_font_size"], "42", "style keys stay for the exporter")
    }

    /// Appearance moves into the typed style — byte-for-byte.
    func testStyleIsLiftedVerbatim() {
        let doc = document(compositions: [composition(reels: [reel()])], tracks: [
            track("FR", metadata: ["dcp_font_effectSize": "1.5", "dcp_font_color": "ffabcdef"])
        ])
        let style = DCPProjectMigrator.migrate(doc, title: "x").project.subtitleSources[0].style
        XCTAssertEqual(style["dcp_font_effectSize"], "1.5", "must not be reformatted to 1.50")
        XCTAssertEqual(style["dcp_font_color"], "ffabcdef", "must not be uppercased")
    }

    func testCueCountIsCachedForTheReelEditor() {
        var t = track("FR")
        t.subtitles = (0..<7).map { i in
            Subtitle(startTime: Timecode(h: 0, m: 0, s: i, f: 0, frameRate: .fps24),
                     endTime: Timecode(h: 0, m: 0, s: i + 1, f: 0, frameRate: .fps24),
                     textBlocks: [TextBlock(plainText: "line")])
        }
        let doc = document(compositions: [composition(reels: [reel()])], tracks: [t])
        XCTAssertEqual(DCPProjectMigrator.migrate(doc, title: "x")
            .project.subtitleSources[0].cachedCueCount, 7)
    }

    // MARK: Package-level fields

    func testStandardIsTakenFromTheFirstComposition() {
        let doc = document(compositions: [composition(reels: [reel()], standard: .interop)],
                           tracks: [])
        XCTAssertEqual(DCPProjectMigrator.migrate(doc, title: "x").project.standard, .interop)
    }

    /// The standard is one-per-package, so disagreement must be surfaced rather
    /// than silently resolved.
    func testMixedStandardsWarn() {
        let doc = document(compositions: [
            composition(reels: [reel()], standard: .smpte),
            composition(reels: [reel()], standard: .interop),
        ], tracks: [])
        let result = DCPProjectMigrator.migrate(doc, title: "x")
        XCTAssertEqual(result.project.standard, .smpte)
        XCTAssertTrue(result.warnings.contains { $0.contains("disagreed on the DCP standard") })
    }

    func testCPLMetadataIsSeededFromTheComposition() {
        let doc = document(compositions: [composition(reels: [reel()], title: "MyFilm")],
                           tracks: [])
        let meta = DCPProjectMigrator.migrate(doc, title: "proj").project.cplMetadata
        XCTAssertEqual(meta.contentTitleText, "MyFilm")
        XCTAssertEqual(meta.annotationText, "MyFilm", "RDD 52 §8.1 wants these to match")
        XCTAssertEqual(meta.contentKind, "feature")
    }

    // MARK: The source document is never touched

    func testMigrationDoesNotMutateTheSourceDocument() {
        let comp = composition(reels: [reel()])
        let original = document(compositions: [comp], tracks: [
            track("FR", metadata: ["dcp_reel_local": "1", "dcp_reel_index": "0"])
        ])

        // `.sortedKeys` is load-bearing, not tidiness. A bare JSONEncoder emits
        // dictionary keys in Dictionary iteration order, which is not stable
        // across two separate encode calls — so an unsorted comparison fails
        // intermittently with "800 bytes is not equal to 800 bytes", depending
        // on what ran before it. It is also what ProjectArchive uses for real
        // saves, so this compares the bytes that would actually be written.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let before = try! encoder.encode(original)

        _ = DCPProjectMigrator.migrate(original, title: "MyFilm")

        XCTAssertEqual(try! encoder.encode(original), before,
                       "the .alphasub must stay openable in 1.5.x and AlphaSub 1.6")
    }

    func testEmptyProjectMigratesWithAWarningRatherThanFailing() {
        let result = DCPProjectMigrator.migrate(SubtitleDocument(), title: "x")
        XCTAssertTrue(result.project.compositions.isEmpty)
        XCTAssertTrue(result.warnings.contains { $0.contains("No DCP composition data") })
    }
}
