import XCTest
import AlphaSubCore
import AlphaSubDCPRead
import AlphaDCPKit
@testable import AlphaDCPApp

// MARK: - Which CPL an imported subtitle track belongs to
//
// A package that carries SEVERAL CPLs which are each SINGLE-reel — a feature
// delivered with one CPL per subtitle language — put every parsed track into
// the same undifferentiated pile. `compositionOwning` had two ways to tell
// them apart and both missed:
//
//   * `dcp_resource_id`, which only the EXPORTER ever writes, so an imported
//     track never carries one;
//   * the CPL's declared `<Language>`, which many CPLs simply omit.
//
// With no owner, `SubtitleTimebase.offset` refused every composition-time
// source, so no layers were built: no cues burned on the picture, and the
// timeline's subtitle lane fell back to the flat per-reel band. The reader now
// records the CPL it parsed each track out of, and that is asked first.

@MainActor
final class MultiCPLImportOwnershipTests: XCTestCase {

    /// A single-reel CPL carrying an *imported* subtitle asset — one the
    /// package brought with it, which is what `sourceTrackID == nil` means.
    private func singleReelCPL(title: String) -> DCPComposition {
        var composition = DCPComposition(uuid: UUID(), standard: .smpte, title: title)
        composition.editRateNum = 24
        composition.editRateDen = 1
        var reel = DCPReel(uuid: UUID())
        reel.picture = DCPAssetRef(uuid: UUID(), kind: .picture,
                                   editRateNum: 24, editRateDen: 1,
                                   intrinsicDuration: 240, entryPoint: 0, duration: 240)
        reel.subtitle = DCPAssetRef(uuid: UUID(), kind: .subtitle,
                                    editRateNum: 24, editRateDen: 1,
                                    intrinsicDuration: 240, entryPoint: 0, duration: 240)
        composition.reels = [reel]
        return composition
    }

    /// A track as the reader hands it over: cues, a language, and the stamp
    /// naming the CPL it came out of.
    private func importedTrack(language: String, cpl: DCPComposition?) -> Track {
        var track = Track(id: UUID(), name: "\(language) subtitles",
                          language: LanguageCode(language),
                          subtitles: [Subtitle(
                            startTime: Timecode(totalFrames: 24, frameRate: .fps24),
                            endTime: Timecode(totalFrames: 48, frameRate: .fps24),
                            textBlocks: [TextBlock(plainText: "Bonjour")])])
        if let cpl {
            track.metadata[DCPPackageReader.reelCompositionMetadataKey] = cpl.uuid.uuidString
        }
        return track
    }

    private func store(compositions: [DCPComposition], tracks: [Track]) -> DCPProjectStore {
        let model = AlphaDCPModel()
        var sources: [DCPSubtitleSource] = []
        var byID: [UUID: Track] = [:]
        for track in tracks {
            sources.append(DCPSubtitleSource(
                id: track.id, name: track.name, language: track.language.rawValue,
                origin: .embedded(entry: DCPProjectArchive.embeddedEntry(for: track.id)),
                binding: model.importedBinding(for: track, in: compositions),
                style: DCPSubtitleStyle.extract(from: track),
                cachedCueCount: track.subtitles.count,
                sourceFormat: track.formatOrigin,
                compositionID: model.compositionOwning(track, in: compositions)))
            byID[track.id] = track
        }
        return DCPProjectStore(
            project: DCPProject(title: "P", compositions: compositions, subtitleSources: sources),
            tracks: byID)
    }

    /// The regression: three single-reel CPLs, three imported tracks, no CPL
    /// declaring a language. Each CPL must show its own track and only its own.
    func testEachSingleReelCPLGetsItsOwnImportedTrack() {
        let de = singleReelCPL(title: "FR-DE")
        let en = singleReelCPL(title: "FR-EN")
        let it = singleReelCPL(title: "FR-IT")
        let compositions = [de, en, it]
        let tracks = [importedTrack(language: "de", cpl: de),
                      importedTrack(language: "en", cpl: en),
                      importedTrack(language: "it", cpl: it)]
        let store = store(compositions: compositions, tracks: tracks)

        for composition in compositions {
            let layers = SubtitleTimebase.layers(for: composition, store: store)
            XCTAssertEqual(layers.count, 1,
                           "“\(composition.title)” must draw exactly its own subtitle track — "
                           + "0 means nothing renders, >1 means it shows another version's cues")
            XCTAssertEqual(layers.first?.track?.language.rawValue,
                           composition.title.lowercased().suffix(2).description,
                           "and it must be the version's OWN language")
        }
    }

    /// The symptom, stated directly: the timeline asks for spans, and empty is
    /// what made the lane collapse to one flat band.
    func testSpansAreNotEmptyForASubtitledSingleReelCPL() {
        let de = singleReelCPL(title: "FR-DE")
        let en = singleReelCPL(title: "FR-EN")
        let store = store(compositions: [de, en],
                          tracks: [importedTrack(language: "de", cpl: de),
                                   importedTrack(language: "en", cpl: en)])
        XCTAssertFalse(SubtitleTimebase.spans(for: de, store: store).isEmpty)
        XCTAssertFalse(SubtitleTimebase.spans(for: en, store: store).isEmpty)
    }

    /// A CPL with no subtitle asset stays empty — the fix must not make every
    /// CPL show something.
    func testUnsubtitledCPLStaysEmpty() {
        let de = singleReelCPL(title: "FR-DE")
        var xx = singleReelCPL(title: "FR-XX")
        xx.reels[0].subtitle = nil
        let store = store(compositions: [de, xx], tracks: [importedTrack(language: "de", cpl: de)])
        XCTAssertTrue(SubtitleTimebase.spans(for: xx, store: store).isEmpty)
        XCTAssertFalse(SubtitleTimebase.spans(for: de, store: store).isEmpty)
    }

    /// compositionOwning's contract, directly.
    func testCompositionOwningPrefersTheReaderStamp() {
        let model = AlphaDCPModel()
        let a = singleReelCPL(title: "A")
        let b = singleReelCPL(title: "B")
        let track = importedTrack(language: "de", cpl: b)
        XCTAssertEqual(model.compositionOwning(track, in: [a, b]), b.uuid)
    }

    /// Without a stamp and without CPL languages there is still nothing to go
    /// on — the honest answer is nil, not a guess at the first CPL.
    func testCompositionOwningIsNilWhenNothingIdentifiesTheTrack() {
        let model = AlphaDCPModel()
        let a = singleReelCPL(title: "A")
        let b = singleReelCPL(title: "B")
        let track = importedTrack(language: "de", cpl: nil)
        XCTAssertNil(model.compositionOwning(track, in: [a, b]))
    }

    /// A single-CPL package never needed the stamp and must keep working.
    func testSingleCompositionStillOwnsEverything() {
        let model = AlphaDCPModel()
        let only = singleReelCPL(title: "ONLY")
        let track = importedTrack(language: "de", cpl: nil)
        XCTAssertEqual(model.compositionOwning(track, in: [only]), only.uuid)
    }
}
