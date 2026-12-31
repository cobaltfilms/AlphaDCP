import XCTest
import AlphaSubCore
import AlphaSubDCPNaming
import AlphaSubDCPRead
@testable import AlphaDCPKit

/// A piece of film taken out: cut with ⌘B, the reel selected, ⌫. What
/// played after it plays earlier by its length, and the markers and the
/// subtitles go with the picture — as they do in a trim.
final class DCPReelDeleteTests: XCTestCase {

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

    private func cue(_ start: Int64, _ end: Int64, fps: FrameRate = .fps24) -> Subtitle {
        Subtitle(startTime: Timecode(totalFrames: start, frameRate: fps),
                 endTime: Timecode(totalFrames: end, frameRate: fps),
                 textBlocks: [TextBlock(segments: [TextSegment(text: "x")])])
    }

    private func addCompositionTimeSource(_ store: DCPProjectStore, _ comp: UUID, cues: [Subtitle]) -> UUID {
        let id = UUID()
        let source = DCPSubtitleSource(id: id, name: "FR", origin: .embedded(entry: DCPProjectArchive.embeddedEntry(for: id)),
                                       compositionID: comp)
        return store.addSource(source, track: Track(id: id, name: "FR", language: LanguageCode("fr"), subtitles: cues))
    }

    private func reels(_ store: DCPProjectStore, _ comp: UUID) -> [DCPReel] {
        store.project.composition(comp)?.reels ?? []
    }

    // MARK: Reels

    /// The leader: cut at frame 240, the first piece deleted. The film is one
    /// window over the same files, starting where the leader ended.
    func testCuttingOffTheLeaderAndDeletingItLeavesTheFilmFromItsFirstFrame() throws {
        let (store, comp) = makeStore([1000])
        XCTAssertNil(store.cutReel(atCompositionOffset: 240, of: comp))
        let report = try XCTUnwrap(store.deleteReels([0], of: comp))
        XCTAssertEqual(report.removedFrames, 240)
        XCTAssertEqual(reels(store, comp).map(\.durationEditUnits), [760])
        XCTAssertEqual(reels(store, comp).first?.picture?.entryPoint, 240)
        XCTAssertEqual(reels(store, comp).first?.sound?.entryPoint, 240)
    }

    func testAPieceInTheMiddleIsTakenOutAndWhatFollowsClosesUp() throws {
        let (store, comp) = makeStore([300, 200, 500])
        let report = try XCTUnwrap(store.deleteReels([1], of: comp))
        XCTAssertEqual(report.removedFrames, 200)
        XCTAssertEqual(reels(store, comp).map(\.durationEditUnits), [300, 500])
        XCTAssertEqual(reels(store, comp).map { $0.picture?.entryPoint }, [0, 500])
    }

    func testSeveralReelsGoInOneEdit() throws {
        let (store, comp) = makeStore([100, 200, 300, 400])
        let report = try XCTUnwrap(store.deleteReels([2, 0], of: comp))
        XCTAssertEqual(report.removedFrames, 400)
        XCTAssertEqual(reels(store, comp).map(\.durationEditUnits), [200, 400])
    }

    func testANumberThatIsNoReelDeletesNothing() {
        let (store, comp) = makeStore([100, 200])
        XCTAssertNil(store.deleteReels([5], of: comp))
        XCTAssertNil(store.deleteReels([], of: comp))
        XCTAssertNil(store.deleteReels([0], of: UUID()))
        XCTAssertEqual(reels(store, comp).count, 2)
    }

    // MARK: Markers

    func testMarkersOnADeletedReelGoWithItAndTheOthersFollowTheirReel() throws {
        let (store, comp) = makeStore([300, 200, 500])
        _ = store.addMarker(.ffoc, at: 10, reel: 1, of: comp)
        _ = store.addMarker(.ffec, at: 20, reel: 2, of: comp)
        let report = try XCTUnwrap(store.deleteReels([1], of: comp))
        XCTAssertEqual(report.markersDropped, 1)
        XCTAssertEqual(store.project.markers.map(\.reelIndex), [1], "the marker of reel 2 is on reel 1 now")
        XCTAssertEqual(store.project.markers.first?.markers.map(\.offsetEditUnits), [20])
    }

    // MARK: Subtitles

    /// The defect this closes: the leader went, the picture moved 240 frames
    /// earlier, and the subtitles stayed where they were.
    func testCompositionTimeSubtitlesMoveEarlierWhenTheLeaderIsDeleted() throws {
        let (store, comp) = makeStore([240, 760])
        let id = addCompositionTimeSource(store, comp, cues: [cue(100, 200),   // in the leader → gone
                                                              cue(230, 260),   // runs out of it → clipped
                                                              cue(500, 548)])  // in the film → earlier
        let report = try XCTUnwrap(store.deleteReels([0], of: comp))
        let cues = try XCTUnwrap(store.track(for: id)).subtitles
        XCTAssertEqual(cues.map(\.startTime.totalFrames), [0, 260])
        XCTAssertEqual(cues.map(\.endTime.totalFrames), [20, 308])
        XCTAssertEqual(report.cuesDropped, 1)
        XCTAssertEqual(report.subtitleTracksShifted, 1)
        XCTAssertEqual(store.project.subtitleSource(id)?.cachedCueCount, 2)
    }

    /// Cut then delete is the same edit as "delete before the playhead".
    func testCutThenDeleteGivesWhatATrimGives() throws {
        let cues = [cue(100, 200), cue(230, 260), cue(500, 548), cue(990, 1000)]
        let (trimmed, a) = makeStore([1000])
        let trimmedID = addCompositionTimeSource(trimmed, a, cues: cues)
        _ = try XCTUnwrap(trimmed.trimStart(atCompositionOffset: 240, of: a))

        let (deleted, b) = makeStore([1000])
        let deletedID = addCompositionTimeSource(deleted, b, cues: cues)
        XCTAssertNil(deleted.cutReel(atCompositionOffset: 240, of: b))
        _ = try XCTUnwrap(deleted.deleteReels([0], of: b))

        XCTAssertEqual(deleted.track(for: deletedID)?.subtitles.map(\.startTime.totalFrames),
                       trimmed.track(for: trimmedID)?.subtitles.map(\.startTime.totalFrames))
        XCTAssertEqual(deleted.track(for: deletedID)?.subtitles.map(\.endTime.totalFrames),
                       trimmed.track(for: trimmedID)?.subtitles.map(\.endTime.totalFrames))
        XCTAssertEqual(reels(deleted, b).map { $0.picture?.entryPoint }, reels(trimmed, a).map { $0.picture?.entryPoint })
        XCTAssertEqual(reels(deleted, b).map(\.durationEditUnits), reels(trimmed, a).map(\.durationEditUnits))
    }

    func testAPieceInTheMiddleMovesOnlyTheCuesAfterIt() throws {
        let (store, comp) = makeStore([300, 200, 500])
        let id = addCompositionTimeSource(store, comp, cues: [cue(10, 50),     // before → as it was
                                                              cue(280, 320),   // runs into it → clipped at the join
                                                              cue(350, 400),   // inside → gone
                                                              cue(480, 520),   // runs out of it → starts at the join
                                                              cue(600, 648)])  // after → 200 earlier
        let report = try XCTUnwrap(store.deleteReels([1], of: comp))
        let cues = try XCTUnwrap(store.track(for: id)).subtitles
        XCTAssertEqual(cues.map(\.startTime.totalFrames), [10, 280, 300, 400])
        XCTAssertEqual(cues.map(\.endTime.totalFrames), [50, 300, 320, 448])
        XCTAssertEqual(report.cuesDropped, 1)
        XCTAssertEqual(report.subtitleTracksShifted, 1)
    }

    /// Reels that stay side by side are one window: a cue running over
    /// their boundary is not cut in two there.
    func testACueOverTheBoundaryOfTwoReelsThatStayIsLeftWhole() throws {
        let (store, comp) = makeStore([100, 300, 200])
        let id = addCompositionTimeSource(store, comp, cues: [cue(380, 420)])
        _ = try XCTUnwrap(store.deleteReels([0], of: comp))
        let cues = try XCTUnwrap(store.track(for: id)).subtitles
        XCTAssertEqual(cues.map(\.startTime.totalFrames), [280])
        XCTAssertEqual(cues.map(\.endTime.totalFrames), [320])
    }

    func testDeletingTheLastReelMovesNothingEarlier() throws {
        let (store, comp) = makeStore([800, 200])
        let id = addCompositionTimeSource(store, comp, cues: [cue(100, 200), cue(900, 960)])
        let report = try XCTUnwrap(store.deleteReels([1], of: comp))
        XCTAssertEqual(store.track(for: id)?.subtitles.map(\.startTime.totalFrames), [100])
        XCTAssertEqual(report.subtitleTracksShifted, 0)
        XCTAssertEqual(report.cuesDropped, 1)
    }

    /// Cues at 25 fps in a 24 fps composition: the deleted length is counted
    /// in the cue's own frames.
    func testCuesAtAnotherRateThanTheComposition() throws {
        let (store, comp) = makeStore([240, 760])        // 10 s of leader
        let id = addCompositionTimeSource(store, comp, cues: [cue(500, 550, fps: .fps25)])   // 20 s → 22 s
        _ = try XCTUnwrap(store.deleteReels([0], of: comp))
        let cues = try XCTUnwrap(store.track(for: id)).subtitles
        XCTAssertEqual(cues.map(\.startTime.totalFrames), [250])
        XCTAssertEqual(cues.map(\.endTime.totalFrames), [300])
    }

    /// A track bound to the deleted reel used to keep its cues and play them
    /// from the composition's first frame.
    func testATrackBoundToADeletedReelLosesItsCues() throws {
        let (store, comp) = makeStore([240, 760])
        let id = UUID()
        let source = DCPSubtitleSource(id: id, name: "FR", origin: .embedded(entry: DCPProjectArchive.embeddedEntry(for: id)),
                                       binding: .reelLocal(compositionID: comp, reelIndex: 0))
        store.addSource(source, track: Track(id: id, name: "FR", language: LanguageCode("fr"),
                                             subtitles: [cue(48, 96), cue(100, 150)]))
        let report = try XCTUnwrap(store.deleteReels([0], of: comp))
        XCTAssertEqual(store.track(for: id)?.subtitles.count, 0)
        XCTAssertEqual(report.cuesDropped, 2)
        XCTAssertEqual(store.project.subtitleSource(id)?.binding, .compositionTime,
                       "a binding to a reel that no longer exists must degrade, not dangle")
        XCTAssertEqual(store.project.subtitleSource(id)?.cachedCueCount, 0)
    }

    func testATrackBoundToAReelThatStaysKeepsItsCuesAndFollowsItsReel() throws {
        let (store, comp) = makeStore([240, 760])
        let id = UUID()
        let source = DCPSubtitleSource(id: id, name: "FR", origin: .embedded(entry: DCPProjectArchive.embeddedEntry(for: id)),
                                       binding: .reelLocal(compositionID: comp, reelIndex: 1))
        store.addSource(source, track: Track(id: id, name: "FR", language: LanguageCode("fr"),
                                             subtitles: [cue(48, 96)]))
        let report = try XCTUnwrap(store.deleteReels([0], of: comp))
        XCTAssertEqual(store.project.subtitleSource(id)?.binding, .reelLocal(compositionID: comp, reelIndex: 0))
        XCTAssertEqual(store.track(for: id)?.subtitles.map(\.startTime.totalFrames), [48])
        XCTAssertEqual(report.cuesDropped, 0)
    }

    func testUndoBringsBackTheReelItsMarkersAndTheCues() throws {
        let (store, comp) = makeStore([240, 760])
        let id = addCompositionTimeSource(store, comp, cues: [cue(100, 200), cue(500, 548)])
        _ = store.addMarker(.ffoc, at: 10, reel: 0, of: comp)
        store.snapshotForUndo()
        _ = try XCTUnwrap(store.deleteReels([0], of: comp))
        XCTAssertTrue(store.undo())
        XCTAssertEqual(reels(store, comp).map(\.durationEditUnits), [240, 760])
        XCTAssertEqual(store.track(for: id)?.subtitles.map(\.startTime.totalFrames), [100, 500])
        XCTAssertEqual(store.project.markers.first?.reelIndex, 0)
    }
}
