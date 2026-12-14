import XCTest
import AlphaSubCore
import AlphaSubDCPNaming
import AlphaSubDCPRead
@testable import AlphaDCPKit

// MARK: - Cue time → composition time
//
// A DCP subtitle asset is normally reel-local: ST 428-7 makes every reel's
// StartTime zero, so reel 2's cues restart from 00:00:00:00. Turning one of
// those into a player position means adding the reel's own start back.
//
// `SubtitleTimebase` exists so the overlay and the timeline agree on that
// arithmetic. A third consumer appeared and did not use it — the Subtitle
// Inspector took the raw cues and seeked straight to them, so clicking a
// reel-2 cue reading 00:00:46:00 put the playhead at 00:00:46:00 of the
// composition instead of 00:00:56:00. Ten seconds early, one whole reel, with
// a picture that had nothing to do with the selected line.
//
// These tests pin the exposed offset so any future consumer has one answer to
// reach for.

final class SubtitleTimebaseOffsetTests: XCTestCase {

    /// Reel 1 = 10 s, reel 2 = 20 min — the package this was found on.
    ///
    /// Every reel carries a subtitle asset with no `sourceTrackID`, which is
    /// what an imported package looks like: the reader leaves that field nil so
    /// the export planner ships the package's own asset rather than
    /// regenerating it. `SubtitleTimebase.isVisible` reads exactly that shape
    /// to tell a still-present imported subtitle from one the operator has
    /// cleared out of its reel.
    private func composition(rate: Double = 24) -> DCPComposition {
        func reel(_ frames: Int) -> DCPReel {
            DCPReel(picture: DCPAssetRef(uuid: UUID(), kind: .picture,
                                         editRateNum: Int(rate),
                                         intrinsicDuration: frames, duration: frames),
                    subtitle: DCPAssetRef(uuid: UUID(), kind: .subtitle,
                                          editRateNum: Int(rate),
                                          intrinsicDuration: frames, duration: frames))
        }
        // The composition carries its own edit rate — it is not derived from
        // the reels — and that is the rate the offset must be measured in.
        return DCPComposition(uuid: UUID(), standard: .smpte, title: "OV",
                              editRateNum: Int(rate),
                              reels: [reel(240), reel(29773)])
    }

    private func store(_ composition: DCPComposition,
                       binding: DCPSubtitleSource.Binding,
                       id: UUID = UUID()) -> (DCPProjectStore, UUID) {
        let source = DCPSubtitleSource(id: id, name: "R2", language: "fr",
                                       origin: .embedded(entry: "s.json"),
                                       binding: binding,
                                       compositionID: composition.uuid)
        var track = Track(id: id, name: "R2", language: LanguageCode("fr"))
        track.frameRate = .fps24
        track.subtitles = [Subtitle(startTime: Timecode(totalFrames: 1104, frameRate: .fps24),
                                    endTime: Timecode(totalFrames: 1304, frameRate: .fps24),
                                    textBlocks: [TextBlock(plainText: "Une ville au bord de la mer")])]
        let s = DCPProjectStore(project: DCPProject(title: "P",
                                                    compositions: [composition],
                                                    subtitleSources: [source]),
                                tracks: [id: track])
        return (s, id)
    }

    // MARK: The reported defect

    /// Reel 2 starts ten seconds in, so its cues sit ten seconds later than
    /// they read.
    func testAReelTwoCueIsOffsetByReelOne() {
        let comp = composition()
        let (s, id) = store(comp, binding: .reelLocal(compositionID: comp.uuid, reelIndex: 1))

        XCTAssertEqual(SubtitleTimebase.offset(forSourceID: id, in: comp, store: s),
                       10.0, accuracy: 0.0001)

        // 00:00:46:00 reel-local → 00:00:56:00 composition. This is the exact
        // pair from the screenshots that started this.
        let cue = try! XCTUnwrap(s.track(for: id)?.subtitles.first)
        XCTAssertEqual(cue.startTime.seconds
                        + SubtitleTimebase.offset(forSourceID: id, in: comp, store: s),
                       56.0, accuracy: 0.0001)
    }

    func testAReelOneCueIsNotOffset() {
        let comp = composition()
        let (s, id) = store(comp, binding: .reelLocal(compositionID: comp.uuid, reelIndex: 0))
        XCTAssertEqual(SubtitleTimebase.offset(forSourceID: id, in: comp, store: s), 0)
    }

    /// A composition-time asset is already flat and must not be shifted — the
    /// reader rebases single-reel packages, and double-offsetting them would
    /// break the case that currently works.
    func testACompositionTimeSourceIsNotOffset() {
        let comp = composition()
        let (s, id) = store(comp, binding: .compositionTime)
        XCTAssertEqual(SubtitleTimebase.offset(forSourceID: id, in: comp, store: s), 0)
    }

    // MARK: Frame rate

    /// The offset is frames ÷ edit rate, and the rate comes off the
    /// COMPOSITION, which stores its own rather than deriving it from the
    /// reels. At 25 fps the same 240-frame reel is 9.6 s, not 10 — that is
    /// what keeps a PAL package honest.
    func testTheOffsetFollowsTheCompositionEditRate() {
        let comp = composition(rate: 25)
        let (s, id) = store(comp, binding: .reelLocal(compositionID: comp.uuid, reelIndex: 1))
        XCTAssertEqual(SubtitleTimebase.offset(forSourceID: id, in: comp, store: s),
                       9.6, accuracy: 0.0001)
    }

    // MARK: Belonging

    /// A source bound to another CPL contributes nothing here, so a
    /// three-version package does not show one version's cues under another's.
    func testASourceFromAnotherCompositionHasNoOffset() {
        let comp = composition()
        let other = composition()
        let (s, id) = store(comp, binding: .reelLocal(compositionID: other.uuid, reelIndex: 1))

        XCTAssertNil(SubtitleTimebase.offset(
            for: s.project.subtitleSources[0], in: comp, store: s))
        XCTAssertEqual(SubtitleTimebase.offset(forSourceID: id, in: comp, store: s), 0,
                       "the id convenience falls back to no shift rather than guessing")
    }

    /// A reel index past the end of the composition — a reel deleted after the
    /// import — must not crash or invent an offset.
    func testAnOutOfRangeReelIndexHasNoOffset() {
        let comp = composition()
        let (s, _) = store(comp, binding: .reelLocal(compositionID: comp.uuid, reelIndex: 7))
        XCTAssertNil(SubtitleTimebase.offset(
            for: s.project.subtitleSources[0], in: comp, store: s))
    }

    // MARK: Agreement with the drawing path

    /// The overlay and the timeline go through `layers`. Whatever the
    /// inspector seeks to has to be the same number, or clicking a cue lands
    /// somewhere the bar for that cue is not.
    func testTheExposedOffsetMatchesTheOneLayersUses() {
        let comp = composition()
        let (s, id) = store(comp, binding: .reelLocal(compositionID: comp.uuid, reelIndex: 1))

        let layer = SubtitleTimebase.layers(for: comp, store: s).first { $0.id == id }
        XCTAssertEqual(try XCTUnwrap(layer).timeOffset,
                       SubtitleTimebase.offset(forSourceID: id, in: comp, store: s),
                       accuracy: 0.0001)
    }
}

// MARK: - Clearing a reel's subtitle
//
// Reported: clearing a subtitle in the reel editor left it on the timeline and
// over the picture, and assigning another language then showed both at once,
// superposed. The asset went away; the parsed cues kept drawing.

final class SubtitleVisibilityTests: XCTestCase {

    private func reel(subtitle: DCPAssetRef?) -> DCPReel {
        DCPReel(picture: DCPAssetRef(uuid: UUID(), kind: .picture, editRateNum: 24,
                                     intrinsicDuration: 240, duration: 240),
                subtitle: subtitle)
    }

    private func importedSubtitleAsset() -> DCPAssetRef {
        // sourceTrackID nil is what marks it as the package's own asset.
        DCPAssetRef(uuid: UUID(), kind: .subtitle, editRateNum: 24,
                    intrinsicDuration: 240, duration: 240)
    }

    private func composition(_ reels: [DCPReel]) -> DCPComposition {
        DCPComposition(uuid: UUID(), standard: .smpte, title: "OV",
                       editRateNum: 24, reels: reels)
    }

    private func source(_ binding: DCPSubtitleSource.Binding,
                        composition: DCPComposition) -> DCPSubtitleSource {
        DCPSubtitleSource(name: "EN", language: "en",
                          origin: .embedded(entry: "s.json"),
                          binding: binding,
                          compositionID: composition.uuid)
    }

    func testAnImportedSubtitleDrawsWhileItsReelStillHasIt() {
        let comp = composition([reel(subtitle: importedSubtitleAsset())])
        let src = source(.compositionTime, composition: comp)
        XCTAssertTrue(SubtitleTimebase.isVisible(src, in: comp))

        let reelLocal = source(.reelLocal(compositionID: comp.uuid, reelIndex: 0),
                               composition: comp)
        XCTAssertTrue(SubtitleTimebase.isVisible(reelLocal, in: comp))
    }

    /// The reported defect: the slot is empty, so nothing should draw.
    func testClearingTheReelsSubtitleStopsItDrawing() {
        let comp = composition([reel(subtitle: nil)])
        XCTAssertFalse(SubtitleTimebase.isVisible(source(.compositionTime, composition: comp),
                                                  in: comp))
        XCTAssertFalse(SubtitleTimebase.isVisible(
            source(.reelLocal(compositionID: comp.uuid, reelIndex: 0), composition: comp),
            in: comp))
    }

    /// The second face of it: putting another language in the slot must not
    /// leave the old one underneath.
    func testReplacingTheSubtitleDoesNotLeaveBothSuperposed() {
        let replacement = UUID()
        var asset = importedSubtitleAsset()
        asset.sourceTrackID = replacement          // the operator's own track
        let comp = composition([reel(subtitle: asset)])

        let old = source(.compositionTime, composition: comp)
        XCTAssertFalse(SubtitleTimebase.isVisible(old, in: comp),
                       "the imported cues must yield to the assigned track")

        let oldReelLocal = source(.reelLocal(compositionID: comp.uuid, reelIndex: 0),
                                  composition: comp)
        XCTAssertFalse(SubtitleTimebase.isVisible(oldReelLocal, in: comp))

        // And the replacement itself draws, by being named.
        let new = DCPSubtitleSource(id: replacement, name: "FR", language: "fr",
                                    origin: .embedded(entry: "fr.json"),
                                    binding: .compositionTime)
        XCTAssertTrue(SubtitleTimebase.isVisible(new, in: comp))
    }

    /// Clearing ONE reel of a multi-reel package must not blank the others.
    func testClearingOneReelLeavesTheOtherReelsAlone() {
        let comp = composition([reel(subtitle: nil),
                                reel(subtitle: importedSubtitleAsset())])
        XCTAssertFalse(SubtitleTimebase.isVisible(
            source(.reelLocal(compositionID: comp.uuid, reelIndex: 0), composition: comp),
            in: comp), "reel 1 was cleared")
        XCTAssertTrue(SubtitleTimebase.isVisible(
            source(.reelLocal(compositionID: comp.uuid, reelIndex: 1), composition: comp),
            in: comp), "reel 2 still carries its subtitle")
    }
}
