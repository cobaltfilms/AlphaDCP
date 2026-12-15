import XCTest
@testable import AlphaDCPApp

/// The picture goes up before the sound is read (GitHub issue
/// cobaltfilms/AlphaDCP#3), parked; it must never move with a clock that is
/// not its own sound's.
final class PictureClockGateTests: XCTestCase {

    func testHeldPictureIsParkedWhateverTheTransportDoes() {
        let gate = PictureClockGate(heldAt: 42.5)
        // The transport still holds the previous media, and it is playing.
        let clock = gate.clock { (time: 3_000, isPlaying: true) }
        XCTAssertEqual(clock.time, 42.5)
        XCTAssertFalse(clock.isPlaying)
        XCTAssertEqual(gate.heldTime, 42.5)
    }

    func testFollowsTheTransportOnceTheSoundIsIn() {
        let gate = PictureClockGate(heldAt: 10)
        gate.follow()
        XCTAssertNil(gate.heldTime)
        let clock = gate.clock { (time: 11.25, isPlaying: true) }
        XCTAssertEqual(clock.time, 11.25)
        XCTAssertTrue(clock.isPlaying)
    }

    func testANonsensePositionParksAtTheStart() {
        XCTAssertEqual(PictureClockGate(heldAt: -3).heldTime, 0)
        XCTAssertEqual(PictureClockGate(heldAt: .nan).heldTime, 0)
    }

    func testReadFromManyThreadsWhileReleased() {
        let gate = PictureClockGate(heldAt: 5)
        DispatchQueue.concurrentPerform(iterations: 1_000) { i in
            if i == 500 { gate.follow() }
            let t = gate.clock { (time: 7, isPlaying: true) }.time
            XCTAssertTrue(t == 5 || t == 7)
        }
        XCTAssertNil(gate.heldTime)
    }

    final class Live: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Double?
        func set(_ v: Double?) { lock.withLock { value = v } }
        func read() -> Double? { lock.withLock { value } }
    }

    /// The seek of a freshly loaded item lands a few milliseconds after the
    /// item does; until then its clock reads 0. Released then, the picture
    /// would take 0 for a jump to the first frame.
    func testReleasedOnlyOnceTheClockHasReachedTheHeldPosition() async {
        let gate = PictureClockGate(heldAt: 600)
        let live = Live()
        live.set(0)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { live.set(600) }
        let start = Date()
        await gate.follow(when: { live.read() }, within: 1.0 / 24, timeout: 2)
        XCTAssertNil(gate.heldTime)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.045)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    func testNeverStaysHeldWhenTheClockNeverArrives() async {
        let gate = PictureClockGate(heldAt: 600)
        let start = Date()
        await gate.follow(when: { 0 }, within: 1.0 / 24, timeout: 0.1)
        XCTAssertNil(gate.heldTime, "the wait is bounded")
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    func testAWaitOnAReleasedGateReturnsAtOnce() async {
        let gate = PictureClockGate(heldAt: 600)
        gate.follow()
        let start = Date()
        await gate.follow(when: { nil }, within: 0.04, timeout: 5)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
    }
}
