import XCTest
import AlphaSubCore
import AlphaSubDCPRead
@testable import AlphaDCPKit

// MARK: - Reel-local subtitles land at the right composition time
//
// ST 428-7 requires each reel's timed-text asset to start at 00:00:00:ZeroE, so
// a reel-local source's cues count from that reel's own zero. Forgetting to add
// the reel's start puts reel 6's subtitles twenty minutes early on a feature —
// which reads as a broken player rather than a timing model, and is exactly the
// kind of fault only visible on long content.

final class SubtitleTimebaseTests: XCTestCase {

    /// Three reels of 240 frames at 24 fps: ten seconds each.
    private func makeStore() -> (DCPProjectStore, UUID) {
        var composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "CPL")
        composition.editRateNum = 24
        composition.editRateDen = 1
        composition.reels = (0..<3).map { _ in
            var reel = DCPReel(uuid: UUID())
            reel.picture = DCPAssetRef(uuid: UUID(), kind: .picture,
                                       editRateNum: 24, editRateDen: 1,
                                       intrinsicDuration: 240, entryPoint: 0, duration: 240)
            return reel
        }
        let store = DCPProjectStore(project: DCPProject(title: "T", compositions: [composition]))
        return (store, composition.uuid)
    }

    /// One cue running 1s–2s inside its own track.
    private func cueTrack(id: UUID) -> Track {
        let cue = Subtitle(startTime: Timecode(totalFrames: 24, frameRate: .fps24),
                           endTime: Timecode(totalFrames: 48, frameRate: .fps24),
                           textBlocks: [TextBlock(segments: [TextSegment(text: "Hello")])])
        return Track(id: id, name: "S", language: LanguageCode("en"), subtitles: [cue])
    }

    @discardableResult
    private func addBoundSource(_ store: DCPProjectStore,
                                to compositionID: UUID,
                                reel: Int) -> UUID {
        let id = store.addEmptySource(name: "S", language: "en")
        store.setTrack(cueTrack(id: id), for: id)
        store.assign(sourceID: id, toReel: reel, of: compositionID)
        return id
    }

    private func composition(_ store: DCPProjectStore) -> DCPComposition {
        store.project.compositions[0]
    }

    func testReelZeroNeedsNoOffset() {
        let (store, cpl) = makeStore()
        addBoundSource(store, to: cpl, reel: 0)

        let spans = SubtitleTimebase.spans(for: composition(store), store: store)
        XCTAssertEqual(spans.count, 1)
        XCTAssertEqual(spans[0].start, 1, accuracy: 0.001)
        XCTAssertEqual(spans[0].end, 2, accuracy: 0.001)
    }

    func testReelTwoIsShiftedByTheTwoReelsBeforeIt() {
        let (store, cpl) = makeStore()
        addBoundSource(store, to: cpl, reel: 2)

        let spans = SubtitleTimebase.spans(for: composition(store), store: store)
        XCTAssertEqual(spans.count, 1)
        // Reel 2 starts at 20s (two ten-second reels), so a cue one second
        // into it sits at 21s in composition time.
        XCTAssertEqual(spans[0].start, 21, accuracy: 0.001)
        XCTAssertEqual(spans[0].end, 22, accuracy: 0.001)
    }

    func testEveryReelGetsItsOwnOffset() {
        let (store, cpl) = makeStore()
        for reel in 0..<3 { addBoundSource(store, to: cpl, reel: reel) }

        let starts = SubtitleTimebase.spans(for: composition(store), store: store)
            .map(\.start).sorted()
        XCTAssertEqual(starts.count, 3)
        XCTAssertEqual(starts[0], 1, accuracy: 0.001)
        XCTAssertEqual(starts[1], 11, accuracy: 0.001)
        XCTAssertEqual(starts[2], 21, accuracy: 0.001)
    }

    /// The layers the overlay draws and the spans the timeline draws must come
    /// from one calculation, or a bar and the subtitle it represents disagree
    /// about when it appears.
    func testLayersAndSpansAgree() {
        let (store, cpl) = makeStore()
        addBoundSource(store, to: cpl, reel: 1)

        let layers = SubtitleTimebase.layers(for: composition(store), store: store)
        let spans = SubtitleTimebase.spans(for: composition(store), store: store)
        XCTAssertEqual(layers.count, 1)
        XCTAssertEqual(layers[0].timeOffset, 10, accuracy: 0.001)
        XCTAssertEqual(spans[0].start,
                       layers[0].cues[0].startTime.seconds + layers[0].timeOffset,
                       accuracy: 0.001)
    }

    /// A source bound to another CPL must not bleed into this one.
    func testSourcesOfAnotherCompositionAreExcluded() {
        let (store, _) = makeStore()
        let other = store.addComposition(title: "Other", editRateNum: 24)
        store.addReel(to: other)
        let id = store.addEmptySource(name: "S", language: "en")
        store.setTrack(cueTrack(id: id), for: id)
        store.assign(sourceID: id, toReel: 0, of: other)

        XCTAssertTrue(SubtitleTimebase.spans(for: composition(store), store: store).isEmpty)
    }

    /// A passthrough MXF has no parsed cues, so it contributes nothing and the
    /// lane falls back to its presence bar — honest, because we genuinely do
    /// not know where those subtitles are without unwrapping the MXF.
    func testSourceWithNoCuesContributesNothing() {
        let (store, cpl) = makeStore()
        let id = store.addEmptySource(name: "Empty", language: "en")
        store.assign(sourceID: id, toReel: 0, of: cpl)

        XCTAssertTrue(SubtitleTimebase.spans(for: composition(store), store: store).isEmpty)
    }
}

// MARK: - Imported sources reach the overlay
//
// A subtitle parsed out of an imported package sits at composition time and no
// reel names it — `sourceTrackID` deliberately stays nil, because setting it
// would make the export planner regenerate the reel's subtitle from these cues
// instead of shipping the package's own asset verbatim. So the association is
// carried by `compositionID`, and without it the overlay found nothing at all:
// a package with subtitles played with none on screen.

final class ImportedSubtitleAssociationTests: XCTestCase {

    private func store(withSourceBoundTo compositionID: UUID?) -> (DCPProjectStore, DCPComposition) {
        var composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "CPL")
        composition.editRateNum = 24
        composition.editRateDen = 1
        var reel = DCPReel(uuid: UUID())
        // A reel whose subtitle came from the package: a file, and NO
        // sourceTrackID — exactly what DCPPackageReader produces.
        reel.subtitle = DCPAssetRef(uuid: UUID(), kind: .subtitle,
                                    editRateNum: 24, editRateDen: 1,
                                    intrinsicDuration: 240, entryPoint: 0, duration: 240)
        reel.subtitle?.filePath = "/tmp/abc_sub.xml"
        reel.picture = DCPAssetRef(uuid: UUID(), kind: .picture,
                                   editRateNum: 24, editRateDen: 1,
                                   intrinsicDuration: 240, entryPoint: 0, duration: 240)
        composition.reels = [reel]

        let id = UUID()
        let cue = Subtitle(startTime: Timecode(totalFrames: 24, frameRate: .fps24),
                           endTime: Timecode(totalFrames: 48, frameRate: .fps24),
                           textBlocks: [TextBlock(segments: [TextSegment(text: "Bonjour")])])
        let source = DCPSubtitleSource(id: id, name: "abc_sub.xml", language: "fr",
                                       origin: .embedded(entry: "x"),
                                       cachedCueCount: 1,
                                       sourceFormat: "dcp_smpte",
                                       compositionID: compositionID)
        let project = DCPProject(title: "T", compositions: [composition],
                                 subtitleSources: [source])
        let track = Track(id: id, name: "abc_sub.xml",
                          language: LanguageCode("fr"), subtitles: [cue])
        return (DCPProjectStore(project: project, tracks: [id: track]), composition)
    }

    func testAnImportedSourceReachesTheOverlay() {
        let (store, composition) = self.store(withSourceBoundTo: nil)
        // Re-associate with the real composition id.
        let cpl = store.project.compositions[0].uuid
        store.updateCPLMetadata { _ in }   // no-op; keeps the store's API in view
        var project = store.project
        project.subtitleSources[0].compositionID = cpl
        let associated = DCPProjectStore(project: project, tracks: store.allTracks())

        let layers = SubtitleTimebase.layers(for: associated.project.compositions[0],
                                             store: associated)
        XCTAssertEqual(layers.count, 1,
                       "an imported subtitle must render even though no reel names it")
        XCTAssertEqual(layers[0].cues.count, 1)
        XCTAssertEqual(layers[0].timeOffset, 0,
                       "the reader already rebased it to composition time")
        _ = composition
    }

    /// Without the association it is invisible — which is the bug this fixes,
    /// and the reason the test above proves something.
    func testWithoutTheAssociationNothingRenders() {
        let (store, _) = self.store(withSourceBoundTo: nil)
        XCTAssertTrue(SubtitleTimebase.layers(for: store.project.compositions[0],
                                              store: store).isEmpty)
    }

    /// A source belonging to a different CPL must not leak into this one.
    func testAnotherCPLsSourceIsExcluded() {
        let (store, _) = self.store(withSourceBoundTo: UUID())
        XCTAssertTrue(SubtitleTimebase.layers(for: store.project.compositions[0],
                                              store: store).isEmpty)
    }
}

// MARK: - Reel boundaries land exactly on frames
//
// The transport steps by 1/frameRate and the reel-local readout FLOORS
// `seconds − reelStart` into frames. If a boundary is not an exact multiple of
// the frame duration, the floor lands a frame early at some positions: the same
// frame shows twice and the reel-local reading drifts against the composition
// one, which is what "I have to move two frames to get one frame" looks like.

final class ReelBoundaryFrameAlignmentTests: XCTestCase {

    private func composition(reelDurations: [Int], rateNum: Int, rateDen: Int = 1)
    -> DCPComposition {
        var composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "CPL")
        composition.editRateNum = rateNum
        composition.editRateDen = rateDen
        composition.reels = reelDurations.map { duration in
            var reel = DCPReel(uuid: UUID())
            reel.picture = DCPAssetRef(uuid: UUID(), kind: .picture,
                                       editRateNum: rateNum, editRateDen: rateDen,
                                       intrinsicDuration: duration,
                                       entryPoint: 0, duration: duration)
            return reel
        }
        return composition
    }

    /// Every boundary must be a whole number of frames from zero.
    func testBoundariesAreWholeFramesAt24fps() {
        let composition = self.composition(reelDurations: [2903, 11909, 7477], rateNum: 24)
        let rate = composition.editRate

        for offset in composition.reelOffsets {
            let seconds = Double(offset) / rate
            let frames = seconds * rate
            XCTAssertEqual(frames, (frames).rounded(), accuracy: 1e-9,
                           "reel start \(offset) must be an exact frame at \(rate) fps")
        }
    }

    /// The awkward case: a 1000/1001 pulled-down rate, where the frame duration
    /// is not representable exactly in binary floating point.
    func testBoundariesSurviveANonIntegerEditRate() {
        let composition = self.composition(reelDurations: [1439, 2879],
                                           rateNum: 24000, rateDen: 1001)
        let rate = composition.editRate

        for (index, offset) in composition.reelOffsets.enumerated() {
            let seconds = Double(offset) / rate
            // Round-tripping the boundary back to frames must give the same
            // integer, otherwise the reel-local floor is a frame out.
            XCTAssertEqual(Int((seconds * rate).rounded()), offset,
                           "reel \(index) boundary lost a frame in the round trip")
        }
    }

    /// Stepping a whole reel one frame at a time must arrive exactly on the
    /// next reel's start, not a frame short or long.
    func testSteppingAcrossAReelLandsOnTheBoundary() {
        let composition = self.composition(reelDurations: [240, 240], rateNum: 24)
        let rate = composition.editRate
        let frameDuration = 1.0 / rate

        var t = 0.0
        for _ in 0..<240 { t += frameDuration }

        let secondReelStart = Double(composition.reelOffsets[1]) / rate
        XCTAssertEqual(t, secondReelStart, accuracy: frameDuration / 100,
                       "240 steps of 1/24 s must land exactly on reel 2's start")
    }
}

// MARK: - The reel badge names the same reel it colours
//
// The transport shows "R2 00:12:11:20" tinted with that reel's hue. The number
// comes from PlaybackEngine's reel-local string and the colour from an index
// derived here; if the two used different rules they could name different
// reels, which is worse than no colour at all.

final class ReelIndexFromBoundariesTests: XCTestCase {

    /// Mirrors the derivation used for the badge tint.
    private func reelIndex(at t: Double, boundaries: [(start: Double, end: Double)]) -> Int {
        guard !boundaries.isEmpty else { return 0 }
        return boundaries.lastIndex { t >= $0.start - 1e-6 } ?? 0
    }

    private let threeReels: [(start: Double, end: Double)] =
        [(0, 10), (10, 20), (20, 30)]

    func testStartOfEachReel() {
        XCTAssertEqual(reelIndex(at: 0, boundaries: threeReels), 0)
        XCTAssertEqual(reelIndex(at: 10, boundaries: threeReels), 1)
        XCTAssertEqual(reelIndex(at: 20, boundaries: threeReels), 2)
    }

    func testInsideAReel() {
        XCTAssertEqual(reelIndex(at: 9.99, boundaries: threeReels), 0)
        XCTAssertEqual(reelIndex(at: 15, boundaries: threeReels), 1)
    }

    /// The same tolerance PlaybackEngine's own lookup uses, so a boundary that
    /// is a float hair early still counts as the start of the next reel rather
    /// than the last frame of the previous one.
    func testABoundaryAFloatHairEarlyStillCountsAsTheNextReel() {
        XCTAssertEqual(reelIndex(at: 10 - 1e-9, boundaries: threeReels), 1)
    }

    func testPastTheEndClampsToTheLastReel() {
        XCTAssertEqual(reelIndex(at: 999, boundaries: threeReels), 2)
    }

    func testNoBoundariesIsReelZero() {
        XCTAssertEqual(reelIndex(at: 5, boundaries: []), 0)
    }
}
