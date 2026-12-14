import XCTest
@testable import AlphaDCPApp

/// Arrow keys in the timeline move exactly one frame, whatever float noise the
/// playhead's seconds carry (Paul, 2026-09-13: "near a marker the right arrow
/// doesn't work"). The picture shows ⌊time × rate⌋ — DCPPlaybackClock's rule —
/// so that is what "the frame on screen" means here.
final class TimelineFrameStepTests: XCTestCase {

    private func shown(_ time: Double, _ rate: Double) -> Int { Int((time * rate).rounded(.down)) }

    /// Adding 1/rate to the seconds failed on 8% of frames with the playhead
    /// exactly on the frame, and on every frame with it a nanosecond early.
    /// Counting frames must fail on none.
    func testEveryFrameStepsExactlyOneFrame() {
        for rate in [24.0, 25.0, 48.0] {
            var failures: [String] = []
            for frame in 0..<60_000 {
                let starts = [Double(frame) / rate,
                              max(0, Double(frame) / rate - 1e-9),
                              reelTimelineSeconds(ofFrame: frame, editRate: rate)]
                for start in starts {
                    let forward = shown(reelTimelineStepTarget(from: start, by: 1, editRate: rate,
                                                               frameCount: 1_000_000), rate)
                    let back = shown(reelTimelineStepTarget(from: start, by: -1, editRate: rate,
                                                            frameCount: 1_000_000), rate)
                    if forward != frame + 1 { failures.append("→ from \(frame) showed \(forward)") }
                    if back != max(0, frame - 1) { failures.append("← from \(frame) showed \(back)") }
                }
            }
            XCTAssertTrue(failures.isEmpty, "\(rate) fps: \(failures.count) bad steps, first \(failures.prefix(3))")
        }
    }

    /// A marker's frame, a proposal's frame: seeking there shows that frame.
    func testSeekingToAFrameShowsThatFrame() {
        for rate in [24.0, 25.0, 48.0] {
            let bad = (0..<230_000).filter { shown(reelTimelineSeconds(ofFrame: $0, editRate: rate), rate) != $0 }
            XCTAssertTrue(bad.isEmpty, "\(rate) fps: \(bad.count) frames, first \(bad.prefix(3))")
        }
    }

    /// Clicking a cue in the subtitle inspector lands on a frame the cue is
    /// on. Its time-in has been through a file — milliseconds in an SRT, ticks
    /// of 1/250 s in a DCP — and seeking to those seconds as they stood showed
    /// the frame before it (Paul, 2026-11-10).
    func testSeekingToACueShowsAFrameTheCueIsOn() {
        for rate in [24.0, 25.0, 48.0] {
            var failures: [String] = []
            for frame in 1..<60_000 {
                let exact = Double(frame) / rate
                let starts = [exact,
                              exact - 1e-9,                           // float noise
                              (exact * 1000).rounded(.down) / 1000,   // SRT milliseconds
                              (exact * 250).rounded(.down) / 250]     // DCP ticks
                for start in starts {
                    let target = reelTimelineSeconds(showingCueStartingAt: start, editRate: rate)
                    if target < start { failures.append("\(frame): playhead \(target) before cue \(start)") }
                    // Never further than the frame the cue starts in, or the next.
                    if shown(target, rate) > frame { failures.append("\(frame): overshot to \(shown(target, rate))") }
                }
                // A frame-aligned cue lands exactly on its frame.
                let aligned = reelTimelineSeconds(showingCueStartingAt: exact - 1e-9, editRate: rate)
                if shown(aligned, rate) != frame { failures.append("\(frame): aligned cue showed \(shown(aligned, rate))") }
            }
            XCTAssertTrue(failures.isEmpty, "\(rate) fps: \(failures.count) bad seeks, first \(failures.prefix(3))")
        }
    }

    /// Paused mid-frame (playback stopped at 24.6 frames): the step starts from
    /// the frame on screen, 24, not the nearest one.
    func testAPlayheadInsideAFrameStepsFromTheFrameOnScreen() {
        let time = 24.6 / 24
        XCTAssertEqual(shown(reelTimelineStepTarget(from: time, by: 1, editRate: 24, frameCount: 1000), 24), 25)
        XCTAssertEqual(shown(reelTimelineStepTarget(from: time, by: -1, editRate: 24, frameCount: 1000), 24), 23)
    }

    func testStepsStayInsideTheComposition() {
        let last = reelTimelineSeconds(ofFrame: 999, editRate: 24)
        XCTAssertEqual(shown(reelTimelineStepTarget(from: last, by: 1, editRate: 24, frameCount: 1000), 24), 999)
        XCTAssertEqual(shown(reelTimelineStepTarget(from: 0, by: -1, editRate: 24, frameCount: 1000), 24), 0)
    }
}
