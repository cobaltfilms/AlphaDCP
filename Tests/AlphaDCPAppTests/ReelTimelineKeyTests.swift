import XCTest
import AppKit
@testable import AlphaDCPApp

/// The timeline's editing keys: ⌫ deletes the selected reels, and ⌥[ / ⌥]
/// are read from what the keyboard types, not from where a US keyboard has
/// its brackets.
@MainActor
final class ReelTimelineKeyTests: XCTestCase {

    private func key(_ characters: String, bare: String, code: UInt16,
                     _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                       timestamp: 0, windowNumber: 0, context: nil, characters: characters,
                                       charactersIgnoringModifiers: bare, isARepeat: false, keyCode: code))
    }

    private func makeView() -> (view: ReelTimelineNSView, log: Log) {
        let view = ReelTimelineNSView(frame: NSRect(x: 0, y: 0, width: 800, height: 200))
        let log = Log()
        view.onDeleteReels = { log.deleted.append($0) }
        view.onTrimStart = { _ in log.trims.append("before") }
        view.onTrimEnd = { _ in log.trims.append("after") }
        view.onMerge = { _ in log.merges += 1 }
        return (view, log)
    }

    private final class Log {
        var deleted: [[Int]] = []
        var trims: [String] = []
        var merges = 0
    }

    // MARK: ⌫

    /// "Cut with ⌘B, then delete" did nothing at its second step: the
    /// timeline had no Delete key at all.
    func testBackspaceDeletesTheSelectedReel() throws {
        let (view, log) = makeView()
        view.selection = [1]
        view.keyDown(with: try key("\u{7F}", bare: "\u{7F}", code: 51))
        XCTAssertEqual(log.deleted, [[1]])
    }

    func testForwardDeleteDeletesEverySelectedReelInOrder() throws {
        let (view, log) = makeView()
        view.selection = [3, 0, 2]
        view.keyDown(with: try key("\u{F728}", bare: "\u{F728}", code: 117, [.function]))
        XCTAssertEqual(log.deleted, [[0, 2, 3]])
    }

    func testBackspaceWithNothingSelectedDeletesNothing() throws {
        let (view, log) = makeView()
        view.keyDown(with: try key("\u{7F}", bare: "\u{7F}", code: 51))
        XCTAssertTrue(log.deleted.isEmpty)
    }

    /// ⌘⌫ stays the merge of a multi-selection and never deletes.
    func testCommandBackspaceStillMergesAndDoesNotDelete() throws {
        let (view, log) = makeView()
        view.selection = [0, 1]
        view.keyDown(with: try key("\u{7F}", bare: "\u{7F}", code: 51, [.command]))
        XCTAssertEqual(log.merges, 1)
        XCTAssertTrue(log.deleted.isEmpty)
    }

    // MARK: ⌥[ and ⌥]

    /// A US keyboard: the key right of P types "[", and ⌥ turns it into a
    /// quote mark.
    func testOnAUSKeyboardOptionAndTheBracketKey() throws {
        let (view, log) = makeView()
        view.keyDown(with: try key("\u{201C}", bare: "[", code: 33, [.option]))
        view.keyDown(with: try key("\u{2018}", bare: "]", code: 30, [.option]))
        XCTAssertEqual(log.trims, ["before", "after"])
    }

    /// A Belgian or French Mac keyboard has no bracket key: "[" is ⌥⇧( and
    /// "]" is ⌥⇧). The key codes are those of "5" and "°" on a US keyboard.
    func testOnAnAZERTYKeyboardTheBracketTypedWithOption() throws {
        let (view, log) = makeView()
        view.keyDown(with: try key("[", bare: "5", code: 23, [.option, .shift]))
        view.keyDown(with: try key("]", bare: "°", code: 27, [.option, .shift]))
        XCTAssertEqual(log.trims, ["before", "after"])
    }

    /// The keys the shortcut was wired to: on an AZERTY they type "^" and
    /// "$", and ⌥ with them is a letter, not a request to delete half a film.
    func testOnAnAZERTYKeyboardTheKeysWhereAUSKeyboardHasItsBracketsDoNothing() throws {
        let (view, log) = makeView()
        view.keyDown(with: try key("ô", bare: "^", code: 33, [.option]))
        view.keyDown(with: try key("€", bare: "$", code: 30, [.option]))
        XCTAssertTrue(log.trims.isEmpty)
    }

    /// A German keyboard types "[" with ⌥5.
    func testOnAGermanKeyboard() throws {
        let (view, log) = makeView()
        view.keyDown(with: try key("[", bare: "5", code: 23, [.option]))
        XCTAssertEqual(log.trims, ["before"])
    }

    func testABracketWithoutOptionIsNotATrim() throws {
        let (view, log) = makeView()
        view.keyDown(with: try key("[", bare: "[", code: 33))
        XCTAssertTrue(log.trims.isEmpty)
        XCTAssertNil(ReelTimelineNSView.trimEdge(typed: "a", bare: "a"))
        XCTAssertNil(ReelTimelineNSView.trimEdge(typed: nil, bare: nil))
    }
}
