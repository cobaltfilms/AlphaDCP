import XCTest
import AlphaSubCore
import AlphaSubDCPNaming
@testable import AlphaDCPKit

// MARK: - Cue content changes have to be observable
//
// The findings strip watched `store.project` and nothing else. That is enough
// for structural edits, and useless for the one thing the AlphaSUB hand-off
// exists to do: a corrected out-time changes the cues, which live in `tracks`,
// and leaves the project byte-identical. The warning stayed on screen while
// the store held the fix.
//
// These tests pin the counter that makes the change visible. They are about
// SwiftUI's ability to notice, so the assertion is always "the revision moved"
// — not "the data is right", which the store's own tests already cover.

final class ContentRevisionTests: XCTestCase {

    private func cue(_ start: Int, _ end: Int, _ text: String = "Bonjour") -> Subtitle {
        Subtitle(startTime: Timecode(totalFrames: Int64(start), frameRate: .fps24),
                 endTime: Timecode(totalFrames: Int64(end), frameRate: .fps24),
                 textBlocks: [TextBlock(plainText: text)])
    }

    private func loadedStore() -> (DCPProjectStore, UUID) {
        let id = UUID()
        var track = Track(id: id, name: "FR", language: LanguageCode("fr"))
        track.frameRate = .fps24
        track.subtitles = [cue(0, 14), cue(60, 108)]

        let source = DCPSubtitleSource(id: id, name: "FR", language: "fr",
                                       origin: .embedded(entry: "s.json"),
                                       cachedCueCount: 2)
        let store = DCPProjectStore(project: DCPProject(title: "P", subtitleSources: [source]),
                                    tracks: [id: track])
        return (store, id)
    }

    /// The exact regression: fix the short spot, keep the cue count, and the
    /// project does not move — so the counter has to.
    func testATimingOnlyFixIsVisible() {
        let (store, id) = loadedStore()
        let before = store.contentRevision
        let projectBefore = store.project

        var fixed = try! XCTUnwrap(store.track(for: id))
        fixed.subtitles[0] = cue(0, 24)
        store.updateTrack(fixed)

        XCTAssertEqual(store.project, projectBefore,
                       "the premise: a timing fix leaves the project identical, which "
                         + "is why watching the project alone could never work")
        XCTAssertGreaterThan(store.contentRevision, before)
    }

    /// Same for a text-only correction — a typo fix moves no timing and adds
    /// no cue.
    func testATextOnlyFixIsVisible() {
        let (store, id) = loadedStore()
        let before = store.contentRevision

        var fixed = try! XCTUnwrap(store.track(for: id))
        fixed.subtitles[0] = cue(0, 14, "Bonsoir")
        store.updateTrack(fixed)

        XCTAssertGreaterThan(store.contentRevision, before)
    }

    func testAddingASourceIsVisible() {
        let (store, _) = loadedStore()
        let before = store.contentRevision

        let id = UUID()
        store.addSource(DCPSubtitleSource(id: id, name: "NL", language: "nl",
                                          origin: .embedded(entry: "n.json")),
                        track: Track(id: id, name: "NL", language: LanguageCode("nl")))

        XCTAssertGreaterThan(store.contentRevision, before)
    }

    /// Undo restores the cues wholesale. If the counter did not move there,
    /// undoing a correction would leave the strip showing the corrected state
    /// — worse than never updating, because it would be confidently wrong.
    func testUndoIsVisible() {
        let (store, id) = loadedStore()
        store.snapshotForUndo()

        var fixed = try! XCTUnwrap(store.track(for: id))
        fixed.subtitles[0] = cue(0, 24)
        store.updateTrack(fixed)
        let afterEdit = store.contentRevision

        store.undo()

        XCTAssertGreaterThan(store.contentRevision, afterEdit)
        XCTAssertEqual(store.track(for: id)?.subtitles.first?.endTime.totalFrames, 14)
    }

    /// It must not move when nothing was touched — an observer that fires on
    /// every redraw is the same as no observer at all.
    func testReadingDoesNotMoveIt() {
        let (store, id) = loadedStore()
        let before = store.contentRevision

        _ = store.track(for: id)
        _ = store.allTracks()
        _ = store.project

        XCTAssertEqual(store.contentRevision, before)
    }

    /// An update naming a source that does not exist is a no-op in the store,
    /// and must stay one here.
    func testAnUnknownTrackDoesNotMoveIt() {
        let (store, _) = loadedStore()
        let before = store.contentRevision

        store.updateTrack(Track(id: UUID(), name: "ghost", language: LanguageCode("xx")))

        XCTAssertEqual(store.contentRevision, before)
    }

    // MARK: What the strip will actually see

    /// End to end, in the shape the findings host runs it: the warning is
    /// there, the fix lands, the warning is gone. If this passes and the strip
    /// still shows the warning, the fault is in the observation, not the rule.
    func testTheWarningClearsOnceTheFixLands() {
        let (store, id) = loadedStore()

        let before = DCPSubtitleConformance.check(project: store.project,
                                                  tracks: store.allTracks())
        XCTAssertTrue(before.contains { $0.kind == "cueTooShort" }, "\(before.map(\.title))")

        var fixed = try! XCTUnwrap(store.track(for: id))
        fixed.subtitles[0] = cue(0, 24)
        store.updateTrack(fixed)

        let after = DCPSubtitleConformance.check(project: store.project,
                                                 tracks: store.allTracks())
        XCTAssertFalse(after.contains { $0.kind == "cueTooShort" }, "\(after.map(\.title))")
    }
}
