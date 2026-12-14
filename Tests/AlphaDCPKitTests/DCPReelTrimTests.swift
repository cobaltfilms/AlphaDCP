import XCTest
import AlphaSubCore
import AlphaSubDCPNaming
import AlphaSubDCPRead
@testable import AlphaDCPKit

/// "Delete before / after the playhead": a DSM's leader cut off so it never
/// reaches the DCP, with markers and subtitles following the picture.
final class DCPReelTrimTests: XCTestCase {

    /// One reel per duration, all windows over ONE picture file and ONE sound
    /// file laid end to end — what a linked master cut into reels looks like.
    private func makeStore(_ durations: [Int]) -> (DCPProjectStore, UUID) {
        let picture = UUID(), sound = UUID()
        let total = durations.reduce(0, +)
        var entry = 0
        let reels = durations.map { d -> DCPReel in
            defer { entry += d }
            return DCPReel(picture: DCPAssetRef(uuid: picture, kind: .picture, editRateNum: 24,
                                                intrinsicDuration: total, entryPoint: entry, duration: d),
                           sound: DCPAssetRef(uuid: sound, kind: .sound, editRateNum: 24,
                                              intrinsicDuration: total, entryPoint: entry, duration: d))
        }
        let comp = DCPComposition(uuid: UUID(), standard: .smpte, title: "T", reels: reels)
        return (DCPProjectStore(project: DCPProject(title: "T", compositions: [comp])), comp.uuid)
    }

    private func cue(_ start: Int64, _ end: Int64) -> Subtitle {
        Subtitle(startTime: Timecode(totalFrames: start, frameRate: .fps24),
                 endTime: Timecode(totalFrames: end, frameRate: .fps24),
                 textBlocks: [TextBlock(segments: [TextSegment(text: "x")])])
    }

    private func addCompositionTimeSource(_ store: DCPProjectStore, _ comp: UUID, cues: [Subtitle]) -> UUID {
        let id = UUID()
        let source = DCPSubtitleSource(id: id, name: "FR", origin: .embedded(entry: DCPProjectArchive.embeddedEntry(for: id)),
                                       compositionID: comp)
        return store.addSource(source, track: Track(id: id, name: "FR", language: LanguageCode("fr"), subtitles: cues))
    }

    // MARK: Reels

    func testTrimStartInsideTheOnlyReelKeepsOneNarrowerWindowOverTheSameFile() throws {
        let (store, comp) = makeStore([1000])
        let report = try XCTUnwrap(store.trimStart(atCompositionOffset: 240, of: comp))
        let reels = store.project.composition(comp)!.reels
        XCTAssertEqual(reels.count, 1)
        XCTAssertEqual(reels[0].picture?.entryPoint, 240)
        XCTAssertEqual(reels[0].picture?.duration, 760)
        XCTAssertEqual(reels[0].sound?.entryPoint, 240, "sound follows the picture")
        XCTAssertEqual(reels[0].sound?.duration, 760)
        XCTAssertEqual(reels[0].picture?.intrinsicDuration, 1000, "the file is unchanged")
        XCTAssertEqual(report.removedFrames, 240)
    }

    func testTrimStartOnABoundaryDropsWholeReels() throws {
        let (store, comp) = makeStore([240, 500, 260])
        _ = try XCTUnwrap(store.trimStart(atCompositionOffset: 240, of: comp))
        let reels = store.project.composition(comp)!.reels
        XCTAssertEqual(reels.map(\.durationEditUnits), [500, 260])
        XCTAssertEqual(reels.first?.picture?.entryPoint, 240)
    }

    func testTrimEndAcrossReels() throws {
        let (store, comp) = makeStore([300, 300, 300])
        let report = try XCTUnwrap(store.trimEnd(atCompositionOffset: 450, of: comp))
        let reels = store.project.composition(comp)!.reels
        XCTAssertEqual(reels.map(\.durationEditUnits), [300, 150])
        XCTAssertEqual(reels[1].picture?.entryPoint, 300)
        XCTAssertEqual(report.removedFrames, 450)
    }

    func testTrimAtEitherEndIsANoOp() {
        let (store, comp) = makeStore([100, 100])
        XCTAssertNil(store.trimStart(atCompositionOffset: 0, of: comp))
        XCTAssertNil(store.trimEnd(atCompositionOffset: 200, of: comp))
        XCTAssertEqual(store.project.composition(comp)!.reels.count, 2)
    }

    // MARK: Markers

    func testMarkersFollowThePictureAndThoseInTheLeaderAreCounted() throws {
        let (store, comp) = makeStore([1000])
        store.addMarker(.ffoc, at: 100, reel: 0, of: comp)      // in the leader
        store.addMarker(.lfoc, at: 900, reel: 0, of: comp)      // in the film
        let report = try XCTUnwrap(store.trimStart(atCompositionOffset: 240, of: comp))
        XCTAssertEqual(report.markersDropped, 1)
        let markers = store.markers(reel: 0, of: comp)
        XCTAssertEqual(markers.map(\.label), [.lfoc])
        XCTAssertEqual(markers.first?.offsetEditUnits, 660)
    }

    func testAMarkerLandsOnTheReelThatNowHoldsItsFrame() throws {
        let (store, comp) = makeStore([300, 300])
        store.addMarker(.ffec, at: 50, reel: 1, of: comp)       // absolute 350
        _ = try XCTUnwrap(store.trimStart(atCompositionOffset: 100, of: comp))
        // Reels are now [200, 300]; absolute 350 → 250 → reel 1, offset 50.
        XCTAssertEqual(store.markers(reel: 1, of: comp).first?.offsetEditUnits, 50)
        XCTAssertTrue(store.markers(reel: 0, of: comp).isEmpty)
    }

    // MARK: Subtitles

    func testCompositionTimeSubtitlesMoveEarlierWithThePicture() throws {
        let (store, comp) = makeStore([1000])
        // 24 fps, composition edit rate 24: frame N of the composition = cue frame N.
        let id = addCompositionTimeSource(store, comp, cues: [cue(100, 200),   // in the leader → gone
                                                              cue(230, 260),   // straddles → clipped
                                                              cue(500, 548)])  // in the film → shifted
        let report = try XCTUnwrap(store.trimStart(atCompositionOffset: 240, of: comp))
        let cues = try XCTUnwrap(store.track(for: id)).subtitles
        XCTAssertEqual(cues.map(\.startTime.totalFrames), [0, 260])
        XCTAssertEqual(cues.map(\.endTime.totalFrames), [20, 308])
        XCTAssertEqual(report.cuesDropped, 1)
        XCTAssertEqual(report.subtitleTracksShifted, 1)
        XCTAssertEqual(store.project.subtitleSource(id)?.cachedCueCount, 2)
    }

    func testTrimEndDropsCuesPastTheNewEndWithoutShifting() throws {
        let (store, comp) = makeStore([1000])
        let id = addCompositionTimeSource(store, comp, cues: [cue(100, 200), cue(900, 960)])
        let report = try XCTUnwrap(store.trimEnd(atCompositionOffset: 800, of: comp))
        XCTAssertEqual(store.track(for: id)?.subtitles.map(\.startTime.totalFrames), [100])
        XCTAssertEqual(report.subtitleTracksShifted, 0)
        XCTAssertEqual(report.cuesDropped, 1)
    }

    func testReelLocalSubtitlesOnTheCutReelLoseTheLeaderToo() throws {
        let (store, comp) = makeStore([1000, 500])
        let id = UUID()
        let source = DCPSubtitleSource(id: id, name: "FR", origin: .embedded(entry: DCPProjectArchive.embeddedEntry(for: id)),
                                       binding: .reelLocal(compositionID: comp, reelIndex: 1))
        store.addSource(source, track: Track(id: id, name: "FR", language: LanguageCode("fr"),
                                             subtitles: [cue(48, 96)]))
        _ = try XCTUnwrap(store.trimStart(atCompositionOffset: 1100, of: comp))
        // Reel 1 lost its first 100 frames and is now reel 0.
        XCTAssertEqual(store.project.subtitleSource(id)?.binding, .reelLocal(compositionID: comp, reelIndex: 0))
        XCTAssertEqual(store.track(for: id)?.subtitles.count, 0, "the cue was in the deleted part")
    }

    func testUndoRestoresReelsAndCues() throws {
        let (store, comp) = makeStore([1000])
        let id = addCompositionTimeSource(store, comp, cues: [cue(500, 548)])
        store.snapshotForUndo()
        _ = try XCTUnwrap(store.trimStart(atCompositionOffset: 240, of: comp))
        XCTAssertTrue(store.undo())
        XCTAssertEqual(store.project.composition(comp)!.reels.first?.durationEditUnits, 1000)
        XCTAssertEqual(store.track(for: id)?.subtitles.first?.startTime.totalFrames, 500)
    }
}
