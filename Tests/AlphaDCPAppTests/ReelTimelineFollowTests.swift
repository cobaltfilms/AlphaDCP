import XCTest
@testable import AlphaDCPApp

/// How the zoomed timeline follows the playhead. At rest it may come within
/// 10 % of either edge. While the picture runs it is held in the middle, so
/// what comes next is on screen; before, it ran to 90 % and the next reel or
/// cue only appeared as it began.
@MainActor
final class ReelTimelineFollowTests: XCTestCase {

    /// 100 s of a 600 s composition, from 200 s.
    private func start(_ playhead: Double, _ direction: Float) -> Double? {
        ReelTimelineNSView.followedStart(playhead: playhead, visibleStart: 200, visibleDuration: 100,
                                         totalDuration: 600, direction: direction)
    }

    func testAtRestThePlayheadMayComeWithinTenPercentOfAnEdge() {
        XCTAssertNil(start(280, 0))
        XCTAssertNil(start(290, 0), "exactly on the margin")
        XCTAssertEqual(start(295, 0), 205)
        XCTAssertEqual(start(205, 0), 195)
        XCTAssertEqual(start(3, 0), 0)
        XCTAssertEqual(start(599, 0), 500)
    }

    func testPlayingForwardHoldsThePlayheadInTheMiddle() {
        XCTAssertNil(start(230, 1), "left half: the playhead walks")
        XCTAssertNil(start(250, 1), "exactly in the middle")
        XCTAssertEqual(start(251, 1), 201)
        XCTAssertEqual(start(295, 2), 245, "fast forward too")
        XCTAssertEqual(start(590, 1), 500, "the end of the composition stops the window")
        XCTAssertEqual(start(205, 1), 195, "a jump back keeps the ordinary margin on that side")
    }

    func testPlayingInReverseIsTheMirror() {
        XCTAssertNil(start(270, -1))
        XCTAssertEqual(start(249, -1), 199)
        XCTAssertEqual(start(240, -2), 190)
        XCTAssertEqual(start(295, -1), 205)
        XCTAssertNil(ReelTimelineNSView.followedStart(playhead: 30, visibleStart: 0, visibleDuration: 100,
                                                      totalDuration: 600, direction: -1),
                     "the start of the composition stops the window")
    }

    /// Playing, the view's window runs ahead of its host's, which hears of it
    /// only about ten times a second. A host update repeating the window it
    /// already had must not pull the timeline back; a real change is taken.
    func testAHostRepeatingItsWindowDoesNotPullTheFollowBack() {
        let view = ReelTimelineNSView(frame: NSRect(x: 0, y: 0, width: 800, height: 200))
        view.takeHostWindow(start: 200, duration: 100)
        XCTAssertEqual(view.visibleStart, 200)
        view.visibleStart = 230                                     // the follow moved on
        view.takeHostWindow(start: 200, duration: 100)
        XCTAssertEqual(view.visibleStart, 230, "the host repeating itself")
        view.takeHostWindow(start: 150, duration: 50)               // a zoom made by the host
        XCTAssertEqual(view.visibleStart, 150)
        XCTAssertEqual(view.visibleDuration, 50)
    }

    /// A jump while parked to somewhere off screen — a double-clicked cue —
    /// lands in the middle of the window, not against its edge.
    func testAParkedJumpOffScreenLandsInTheMiddle() {
        XCTAssertEqual(start(400, 0), 350)
        XCTAssertEqual(start(120, 0), 70)
        XCTAssertEqual(start(30, 0), 0, "the start of the composition stops the window")
        XCTAssertEqual(start(590, 0), 500, "and so does the end")
        XCTAssertEqual(start(302, 1), 252, "playing forward keeps its centred lead")
    }
}

/// The frame a double-click lands on is the frame its cue is drawn on.
final class ReelOverlayTimeTests: XCTestCase {

    private func isDrawn(start: Double, end: Double, clock: Double, rate: Double = 24) -> Bool {
        let t = reelOverlayTime(clock, editRate: rate)
        return start <= t && t < end
    }

    /// The report (2026-11-23): an SRT cue at 10.042 s is frame 241 at 24 fps
    /// (10.041666 s). The jump went to frame 241, the picture parked there
    /// reported exactly 241/24, and `start <= time` hid the cue.
    func testACueAHairAfterItsFrameIsDrawnWhereTheJumpLands() {
        let start = 10.042, end = 12.5
        let jump = reelTimelineSeconds(showingCueStartingAt: start, editRate: 24)
        XCTAssertEqual(Int(jump * 24), 241)
        XCTAssertTrue(isDrawn(start: start, end: end, clock: jump), "the transport's clock")
        XCTAssertTrue(isDrawn(start: start, end: end, clock: 241.0 / 24), "the picture's clock")
        XCTAssertFalse(isDrawn(start: start, end: end, clock: 240.0 / 24), "not on the frame before")
    }

    /// Paul's project, 2026-11-23: reel 2 starts at frame 1597, and cues #6
    /// (reel 00:01:15:12) and #7 (00:01:17:15) were not drawn when
    /// double-clicked while #5 and #8 were. Reel offset plus cue start came to
    /// 3e-14 s AFTER the frame's own time — float noise, frame-exact cues.
    func testFrameExactCuesOnALaterReelAreDrawn() {
        let reelOffset = 1597.0 / 24
        for (cueFrame, name) in [(75 * 24 + 12, "#6"), (77 * 24 + 15, "#7"),
                                 (72 * 24 + 19, "#5"), (86 * 24 + 14, "#8")] {
            let start = Double(cueFrame) / 24 + reelOffset
            let shown = Double(1597 + cueFrame) / 24       // the picture parked on it
            XCTAssertTrue(isDrawn(start: start, end: start + 2, clock: shown), name)
            XCTAssertFalse(isDrawn(start: start, end: start + 2, clock: shown - 1.0 / 24),
                           "\(name) a frame early")
        }
    }

    /// Every start a file can state, at both cinema rates: wherever the jump
    /// lands, the cue is up, and it is not up the frame before.
    func testTheJumpAndTheOverlayAgreeOnEveryCue() {
        for rate in [24.0, 25.0, 48.0] {
            for ms in stride(from: 0, to: 4000, by: 1) {
                let start = Double(ms) / 1000
                let frame = Int((reelTimelineSeconds(showingCueStartingAt: start, editRate: rate) * rate)
                    .rounded(.down))
                XCTAssertTrue(isDrawn(start: start, end: start + 2, clock: Double(frame) / rate, rate: rate),
                              "\(start) s at \(rate) fps: not drawn on frame \(frame)")
                if frame > 0 {
                    XCTAssertFalse(isDrawn(start: start, end: start + 2, clock: Double(frame - 1) / rate, rate: rate),
                                   "\(start) s at \(rate) fps: drawn a frame early")
                }
            }
        }
    }

    /// A cue ends on the frame the next would start on: no frame shows both.
    func testBackToBackCuesNeverShareAFrame() {
        let cut = 10.042
        for frame in 235...250 {
            let clock = Double(frame) / 24
            let first = isDrawn(start: 5, end: cut, clock: clock)
            let second = isDrawn(start: cut, end: 15, clock: clock)
            XCTAssertNotEqual(first, second, "frame \(frame)")
        }
    }
}
