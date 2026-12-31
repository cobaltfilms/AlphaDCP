import XCTest
import AppKit
import AlphaSubDCPRead
import AlphaDCPKit
@testable import AlphaDCPApp

/// The sound slid under the picture from the timeline: ⌥← / ⌥→, a ⌘-drag in
/// the SOUND lane, and what the operator is told afterwards.
@MainActor
final class SoundSlipTests: XCTestCase {

    // MARK: What is said

    func testAMoveSaysHowFarWhichWayAndWhatIsLeft() {
        let report = DCPProjectStore.SoundSlipReport(requested: 3, applied: 3, reelsMoved: 1, cutFirst: false,
                                                     roomEarlier: 51, roomLater: 45)
        let said = SoundSlipMessage.text(for: report)
        XCTAssertFalse(said.isWarning)
        XCTAssertEqual(said.text, "Sound 3 frames later. Still possible: 51 earlier, 45 later.")

        let back = DCPProjectStore.SoundSlipReport(requested: -2, applied: -2, reelsMoved: 1, cutFirst: false,
                                                   roomEarlier: 0, roomLater: 50)
        XCTAssertEqual(SoundSlipMessage.text(for: back).text,
                       "Sound 2 frames earlier. Still possible: 0 earlier, 50 later.")
    }

    /// ⌥← and ⌥→ move one frame, and the line read "Sound 1 frames later."
    func testOneFrameIsSaidInTheSingular() {
        let later = DCPProjectStore.SoundSlipReport(requested: 1, applied: 1, reelsMoved: 1, cutFirst: false,
                                                    roomEarlier: 10, roomLater: 9)
        XCTAssertEqual(SoundSlipMessage.text(for: later).text,
                       "Sound 1 frame later. Still possible: 10 earlier, 9 later.")
        let earlier = DCPProjectStore.SoundSlipReport(requested: -1, applied: -1, reelsMoved: 1, cutFirst: false,
                                                      roomEarlier: 9, roomLater: 10)
        XCTAssertEqual(SoundSlipMessage.text(for: earlier).text,
                       "Sound 1 frame earlier. Still possible: 9 earlier, 10 later.")
        // Asked for three, one was left in the file.
        let short = DCPProjectStore.SoundSlipReport(requested: 3, applied: 1, reelsMoved: 1, cutFirst: false,
                                                    roomEarlier: 4, roomLater: 0)
        XCTAssertEqual(SoundSlipMessage.text(for: short).text,
                       "Sound 1 frame later. 3 frames were asked for: the sound file holds no more. "
                       + "Still possible: 4 earlier, 0 later.")
    }

    func testAMoveCutShortSaysWhatWasAskedFor() {
        let report = DCPProjectStore.SoundSlipReport(requested: 5, applied: 2, reelsMoved: 1, cutFirst: true,
                                                     roomEarlier: 4, roomLater: 0)
        let said = SoundSlipMessage.text(for: report)
        XCTAssertFalse(said.isWarning)
        XCTAssertEqual(said.text, "Sound 2 frames later. 5 frames were asked for: the sound file holds no more. "
                       + "The reel was cut at the playhead, so that the sound before it stays as it is. "
                       + "Still possible: 4 earlier, 0 later.")
    }

    func testNothingMovedIsAWarningThatSaysWhy() {
        let later = SoundSlipMessage.text(for: .init(requested: 1, applied: 0))
        XCTAssertTrue(later.isWarning)
        XCTAssertTrue(later.text.contains("can't come later"))
        let earlier = SoundSlipMessage.text(for: .init(requested: -1, applied: 0))
        XCTAssertTrue(earlier.isWarning)
        XCTAssertTrue(earlier.text.contains("can't come earlier"))
        let none = SoundSlipMessage.text(for: nil)
        XCTAssertTrue(none.isWarning)
        XCTAssertEqual(none.text, "There is no sound to slide here.")
    }

    // MARK: The number typed in "Slip Sound…"

    func testTheNumberOfFramesTyped() {
        XCTAssertEqual(SoundSlipPrompt.frames(from: "3"), 3)
        XCTAssertEqual(SoundSlipPrompt.frames(from: " +12 "), 12)
        XCTAssertEqual(SoundSlipPrompt.frames(from: "-2"), -2)
        XCTAssertEqual(SoundSlipPrompt.frames(from: "\u{2212}2"), -2, "the typographic minus")
        XCTAssertEqual(SoundSlipPrompt.frames(from: "0"), 0)
        XCTAssertNil(SoundSlipPrompt.frames(from: ""))
        XCTAssertNil(SoundSlipPrompt.frames(from: "2.5"))
        XCTAssertNil(SoundSlipPrompt.frames(from: "three"))
        XCTAssertNil(SoundSlipPrompt.frames(from: "12345678901234567890"))
    }

    // MARK: Keys

    private func key(code: UInt16, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
        let arrow = code == 124 ? "\u{F703}" : "\u{F702}"
        return try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                              timestamp: 0, windowNumber: 0, context: nil, characters: arrow,
                                              charactersIgnoringModifiers: arrow, isARepeat: false, keyCode: code))
    }

    private func makeView() -> (ReelTimelineNSView, () -> [SoundSlipRequest]) {
        let view = ReelTimelineNSView(frame: NSRect(x: 0, y: 0, width: 900, height: 400))
        var requests: [SoundSlipRequest] = []
        view.onSlipSound = { requests.append($0) }
        return (view, { requests })
    }

    /// Nothing selected: the whole track, one frame a press.
    func testOptionArrowsSlideTheWholeTrackByOneFrame() throws {
        let (view, requests) = makeView()
        view.keyDown(with: try key(code: 124, [.option]))
        view.keyDown(with: try key(code: 123, [.option]))
        XCTAssertEqual(requests(), [.reels(nil, frames: 1), .reels(nil, frames: -1)])
    }

    func testWithReelsSelectedOnlyTheirSoundMoves() throws {
        let (view, requests) = makeView()
        view.selection = [2, 0]
        view.keyDown(with: try key(code: 123, [.option]))
        XCTAssertEqual(requests(), [.reels([0, 2], frames: -1)])
    }

    func testWithShiftTheSlipStartsAtThePlayhead() throws {
        let (view, requests) = makeView()
        view.keyDown(with: try key(code: 124, [.option, .shift]))
        XCTAssertEqual(requests(), [.from(seconds: 0, frames: 1)])
    }

    /// The bare arrows still step the playhead, and ⌘⌥ is left alone.
    func testArrowsWithoutOptionDoNotSlideTheSound() throws {
        let (view, requests) = makeView()
        view.keyDown(with: try key(code: 124, []))
        view.keyDown(with: try key(code: 123, [.shift]))
        view.keyDown(with: try key(code: 124, [.command, .option]))
        XCTAssertTrue(requests().isEmpty)
    }

    // MARK: Drag

    func testADragIsCountedInFramesAndHeldInsideTheFile() {
        // 100 points at 20 points a second, 24 frames a second: 120 frames.
        XCTAssertEqual(ReelTimelineNSView.soundSlipFrames(dragX: 100, pixelsPerSecond: 20, editRate: 24, room: nil), 120)
        XCTAssertEqual(ReelTimelineNSView.soundSlipFrames(dragX: -100, pixelsPerSecond: 20, editRate: 24, room: nil), -120)
        XCTAssertEqual(ReelTimelineNSView.soundSlipFrames(dragX: 100, pixelsPerSecond: 20, editRate: 24,
                                                          room: (earlier: 10, later: 48)), 48)
        XCTAssertEqual(ReelTimelineNSView.soundSlipFrames(dragX: -100, pixelsPerSecond: 20, editRate: 24,
                                                          room: (earlier: 10, later: 48)), -10)
        XCTAssertEqual(ReelTimelineNSView.soundSlipFrames(dragX: 1, pixelsPerSecond: 20, editRate: 24, room: nil), 1)
        XCTAssertEqual(ReelTimelineNSView.soundSlipFrames(dragX: 100, pixelsPerSecond: 0, editRate: 24, room: nil), 0)
        XCTAssertEqual(ReelTimelineNSView.soundSlipLabel(3), "+3")
        XCTAssertEqual(ReelTimelineNSView.soundSlipLabel(-2), "−2")
        XCTAssertEqual(ReelTimelineNSView.soundSlipLabel(0), "0")
    }

    /// One reel of 1000 frames; the sound file holds `handle` frames more at
    /// each end.
    private func composition(handle: Int) -> DCPComposition {
        let reel = DCPReel(picture: DCPAssetRef(kind: .picture, editRateNum: 24, intrinsicDuration: 1000,
                                                entryPoint: 0, duration: 1000),
                           sound: DCPAssetRef(kind: .sound, editRateNum: 24, intrinsicDuration: 1000 + 2 * handle,
                                              entryPoint: handle, duration: 1000))
        return DCPComposition(uuid: UUID(), standard: .smpte, title: "CPL", reels: [reel])
    }

    /// Press at (400, y), drag by `dx` points, release; at every height of the
    /// view. What the timeline asked for, per height.
    private func drags(dx: CGFloat, flags: NSEvent.ModifierFlags, handle: Int) throws -> [SoundSlipRequest] {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let view = ReelTimelineNSView(frame: NSRect(x: 0, y: 0, width: 900, height: 400))
        window.contentView = view
        view.composition = composition(handle: handle)
        var requests: [SoundSlipRequest] = []
        view.onSlipSound = { requests.append($0) }
        func mouse(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: flags,
                                             timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                             eventNumber: 0, clickCount: 1, pressure: 1))
        }
        for y in stride(from: 5, to: 400, by: 5) {
            view.mouseDown(with: try mouse(.leftMouseDown, x: 400, y: CGFloat(y)))
            view.mouseDragged(with: try mouse(.leftMouseDragged, x: 400 + dx, y: CGFloat(y)))
            view.mouseUp(with: try mouse(.leftMouseUp, x: 400 + dx, y: CGFloat(y)))
        }
        return requests
    }

    /// ⌘-drag on the sound: the reel under the pointer, as far as the pointer
    /// went and no further than the file allows (48 frames here).
    func testACommandDragInTheSoundLaneSlidesThatReelsSound() throws {
        let right = try drags(dx: 300, flags: [.command], handle: 48)
        XCTAssertFalse(right.isEmpty, "no height of the view took the drag: the SOUND lane was not found")
        XCTAssertEqual(Set(right.map { "\($0)" }), ["\(SoundSlipRequest.reels([0], frames: 48))"])
        let left = try drags(dx: -300, flags: [.command], handle: 48)
        XCTAssertEqual(Set(left.map { "\($0)" }), ["\(SoundSlipRequest.reels([0], frames: -48))"])
    }

    /// Without ⌘ a drag scrubs the playhead as it always did.
    func testADragWithoutCommandDoesNotSlideTheSound() throws {
        XCTAssertTrue(try drags(dx: 300, flags: [], handle: 48).isEmpty)
    }

    /// The file has nothing to give: the request still goes out, with what
    /// the pointer asked for, so the operator is told why nothing moved.
    func testADragTheFileRefusesStillAsks() throws {
        let asked = try drags(dx: 300, flags: [.command], handle: 0)
        XCTAssertFalse(asked.isEmpty)
        for request in asked {
            guard case .reels(let reels, let frames) = request else { return XCTFail("\(request)") }
            XCTAssertEqual(reels, [0])
            XCTAssertGreaterThan(frames, 0)
        }
    }
}
