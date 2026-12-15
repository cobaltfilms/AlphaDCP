import XCTest
import Combine
@testable import AlphaDCPApp

/// A linked sound's preview check runs off the main thread (#32). While it
/// is out the transport refuses, the wait is said once the sound has been
/// pending a moment, a "no preview needed" takes the banner back but not the
/// wait (only the sound's arrival ends that), the banner goes with the wait,
/// a late answer for another composition does nothing, and a warning on
/// screen is not replaced.
@MainActor
final class LinkedSoundWaitTests: XCTestCase {

    /// The check, held until the test answers it.
    private final class Check: @unchecked Sendable {
        private let semaphore = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var value = false
        func answer(_ needed: Bool) { lock.lock(); value = needed; lock.unlock(); semaphore.signal() }
        func wait() -> Bool { semaphore.wait(); lock.lock(); defer { lock.unlock() }; return value }
    }

    private let text = String(localized: "Preparing the linked sound for playback — the first time takes a while for a feature.")

    private func pending(_ model: AlphaDCPModel) -> PictureClockGate {
        let gate = PictureClockGate(heldAt: 0)
        model.pictureClockGate = gate
        model.isSoundPending = true
        return gate
    }

    private func settle(_ seconds: Double = 0.2) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    func testAPendingSoundIsSaidAfterTheDelayAndTheTransportRefuses() async {
        let model = AlphaDCPModel()
        let check = Check()
        let gate = pending(model)
        model.watchLinkedSound(for: gate, delay: 0.05) { check.wait() }
        await settle()
        XCTAssertTrue(model.isWaitingForSound, "said while the check is still out")
        XCTAssertEqual(model.message, text)
        model.togglePlayPause()
        model.shuttleForward()
        XCTAssertEqual(model.playbackEngine.direction, .paused)

        // "No preview needed": the banner goes, the wait stays until the
        // sound is in — the transport still refuses meanwhile.
        check.answer(false)
        await settle()
        XCTAssertTrue(model.isWaitingForSound)
        XCTAssertNil(model.message)
        model.soundWaitEnded(for: gate)
        XCTAssertFalse(model.isWaitingForSound)
    }

    /// Slow scratch disk: the delay raises the wait, the extraction raises it
    /// too, then the check answers "no". Play must stay greyed and the notice
    /// up for as long as the transport refuses.
    func testALateNoDoesNotLowerARealWait() async {
        let model = AlphaDCPModel()
        let check = Check()
        let gate = pending(model)
        model.watchLinkedSound(for: gate, delay: 0.05) { check.wait() }
        await settle()
        model.isWaitingForSound = true          // the extraction's own wait
        check.answer(false)
        await settle()
        XCTAssertTrue(model.isWaitingForSound, "lowered while the sound is still awaited")
        XCTAssertTrue(model.showsSoundReadingNotice)
        model.togglePlayPause()
        XCTAssertEqual(model.playbackEngine.direction, .paused)
        model.soundWaitEnded(for: gate)
        XCTAssertFalse(model.isWaitingForSound)
    }

    /// The sound in before the check answers: the 30 s banner goes with the
    /// wait, giving the window back to a message still held — not to one the
    /// operator dismissed meanwhile.
    func testTheBannerGoesWithTheWait() async {
        let model = AlphaDCPModel()
        let check = Check()
        defer { check.answer(true) }
        var gate = pending(model)
        model.watchLinkedSound(for: gate, delay: 0.05) { check.wait() }
        await settle()
        XCTAssertEqual(model.message, text)
        model.soundWaitEnded(for: gate)
        XCTAssertNil(model.message, "the banner outlived the wait")

        let held = "Export finished."
        model.showUntilDismissed(held)
        let second = Check()
        defer { second.answer(true) }
        gate = pending(model)
        model.watchLinkedSound(for: gate, delay: 0.05) { second.wait() }
        await settle()
        XCTAssertEqual(model.message, text)
        model.soundWaitEnded(for: gate)
        XCTAssertEqual(model.message, held)

        let third = Check()
        defer { third.answer(true) }
        gate = pending(model)
        model.watchLinkedSound(for: gate, delay: 0.05) { third.wait() }
        await settle()
        XCTAssertEqual(model.message, text)
        model.dismissMessage()                  // the operator clicks it away
        model.soundWaitEnded(for: gate)
        XCTAssertNil(model.message, "a dismissed message came back")
    }

    func testAQuickNoIsNeverSaid() async {
        let model = AlphaDCPModel()
        var raised = false
        let token = model.$isWaitingForSound.sink { if $0 { raised = true } }
        defer { token.cancel() }
        let gate = pending(model)
        model.watchLinkedSound(for: gate, delay: 0.1) { false }
        await settle(0.3)
        XCTAssertFalse(raised, "never raised")
        XCTAssertNil(model.message)
    }

    func testAnAnswerForAnotherCompositionIsIgnored() async {
        let model = AlphaDCPModel()
        let check = Check()
        let gate = pending(model)
        model.watchLinkedSound(for: gate, delay: 10) { check.wait() }
        _ = pending(model)              // another "Play this CPL"
        check.answer(true)
        await settle()
        XCTAssertFalse(model.isWaitingForSound)
        XCTAssertNil(model.message)
    }

    func testADelayAfterTheSoundIsInDoesNothing() async {
        let model = AlphaDCPModel()
        let gate = pending(model)
        model.watchLinkedSound(for: gate, delay: 0.05) { Thread.sleep(forTimeInterval: 0.5); return true }
        model.soundWaitEnded(for: gate)
        await settle()
        XCTAssertFalse(model.isWaitingForSound)
        XCTAssertNil(model.message)
    }

    func testAnEarlyWarningIsNotReplaced() async {
        let model = AlphaDCPModel()
        let gate = pending(model)
        let warning = "Reel 2 has no picture file assigned. Assign a picture MXF from Assets."
        model.warn(warning, duration: 8)
        model.watchLinkedSound(for: gate, delay: 0.05) { true }
        await settle()
        XCTAssertTrue(model.isWaitingForSound, "the viewer still says it is waiting")
        XCTAssertEqual(model.message, warning)
        XCTAssertEqual(model.messageKind, .warning)
    }
}
