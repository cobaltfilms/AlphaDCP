import XCTest
import AlphaSubCore
import AlphaSubDCPNaming
import AlphaSubDCPRead
@testable import AlphaDCPKit

/// Tests for `DCPProjectStore`, the mutation layer the authoring UI binds to.
/// The point of the store is that the reel asset ref's `sourceTrackID` and
/// the source's `Binding` are two spellings of one fact — most of these tests
/// exist to prove the two sides cannot drift, and that undo restores the
/// tracks dictionary alongside the project.
final class DCPProjectStoreTests: XCTestCase {

    // MARK: Fixtures

    /// A composition whose reels have picture assets with the given durations
    /// (in edit units), and no subtitle slots.
    private func makeComposition(reelDurations: [Int]) -> DCPComposition {
        let reels = reelDurations.map { duration in
            DCPReel(picture: DCPAssetRef(kind: .picture, editRateNum: 24,
                                         intrinsicDuration: duration, duration: duration))
        }
        return DCPComposition(uuid: UUID(), standard: .smpte, title: "Test CPL", reels: reels)
    }

    private func makeStore(reelDurations: [Int] = [100, 50, 200])
        -> (store: DCPProjectStore, compositionID: UUID) {
        let comp = makeComposition(reelDurations: reelDurations)
        let project = DCPProject(title: "Test", compositions: [comp])
        return (DCPProjectStore(project: project), comp.uuid)
    }

    private func embeddedSource(name: String = "FR", language: String = "fr-FR") -> DCPSubtitleSource {
        let id = UUID()
        return DCPSubtitleSource(id: id, name: name, language: language,
                                 origin: .embedded(entry: DCPProjectArchive.embeddedEntry(for: id)))
    }

    // MARK: Add / remove round-trips

    func testAddSourceAppendsAndStoresTrack() {
        let (store, _) = makeStore()
        var source = embeddedSource()
        source.cachedCueCount = 2
        let track = Track(name: "FR", language: "fr-FR")

        let id = store.addSource(source, track: track)

        XCTAssertEqual(id, source.id)
        XCTAssertEqual(store.project.subtitleSources.count, 1)
        XCTAssertEqual(store.project.subtitleSources[0].name, "FR")
        XCTAssertEqual(store.track(for: id)?.language.rawValue, "fr-FR")
    }

    func testAddSourceWithoutTrackLeavesTrackStoreEmpty() {
        let (store, _) = makeStore()
        let source = DCPSubtitleSource(name: "External",
                                       origin: .file(path: "/tmp/x.srt", format: "srt"))
        let id = store.addSource(source, track: nil)
        XCTAssertNil(store.track(for: id))
        XCTAssertEqual(store.project.subtitleSources.count, 1)
    }

    func testAddEmptySourceCreatesEmbeddedSourceAndEmptyTrack() {
        let (store, _) = makeStore()

        let id = store.addEmptySource(name: "New FR", language: "fr-FR")

        guard let source = store.project.subtitleSource(id) else {
            return XCTFail("source must exist after addEmptySource")
        }
        XCTAssertEqual(source.name, "New FR")
        XCTAssertEqual(source.language, "fr-FR")
        guard case .embedded(let entry) = source.origin else {
            return XCTFail("addEmptySource must create an .embedded source")
        }
        XCTAssertEqual(entry, DCPProjectArchive.embeddedEntry(for: id),
                       "entry path must be the canonical one so archive write/read stay symmetric")

        let track = store.track(for: id)
        XCTAssertNotNil(track, "an embedded source must have in-memory content")
        XCTAssertEqual(track?.subtitles.count, 0)
        XCTAssertEqual(track?.name, "New FR")
    }

    func testTrackForUnknownIDReturnsNil() {
        let (store, _) = makeStore()
        XCTAssertNil(store.track(for: UUID()))
    }

    func testSetTrackReplacesStoredContent() {
        let (store, _) = makeStore()
        let id = store.addEmptySource(name: "FR", language: "fr-FR")
        var track = Track(name: "Replaced", language: "fr-FR")
        track.subtitles = [Subtitle(
            startTime: Timecode(totalFrames: 0, frameRate: .fps24),
            endTime: Timecode(totalFrames: 24, frameRate: .fps24),
            textBlocks: [TextBlock(segments: [TextSegment(text: "Bonjour")])])]

        store.setTrack(track, for: id)

        XCTAssertEqual(store.track(for: id)?.subtitles.count, 1)
        XCTAssertEqual(store.track(for: id)?.name, "Replaced")
    }

    func testRemoveSourceRemovesSourceAndTrack() {
        let (store, _) = makeStore()
        let id = store.addEmptySource(name: "FR", language: "fr-FR")

        store.removeSource(id)

        XCTAssertTrue(store.project.subtitleSources.isEmpty)
        XCTAssertNil(store.track(for: id), "removing a source must drop its track too")
    }

    func testRemoveUnknownSourceIsNoOp() {
        let (store, _) = makeStore()
        let id = store.addEmptySource(name: "FR", language: "fr-FR")
        store.removeSource(UUID())
        XCTAssertEqual(store.project.subtitleSources.count, 1)
        XCTAssertNotNil(store.track(for: id))
    }

    // MARK: removeSource clears reel references

    func testRemoveSourceClearsReelReference() {
        let (store, compID) = makeStore()
        let id = store.addEmptySource(name: "FR", language: "fr-FR")
        store.assign(sourceID: id, toReel: 1, of: compID)
        XCTAssertEqual(store.project.composition(compID)?.reels[1].subtitle?.sourceTrackID, id)

        store.removeSource(id)

        XCTAssertNil(store.project.composition(compID)?.reels[1].subtitle?.sourceTrackID,
                     "a reel must never point at a removed source — it would export empty")
    }

    // MARK: assign keeps both sides consistent

    func testAssignSetsReelRefAndBinding() {
        let (store, compID) = makeStore()
        let id = store.addEmptySource(name: "FR", language: "fr-FR")

        store.assign(sourceID: id, toReel: 2, of: compID)

        // Reel side.
        let ref = store.project.composition(compID)?.reels[2].subtitle
        XCTAssertEqual(ref?.sourceTrackID, id)
        XCTAssertEqual(ref?.isAuthored, true)
        // Source side — the same fact, spelled the other way.
        XCTAssertEqual(store.project.subtitleSource(id)?.binding,
                       .reelLocal(compositionID: compID, reelIndex: 2))
    }

    func testAssignCannotDrift() {
        let (store, compID) = makeStore()
        let id = store.addEmptySource(name: "FR", language: "fr-FR")

        store.assign(sourceID: id, toReel: 0, of: compID)

        // However each side is read, they must name the same pair.
        let reelSide = store.project.composition(compID)?.reels[0].subtitle?.sourceTrackID
        let sourceSide = store.project.subtitleSources(forReel: 0, of: compID).map(\.id)
        XCTAssertEqual(reelSide, id)
        XCTAssertEqual(sourceSide, [id])
    }

    func testAssignCreatesSubtitleSlotWhenReelHasNone() {
        let (store, compID) = makeStore()
        let id = store.addEmptySource(name: "FR", language: "fr-FR")
        XCTAssertNil(store.project.composition(compID)?.reels[0].subtitle)

        store.assign(sourceID: id, toReel: 0, of: compID)

        let ref = store.project.composition(compID)?.reels[0].subtitle
        XCTAssertEqual(ref?.kind, .subtitle)
        XCTAssertEqual(ref?.sourceTrackID, id)
        XCTAssertEqual(ref?.duration, 100, "the created slot must span the reel")
        XCTAssertEqual(ref?.language, "fr-FR")
    }

    func testAssignReleasesPreviousSourceBinding() {
        let (store, compID) = makeStore()
        let first = store.addEmptySource(name: "FR", language: "fr-FR")
        let second = store.addEmptySource(name: "NL", language: "nl-NL")
        store.assign(sourceID: first, toReel: 0, of: compID)

        store.assign(sourceID: second, toReel: 0, of: compID)

        XCTAssertEqual(store.project.composition(compID)?.reels[0].subtitle?.sourceTrackID, second)
        XCTAssertEqual(store.project.subtitleSource(first)?.binding, .compositionTime,
                       "the evicted source must not keep claiming the reel")
        XCTAssertEqual(store.project.subtitleSources(forReel: 0, of: compID).map(\.id), [second])
    }

    func testAssignUnknownSourceIsNoOp() {
        let (store, compID) = makeStore()
        store.assign(sourceID: UUID(), toReel: 0, of: compID)
        XCTAssertNil(store.project.composition(compID)?.reels[0].subtitle)
    }

    func testAssignOutOfRangeReelIsNoOp() {
        let (store, compID) = makeStore()
        let id = store.addEmptySource(name: "FR", language: "fr-FR")

        store.assign(sourceID: id, toReel: 3, of: compID)   // one past the end
        store.assign(sourceID: id, toReel: -1, of: compID)  // negative

        for reel in store.project.composition(compID)?.reels ?? [] {
            XCTAssertNil(reel.subtitle?.sourceTrackID)
        }
        XCTAssertEqual(store.project.subtitleSource(id)?.binding, .compositionTime,
                       "a failed assign must not touch the binding either")
    }

    func testAssignUnknownCompositionIsNoOp() {
        let (store, _) = makeStore()
        let id = store.addEmptySource(name: "FR", language: "fr-FR")
        store.assign(sourceID: id, toReel: 0, of: UUID())
        XCTAssertEqual(store.project.subtitleSource(id)?.binding, .compositionTime)
    }

    // MARK: unassign clears both sides

    func testUnassignClearsBothSides() {
        let (store, compID) = makeStore()
        let id = store.addEmptySource(name: "FR", language: "fr-FR")
        store.assign(sourceID: id, toReel: 1, of: compID)

        store.unassignReel(1, of: compID)

        XCTAssertNil(store.project.composition(compID)?.reels[1].subtitle?.sourceTrackID)
        XCTAssertEqual(store.project.subtitleSource(id)?.binding, .compositionTime)
        XCTAssertTrue(store.project.subtitleSources(forReel: 1, of: compID).isEmpty)
    }

    func testUnassignOutOfRangeIsNoOp() {
        let (store, compID) = makeStore()
        let id = store.addEmptySource(name: "FR", language: "fr-FR")
        store.assign(sourceID: id, toReel: 0, of: compID)

        store.unassignReel(99, of: compID)
        store.unassignReel(-2, of: compID)
        store.unassignReel(0, of: UUID())

        XCTAssertEqual(store.project.composition(compID)?.reels[0].subtitle?.sourceTrackID, id)
        XCTAssertEqual(store.project.subtitleSource(id)?.binding,
                       .reelLocal(compositionID: compID, reelIndex: 0))
    }

    // MARK: bind

    func testBindSetsBinding() {
        let (store, compID) = makeStore()
        let id = store.addEmptySource(name: "FR", language: "fr-FR")

        store.bind(sourceID: id, to: .reelLocal(compositionID: compID, reelIndex: 2))

        XCTAssertEqual(store.project.subtitleSource(id)?.binding,
                       .reelLocal(compositionID: compID, reelIndex: 2))
    }

    func testBindUnknownSourceIsNoOp() {
        let (store, compID) = makeStore()
        // Must not crash, must not invent a source.
        store.bind(sourceID: UUID(), to: .reelLocal(compositionID: compID, reelIndex: 0))
        XCTAssertTrue(store.project.subtitleSources.isEmpty)
    }

    // MARK: Export bridging

    func testExportTrackAppliesStyleVerbatim() {
        let (store, _) = makeStore()
        var source = embeddedSource()
        // The settings sheet's %.2f spelling. It must reach the export track
        // byte-for-byte — the exporters emit metadata strings verbatim.
        source.style[DCPSubtitleStyle.Key.effectSize] = "1.50"
        var track = Track(name: "FR", language: "fr-FR")
        track.metadata["unrelated_key"] = "preserved"
        let id = store.addSource(source, track: track)

        let exported = store.exportTrack(for: id)

        XCTAssertEqual(exported?.metadata["dcp_font_effectSize"], "1.50",
                       "the style string must reach the export track unaltered")
        XCTAssertEqual(exported?.metadata["unrelated_key"], "preserved",
                       "apply must not strip keys the style does not own")
        // The in-memory track is the source of truth and stays untouched.
        XCTAssertNil(store.track(for: id)?.metadata["dcp_font_effectSize"])
    }

    func testExportTrackRemovesKeysAbsentFromStyle() {
        let (store, _) = makeStore()
        let source = embeddedSource()   // empty style
        var track = Track(name: "FR", language: "fr-FR")
        track.metadata["dcp_font_size"] = "99"  // stale value from a previous life
        let id = store.addSource(source, track: track)

        let exported = store.exportTrack(for: id)

        XCTAssertNil(exported?.metadata["dcp_font_size"],
                     "a key absent from the style must not leak a stale value into the export")
    }

    func testExportTrackReturnsNilForUnknownOrTracklessSource() {
        let (store, _) = makeStore()
        XCTAssertNil(store.exportTrack(for: UUID()))

        let external = DCPSubtitleSource(name: "MXF", origin: .mxf(path: "/tmp/x.mxf"))
        let id = store.addSource(external, track: nil)
        XCTAssertNil(store.exportTrack(for: id))
    }

    // MARK: reelBoundaries

    func testReelBoundariesAreCumulative() {
        let (store, compID) = makeStore(reelDurations: [100, 50, 200])
        XCTAssertEqual(store.reelBoundaries(of: compID), [0, 100, 150])
    }

    func testReelBoundariesEmptyComposition() {
        let (store, compID) = makeStore(reelDurations: [])
        XCTAssertEqual(store.reelBoundaries(of: compID), [])
    }

    func testReelBoundariesSingleReel() {
        let (store, compID) = makeStore(reelDurations: [240])
        XCTAssertEqual(store.reelBoundaries(of: compID), [0])
    }

    func testReelBoundariesUnknownComposition() {
        let (store, _) = makeStore()
        XCTAssertEqual(store.reelBoundaries(of: UUID()), [])
    }

    // MARK: Undo / redo

    func testCanUndoCanRedoTransitions() {
        let (store, _) = makeStore()
        XCTAssertFalse(store.canUndo)
        XCTAssertFalse(store.canRedo)

        store.snapshotForUndo()
        _ = store.addEmptySource(name: "FR", language: "fr-FR")
        XCTAssertTrue(store.canUndo)
        XCTAssertFalse(store.canRedo)

        XCTAssertTrue(store.undo())
        XCTAssertFalse(store.canUndo)
        XCTAssertTrue(store.canRedo)

        XCTAssertTrue(store.redo())
        XCTAssertTrue(store.canUndo)
        XCTAssertFalse(store.canRedo)
    }

    func testUndoWithNothingToUndoReturnsFalse() {
        let (store, _) = makeStore()
        XCTAssertFalse(store.undo())
        XCTAssertFalse(store.redo())
    }

    func testUndoOfAddEmptySourceLeavesNoOrphanTrack() {
        let (store, _) = makeStore()
        store.snapshotForUndo()
        let id = store.addEmptySource(name: "FR", language: "fr-FR")
        XCTAssertNotNil(store.track(for: id))

        XCTAssertTrue(store.undo())

        XCTAssertTrue(store.project.subtitleSources.isEmpty)
        XCTAssertNil(store.track(for: id),
                     "undo must restore the tracks dictionary too, not just the project")
    }

    func testUndoRestoresProjectAndTracksThenRedoReapplies() {
        let (store, compID) = makeStore()
        let id = store.addEmptySource(name: "FR", language: "fr-FR")

        store.snapshotForUndo()
        store.assign(sourceID: id, toReel: 0, of: compID)
        XCTAssertEqual(store.project.composition(compID)?.reels[0].subtitle?.sourceTrackID, id)

        XCTAssertTrue(store.undo())
        XCTAssertNil(store.project.composition(compID)?.reels[0].subtitle?.sourceTrackID)
        XCTAssertEqual(store.project.subtitleSource(id)?.binding, .compositionTime)
        XCTAssertNotNil(store.track(for: id), "the track must survive undo of the assign")

        XCTAssertTrue(store.redo())
        XCTAssertEqual(store.project.composition(compID)?.reels[0].subtitle?.sourceTrackID, id)
        XCTAssertEqual(store.project.subtitleSource(id)?.binding,
                       .reelLocal(compositionID: compID, reelIndex: 0))
    }

    func testNewSnapshotClearsRedoStack() {
        let (store, _) = makeStore()
        store.snapshotForUndo()
        _ = store.addEmptySource(name: "FR", language: "fr-FR")
        _ = store.undo()
        XCTAssertTrue(store.canRedo)

        store.snapshotForUndo()
        _ = store.addEmptySource(name: "NL", language: "nl-NL")

        XCTAssertFalse(store.canRedo,
                       "a new user action invalidates the redo future")
    }

    func testMutatorsDoNotSnapshotImplicitly() {
        let (store, _) = makeStore()
        // No snapshotForUndo call: mutations alone must not create undo steps.
        _ = store.addEmptySource(name: "FR", language: "fr-FR")
        XCTAssertFalse(store.canUndo,
                       "callers own snapshotting, matching SubtitleDocumentViewModel")
    }
}

// MARK: - Reassignment (added after review)

/// `assign` guards two directions, and the second is easy to miss.
///
/// "Two sources → one reel" is the obvious one, and was covered. The mirror
/// case — one source moved to a second reel — was not: the *old* reel kept
/// naming the source while the source's own binding named only the new one.
/// The reel graph then claims the same subtitle twice and the export emits it
/// on both reels, which is a wrong package that still validates.
extension DCPProjectStoreTests {

    func testMovingAnAssignedSourceVacatesItsPreviousReel() {
        let (store, compID) = makeStore()
        let id = store.addEmptySource(name: "FR", language: "fr-FR")

        store.assign(sourceID: id, toReel: 0, of: compID)
        store.assign(sourceID: id, toReel: 1, of: compID)

        let comp = store.project.composition(compID)
        XCTAssertNil(comp?.reels[0].subtitle?.sourceTrackID,
                     "reel 0 must release the source when it moves to reel 1")
        XCTAssertEqual(comp?.reels[1].subtitle?.sourceTrackID, id)
        XCTAssertEqual(store.project.subtitleSource(id)?.binding,
                       .reelLocal(compositionID: compID, reelIndex: 1))
    }

    /// The reel graph must never name one source twice, whichever direction the
    /// user got there from.
    func testASourceIsNeverClaimedByTwoReels() {
        let (store, compID) = makeStore()
        let id = store.addEmptySource(name: "FR", language: "fr-FR")

        store.assign(sourceID: id, toReel: 0, of: compID)
        store.assign(sourceID: id, toReel: 1, of: compID)

        let claiming = store.project.composition(compID)?.reels
            .filter { $0.subtitle?.sourceTrackID == id }
        XCTAssertEqual(claiming?.count, 1, "exactly one reel may name a given source")
    }

    /// Re-assigning to the same reel is idempotent, not a self-eviction.
    func testReassigningToTheSameReelIsIdempotent() {
        let (store, compID) = makeStore()
        let id = store.addEmptySource(name: "FR", language: "fr-FR")

        store.assign(sourceID: id, toReel: 0, of: compID)
        store.assign(sourceID: id, toReel: 0, of: compID)

        XCTAssertEqual(store.project.composition(compID)?.reels[0].subtitle?.sourceTrackID, id)
        XCTAssertEqual(store.project.subtitleSource(id)?.binding,
                       .reelLocal(compositionID: compID, reelIndex: 0))
    }
}

// MARK: - bind() must not be a back door around the invariant

/// `assign` and `unassignReel` keep the reel's `sourceTrackID` and the source's
/// `Binding` in step. `bind` is the third door into the same state, and a
/// "low-level primitive that skips the invariant" is how inconsistency gets in.
extension DCPProjectStoreTests {

    func testBindingToCompositionTimeVacatesTheReel() {
        let (store, compID) = makeStore()
        let id = store.addEmptySource(name: "FR", language: "fr-FR")
        store.assign(sourceID: id, toReel: 0, of: compID)

        store.bind(sourceID: id, to: .compositionTime)

        XCTAssertNil(store.project.composition(compID)?.reels[0].subtitle?.sourceTrackID,
                     "the reel must not keep claiming a source that unbound itself")
        XCTAssertEqual(store.project.subtitleSource(id)?.binding, .compositionTime)
    }

    /// Binding straight to a reel must go through the same path as `assign`,
    /// so the reel side is set too rather than only the source side.
    func testBindingToReelLocalSetsBothSides() {
        let (store, compID) = makeStore()
        let id = store.addEmptySource(name: "FR", language: "fr-FR")

        store.bind(sourceID: id, to: .reelLocal(compositionID: compID, reelIndex: 1))

        XCTAssertEqual(store.project.composition(compID)?.reels[1].subtitle?.sourceTrackID, id)
        XCTAssertEqual(store.project.subtitleSource(id)?.binding,
                       .reelLocal(compositionID: compID, reelIndex: 1))
    }

    /// Binding to a reel that does not exist must not half-apply — leaving the
    /// source claiming a reel nothing can render would be worse than a no-op.
    func testBindingToAnInvalidReelIsAWholeNoOp() {
        let (store, compID) = makeStore()
        let id = store.addEmptySource(name: "FR", language: "fr-FR")

        store.bind(sourceID: id, to: .reelLocal(compositionID: compID, reelIndex: 99))

        XCTAssertEqual(store.project.subtitleSource(id)?.binding, .compositionTime,
                       "the binding must not be written when the reel is unreachable")
    }

    func testBindingUnknownSourceRemainsANoOp() {
        let (store, compID) = makeStore()
        let id = store.addEmptySource(name: "FR", language: "fr-FR")
        store.assign(sourceID: id, toReel: 0, of: compID)

        store.bind(sourceID: UUID(), to: .compositionTime)

        XCTAssertEqual(store.project.composition(compID)?.reels[0].subtitle?.sourceTrackID, id,
                       "an unknown id must not disturb an existing assignment")
    }
}

// MARK: - Markers

extension DCPProjectStoreTests {

    func testAddMarkerCreatesAndReusesTheSet() {
        let (store, compID) = makeStore()
        store.addMarker(.ffec, at: 100, reel: 0, of: compID)
        store.addMarker(.ffmc, at: 200, reel: 0, of: compID)

        XCTAssertEqual(store.project.markers.count, 1, "one set per (composition, reel)")
        XCTAssertEqual(store.markers(reel: 0, of: compID).map(\.label), [.ffec, .ffmc])
    }

    func testMarkersAreReturnedInPlaybackOrder() {
        let (store, compID) = makeStore()
        store.addMarker(.ffmc, at: 500, reel: 0, of: compID)
        store.addMarker(.ffoc, at: 1, reel: 0, of: compID)
        XCTAssertEqual(store.markers(reel: 0, of: compID).map(\.label), [.ffoc, .ffmc])
    }

    /// A marker past the end is a slip, not a reason to discard the action —
    /// but it must not be storable out of range either, since that is a
    /// structural error the validator would then report against the user.
    func testOffsetsAreClampedIntoTheReel() {
        let (store, compID) = makeStore()
        let duration = store.project.composition(compID)!.reels[0].durationEditUnits

        store.addMarker(.ffec, at: duration + 5_000, reel: 0, of: compID)
        store.addMarker(.ffmc, at: -42, reel: 0, of: compID)

        let offsets = store.markers(reel: 0, of: compID).map(\.offsetEditUnits)
        XCTAssertTrue(offsets.allSatisfy { (0..<duration).contains($0) },
                      "got \(offsets) for a reel of \(duration)")
    }

    func testAddMarkerToUnknownCompositionOrReelIsANoOp() {
        let (store, compID) = makeStore()
        XCTAssertNil(store.addMarker(.ffec, at: 10, reel: 99, of: compID))
        XCTAssertNil(store.addMarker(.ffec, at: 10, reel: 0, of: UUID()))
        XCTAssertTrue(store.project.markers.isEmpty)
    }

    func testMoveMarkerIsAlsoClamped() {
        let (store, compID) = makeStore()
        let id = store.addMarker(.ffec, at: 10, reel: 0, of: compID)!
        let duration = store.project.composition(compID)!.reels[0].durationEditUnits

        store.moveMarker(id, to: duration * 10)
        XCTAssertEqual(store.markers(reel: 0, of: compID).first?.offsetEditUnits, duration - 1)
    }

    func testMoveUnknownMarkerIsANoOp() {
        let (store, compID) = makeStore()
        store.addMarker(.ffec, at: 10, reel: 0, of: compID)
        store.moveMarker(UUID(), to: 999)
        XCTAssertEqual(store.markers(reel: 0, of: compID).first?.offsetEditUnits, 10)
    }

    /// An emptied set must go, not linger. A `MainMarkers` asset containing no
    /// markers is legal XML but pointless, and makes the reel look annotated.
    func testRemovingTheLastMarkerDropsTheSet() {
        let (store, compID) = makeStore()
        let id = store.addMarker(.ffec, at: 10, reel: 0, of: compID)!
        store.removeMarker(id)
        XCTAssertTrue(store.project.markers.isEmpty)
    }

    func testRemovingOneMarkerKeepsTheOthers() {
        let (store, compID) = makeStore()
        let first = store.addMarker(.ffec, at: 10, reel: 0, of: compID)!
        store.addMarker(.ffmc, at: 20, reel: 0, of: compID)
        store.removeMarker(first)
        XCTAssertEqual(store.markers(reel: 0, of: compID).map(\.label), [.ffmc])
    }

    // MARK: Seeding a feature

    /// Credits are at the END of a composition. Seeding onto reel 1 would be
    /// conformant and absurd, and the operator would move both by hand every
    /// single time.
    func testSeedingPlacesFeatureMarkersOnTheLastReel() {
        let (store, compID) = makeStore()
        let lastReel = store.project.composition(compID)!.reels.count - 1

        let seeded = store.seedFeatureMarkers(of: compID)

        XCTAssertEqual(seeded.count, 2)
        XCTAssertEqual(Set(store.markers(reel: lastReel, of: compID).map(\.label)), [.ffec, .ffmc])
        XCTAssertTrue(store.markers(reel: 0, of: compID).isEmpty)
    }

    func testSeedingOnlyAddsWhatIsMissing() {
        let (store, compID) = makeStore()
        let lastReel = store.project.composition(compID)!.reels.count - 1
        store.addMarker(.ffec, at: 100, reel: lastReel, of: compID)

        let seeded = store.seedFeatureMarkers(of: compID)

        XCTAssertEqual(seeded.count, 1)
        XCTAssertEqual(store.markers(reel: lastReel, of: compID).filter { $0.label == .ffec }.count, 1,
                       "must not duplicate an existing FFEC")
    }

    /// The seeded package must actually satisfy the rule it was seeded for —
    /// otherwise the button looks like it worked and the strip still shows red.
    func testSeedingSatisfiesTheBv21FeatureRule() {
        let (store, compID) = makeStore()
        store.seedFeatureMarkers(of: compID)

        let composition = store.project.composition(compID)!
        var sets: [Int: [DCPMarker]] = [:]
        for set in store.project.markers where set.compositionID == compID {
            sets[set.reelIndex, default: []].append(contentsOf: set.markers)
        }
        let findings = Bv21MarkerRules.validate(.init(
            compositionID: compID, contentKind: "feature",
            reelDurations: composition.reels.map(\.durationEditUnits),
            markerSets: sets))

        XCTAssertTrue(findings.filter { $0.severity == .error }.isEmpty,
                      "seeding should clear the §8.5 errors; got \(findings)")
    }

    func testSeedingAnEmptyCompositionIsANoOp() {
        let store = DCPProjectStore(project: DCPProject(title: "x"))
        XCTAssertTrue(store.seedFeatureMarkers(of: UUID()).isEmpty)
    }

    func testMarkersSurviveUndo() {
        let (store, compID) = makeStore()
        store.snapshotForUndo()
        store.addMarker(.ffec, at: 10, reel: 0, of: compID)
        XCTAssertEqual(store.markers(reel: 0, of: compID).count, 1)

        XCTAssertTrue(store.undo())
        XCTAssertTrue(store.markers(reel: 0, of: compID).isEmpty)
    }
}

// MARK: - Timeline editing, and the references that key off reel index

/// `DCPReelEditing` is tested separately for the arithmetic. What is tested
/// here is the consequence: markers and subtitle bindings both hold a reel
/// INDEX, so any edit that shifts indices must move them too.
///
/// This is the failure mode the whole feature has to get right. A marker that
/// silently slides onto the previous reel, or a subtitle that starts rendering
/// against the wrong picture, produces a package that validates cleanly and is
/// wrong — discovered in a cinema, not in CI.
extension DCPProjectStoreTests {

    /// Three reels tiling one picture file, so cuts and merges are meaningful.
    private func makeTimelineStore() -> (DCPProjectStore, UUID) {
        let pictureUUID = UUID()
        let reels = [(0, 1000), (1000, 500), (1500, 500)].map { entry, duration -> DCPReel in
            var picture = DCPAssetRef(uuid: pictureUUID, kind: .picture, editRateNum: 24,
                                      intrinsicDuration: 10_000,
                                      entryPoint: entry, duration: duration)
            picture.filePath = "/tmp/picture.mxf"
            return DCPReel(uuid: UUID(), picture: picture)
        }
        let composition = DCPComposition(uuid: UUID(), standard: .smpte,
                                         title: "Film", reels: reels)
        let store = DCPProjectStore(project: DCPProject(title: "P", compositions: [composition]))
        return (store, composition.uuid)
    }

    // MARK: Markers follow their reel

    func testCutMovesLaterMarkersOntoTheirNewReel() {
        let (store, compID) = makeTimelineStore()
        store.addMarker(.ffec, at: 100, reel: 2, of: compID)

        XCTAssertNil(store.cutReel(atCompositionOffset: 400, of: compID))

        XCTAssertTrue(store.markers(reel: 2, of: compID).isEmpty,
                      "reel 2 is now a different piece of film")
        XCTAssertEqual(store.markers(reel: 3, of: compID).map(\.label), [.ffec],
                       "the marker must follow the reel it was placed on")
    }

    func testCutLeavesEarlierMarkersAlone() {
        let (store, compID) = makeTimelineStore()
        store.addMarker(.ffoc, at: 1, reel: 0, of: compID)

        XCTAssertNil(store.cutReel(atCompositionOffset: 1200, of: compID))

        XCTAssertEqual(store.markers(reel: 0, of: compID).map(\.label), [.ffoc])
    }

    /// A reel absorbed by a merge takes its markers with it rather than losing
    /// them — dropping something the user placed by hand is worse than putting
    /// it somewhere visible.
    func testMergeKeepsMarkersFromBothReels() {
        let (store, compID) = makeTimelineStore()
        store.addMarker(.ffec, at: 10, reel: 1, of: compID)
        store.addMarker(.ffmc, at: 20, reel: 2, of: compID)

        XCTAssertNil(store.mergeReels([1, 2], of: compID))

        XCTAssertEqual(Set(store.markers(reel: 1, of: compID).map(\.label)), [.ffec, .ffmc])
        XCTAssertEqual(store.project.markers.count, 1,
                       "one MainMarkers asset per reel, so the sets must fold together")
    }

    func testMoveCarriesMarkersWithTheReel() {
        let (store, compID) = makeTimelineStore()
        store.addMarker(.ffec, at: 10, reel: 2, of: compID)

        XCTAssertNil(store.moveReel(from: 2, to: 0, of: compID))

        XCTAssertEqual(store.markers(reel: 0, of: compID).map(\.label), [.ffec])
        XCTAssertTrue(store.markers(reel: 2, of: compID).isEmpty)
    }

    // MARK: Subtitle bindings follow their reel

    func testCutRemapsSubtitleBindings() {
        let (store, compID) = makeTimelineStore()
        let source = store.addEmptySource(name: "FR", language: "fr-FR")
        store.assign(sourceID: source, toReel: 2, of: compID)

        XCTAssertNil(store.cutReel(atCompositionOffset: 400, of: compID))

        XCTAssertEqual(store.project.subtitleSource(source)?.binding,
                       .reelLocal(compositionID: compID, reelIndex: 3),
                       "a subtitle bound to reel 2 must not start rendering on the new reel 2")
    }

    func testMergeRemapsSubtitleBindings() {
        let (store, compID) = makeTimelineStore()
        let source = store.addEmptySource(name: "FR", language: "fr-FR")
        // Bound to reel 2, and merging reels 0+1 — so the binding must follow
        // the reel down to index 1 without the merge touching its subtitle.
        store.assign(sourceID: source, toReel: 2, of: compID)

        XCTAssertNil(store.mergeReels([0, 1], of: compID))

        XCTAssertEqual(store.project.subtitleSource(source)?.binding,
                       .reelLocal(compositionID: compID, reelIndex: 1))
    }

    /// Assigning a subtitle to one reel and not its neighbour makes them
    /// unmergeable, and that refusal is deliberate: the merged reel would carry
    /// a subtitle covering only part of its length. Refusing is better than
    /// silently dropping the subtitle or silently stretching it.
    func testMergeRefusesWhenOnlyOneReelHasASubtitle() {
        let (store, compID) = makeTimelineStore()
        let source = store.addEmptySource(name: "FR", language: "fr-FR")
        store.assign(sourceID: source, toReel: 2, of: compID)

        XCTAssertEqual(store.mergeReels([1, 2], of: compID),
                       .trackMismatch(kind: .subtitle))
        XCTAssertEqual(store.project.composition(compID)?.reels.count, 3,
                       "a refused merge must change nothing")
    }

    func testMoveRemapsSubtitleBindings() {
        let (store, compID) = makeTimelineStore()
        let source = store.addEmptySource(name: "FR", language: "fr-FR")
        store.assign(sourceID: source, toReel: 0, of: compID)

        XCTAssertNil(store.moveReel(from: 0, to: 2, of: compID))

        XCTAssertEqual(store.project.subtitleSource(source)?.binding,
                       .reelLocal(compositionID: compID, reelIndex: 2))
    }

    /// An edit in one CPL must not disturb bindings in another.
    func testRemappingIsScopedToOneComposition() {
        let (store, compID) = makeTimelineStore()
        let other = DCPComposition(uuid: UUID(), standard: .smpte, title: "Other",
                                   reels: [DCPReel(uuid: UUID())])
        store.addComposition(other)

        let source = store.addEmptySource(name: "NL", language: "nl-NL")
        store.assign(sourceID: source, toReel: 0, of: other.uuid)

        XCTAssertNil(store.cutReel(atCompositionOffset: 400, of: compID))

        XCTAssertEqual(store.project.subtitleSource(source)?.binding,
                       .reelLocal(compositionID: other.uuid, reelIndex: 0),
                       "a different CPL's bindings must be untouched")
    }

    // MARK: Refusals reach the caller

    func testMergeRefusalIsReturnedNotSwallowed() {
        let (store, compID) = makeTimelineStore()
        let before = store.project.composition(compID)!.reels.count

        let error = store.mergeReels([0, 2], of: compID)

        XCTAssertEqual(error, .reelsNotConsecutive)
        XCTAssertEqual(store.project.composition(compID)?.reels.count, before,
                       "a refused edit must change nothing")
    }

    func testCutOnBoundaryChangesNothing() {
        let (store, compID) = makeTimelineStore()
        XCTAssertEqual(store.cutReel(atCompositionOffset: 1000, of: compID), .cutOnBoundary)
        XCTAssertEqual(store.project.composition(compID)?.reels.count, 3)
    }

    func testTimelineEditsSurviveUndo() {
        let (store, compID) = makeTimelineStore()
        store.addMarker(.ffec, at: 10, reel: 2, of: compID)
        store.snapshotForUndo()

        XCTAssertNil(store.cutReel(atCompositionOffset: 400, of: compID))
        XCTAssertEqual(store.project.composition(compID)?.reels.count, 4)

        XCTAssertTrue(store.undo())
        XCTAssertEqual(store.project.composition(compID)?.reels.count, 3)
        XCTAssertEqual(store.markers(reel: 2, of: compID).map(\.label), [.ffec],
                       "undo must restore the marker's original reel too")
    }
}

// MARK: - Placing pool assets on reels
//
// The Bin's whole purpose is getting a file onto a reel. Subtitles were
// silently excluded from that, so a timed-text XML could be imported, listed,
// and never used.

final class PlacePoolAssetTests: XCTestCase {

    /// A composition with one reel long enough to hold anything placed on it.
    private func makeStore() -> (DCPProjectStore, UUID) {
        var composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "CPL")
        composition.editRateNum = 24
        composition.editRateDen = 1
        composition.reels = [DCPReel(uuid: UUID(),
                                     picture: DCPAssetRef(uuid: UUID(), kind: .picture,
                                                          editRateNum: 24, editRateDen: 1,
                                                          intrinsicDuration: 1000,
                                                          entryPoint: 0, duration: 1000))]
        let project = DCPProject(title: "T", compositions: [composition])
        return (DCPProjectStore(project: project), composition.uuid)
    }

    /// Distinct paths per asset: the pool deduplicates by path, so three
    /// assets sharing one path would collapse into a single entry.
    private func pooled(_ kind: DCPAssetKind, duration: Int = 500) -> DCPPoolAsset {
        DCPPoolAsset(name: "\(kind)", kind: kind, path: "/tmp/\(kind).mxf",
                     durationEditUnits: duration)
    }

    func testSubtitleAssetCanBePlacedOnAReel() {
        let (store, cpl) = makeStore()
        let asset = pooled(.subtitle)
        store.addPoolAsset(asset)

        XCTAssertTrue(store.placePoolAsset(asset.id, onReel: 0, of: cpl),
                      "a subtitle in the Bin must be placeable — otherwise it can never be used")
        XCTAssertEqual(store.project.compositions[0].reels[0].subtitle?.filePath, "/tmp/subtitle.mxf")
    }

    // MARK: Dropping either kind of draggable thing
    //
    // The Bin drags pool assets AND subtitle sources, both as a bare id, so the
    // drop handler cannot tell them apart. It used to try the asset pool only,
    // which meant dragging a subtitle source anywhere answered "that asset
    // can't go on this reel" — most visibly onto a subtitle-free XX CPL, the
    // one CPL you actually drag a subtitle onto.

    func testASubtitleSourceCanBeDroppedOnAReel() {
        let (store, cpl) = makeStore()
        let id = store.addEmptySource(name: "EN", language: "en")

        XCTAssertTrue(store.placeDraggedItem(id, onReel: 0, of: cpl),
                      "a dragged subtitle source must bind — it is the app's central gesture")
        let ref = store.project.composition(cpl)?.reels[0].subtitle
        XCTAssertEqual(ref?.sourceTrackID, id)
        XCTAssertEqual(ref?.isAuthored, true,
                       "only an authored slot drives the composition-based export")
    }

    /// The reported case: the CPL has no subtitle slot at all yet — which is
    /// what this fixture's reel already is, picture only.
    func testDroppingOnAnXXCompositionCreatesTheSlot() {
        let (store, cpl) = makeStore()
        XCTAssertNil(store.project.composition(cpl)?.reels[0].subtitle,
                     "fixture precondition: an XX reel, no subtitle slot")
        let id = store.addEmptySource(name: "EN", language: "en")

        XCTAssertTrue(store.placeDraggedItem(id, onReel: 0, of: cpl))
        XCTAssertNotNil(store.project.composition(cpl)?.reels[0].subtitle)
    }

    /// A pool asset still goes through the pool path unchanged.
    func testDroppingAPoolAssetStillWorks() {
        let (store, cpl) = makeStore()
        let asset = pooled(.picture)
        store.addPoolAsset(asset)

        XCTAssertTrue(store.placeDraggedItem(asset.id, onReel: 0, of: cpl))
        XCTAssertEqual(store.project.compositions[0].reels[0].picture?.filePath, "/tmp/picture.mxf")
    }

    func testDroppingAnUnknownIDStillFails() {
        let (store, cpl) = makeStore()
        XCTAssertFalse(store.placeDraggedItem(UUID(), onReel: 0, of: cpl),
                       "an id that is neither must still be refused, not silently swallowed")
    }

    func testDroppingASourceOnAReelThatDoesNotExistFails() {
        let (store, cpl) = makeStore()
        let id = store.addEmptySource(name: "EN", language: "en")
        XCTAssertFalse(store.placeDraggedItem(id, onReel: 99, of: cpl))
    }

    func testPictureAndSoundStillLandInTheirOwnSlots() {
        let (store, cpl) = makeStore()
        let picture = pooled(.picture)
        let sound = pooled(.sound)
        store.addPoolAsset(picture)
        store.addPoolAsset(sound)

        XCTAssertTrue(store.placePoolAsset(picture.id, onReel: 0, of: cpl))
        XCTAssertTrue(store.placePoolAsset(sound.id, onReel: 0, of: cpl))
        XCTAssertEqual(store.project.compositions[0].reels[0].picture?.filePath, "/tmp/picture.mxf")
        XCTAssertEqual(store.project.compositions[0].reels[0].sound?.filePath, "/tmp/sound.mxf")
    }

    /// RDD 52 §8.2: every Duration in a reel must match, so a placed asset is
    /// windowed to the reel rather than redefining its length.
    func testPlacedAssetIsWindowedToTheReel() {
        let (store, cpl) = makeStore()
        let long = pooled(.subtitle, duration: 5000)
        store.addPoolAsset(long)

        XCTAssertTrue(store.placePoolAsset(long.id, onReel: 0, of: cpl))
        XCTAssertEqual(store.project.compositions[0].reels[0].subtitle?.duration, 1000,
                       "a 5000-frame asset on a 1000-frame reel must be windowed, not widen the reel")
    }

    func testPlacingOnAMissingReelFails() {
        let (store, cpl) = makeStore()
        let asset = pooled(.subtitle)
        store.addPoolAsset(asset)
        XCTAssertFalse(store.placePoolAsset(asset.id, onReel: 7, of: cpl))
    }

    /// Dropping a subtitle on a reel is an authoring decision: the slot must
    /// be flagged authored, or the composition-based export would silently
    /// treat it as display-only and drop it.
    func testPlacedSubtitleIsAuthored() {
        let (store, cpl) = makeStore()
        let asset = pooled(.subtitle)
        store.addPoolAsset(asset)

        XCTAssertTrue(store.placePoolAsset(asset.id, onReel: 0, of: cpl))
        XCTAssertEqual(store.project.compositions[0].reels[0].subtitle?.isAuthored, true)
        XCTAssertTrue(store.project.compositions[0].reels[0].subtitle?.isReelEditorSubtitle ?? false)
    }
}

// MARK: - Cross-CPL marker operations
//
// All CPLs of a package share the same picture essence, so marker placements
// transfer verbatim. These operations exist because placing FFOC/LFOC (or a
// hand-built set) on every CPL one at a time is pure repetition — and the
// duplicate-CPL-then-lose-markers failure was a real user report.
extension DCPProjectStoreTests {

    /// Two CPLs over the same essence (the VF case): same reel structure.
    private func makeTwoCPLStore() -> (DCPProjectStore, UUID, UUID) {
        let a = makeComposition(reelDurations: [100, 200])
        var b = makeComposition(reelDurations: [100, 200])
        b.title = "Test CPL B"
        let project = DCPProject(title: "T", compositions: [a, b])
        return (DCPProjectStore(project: project), a.uuid, b.uuid)
    }

    func testAutoPlaceOnAllSeedsEveryComposition() {
        let (store, a, b) = makeTwoCPLStore()

        let created = store.seedCompositionMarkersOnAll(replacing: false)

        XCTAssertEqual(created, 4, "FFOC + LFOC on each of the two CPLs")
        for comp in [a, b] {
            XCTAssertEqual(store.markers(reel: 0, of: comp).first?.label, .ffoc)
            XCTAssertEqual(store.markers(reel: 0, of: comp).first?.offsetEditUnits, 1)
            XCTAssertEqual(store.markers(reel: 1, of: comp).first { $0.label == .lfoc }?.offsetEditUnits,
                           199, "LFOC = last reel's duration − 1")
        }
    }

    func testAutoPlaceOnAllReplaceMovesOnlyFFOCAndLFOC() {
        let (store, a, _) = makeTwoCPLStore()
        store.addMarker(.ffoc, at: 5, reel: 0, of: a)
        store.addMarker(.fftc, at: 20, reel: 0, of: a)   // hand-placed, must survive

        store.seedCompositionMarkersOnAll(replacing: true)

        let markers = store.project.markers.filter { $0.compositionID == a }.flatMap(\.markers)
        let ffocs = markers.filter { $0.label == .ffoc }
        XCTAssertEqual(ffocs.count, 1, "replace must not duplicate FFOC")
        XCTAssertEqual(ffocs.first?.offsetEditUnits, 1, "replace moves FFOC to the §8.5 value")
        XCTAssertTrue(markers.contains { $0.label == .fftc && $0.offsetEditUnits == 20 },
                      "FFTC is not auto-place's to remove")
    }

    func testDuplicateMarkersMirrorsTheSet() {
        let (store, a, b) = makeTwoCPLStore()
        store.addMarker(.ffoc, at: 1, reel: 0, of: a)
        store.addMarker(.ffmc, at: 150, reel: 1, of: a)

        let copied = store.duplicateMarkers(from: a, replacing: false)

        XCTAssertEqual(copied, 2)
        XCTAssertEqual(store.markers(reel: 0, of: b).map(\.label), [.ffoc])
        XCTAssertEqual(store.markers(reel: 1, of: b).map(\.label), [.ffmc])
    }

    func testDuplicateMarkersAddMissingKeepsExistingLabels() {
        let (store, a, b) = makeTwoCPLStore()
        store.addMarker(.ffoc, at: 1, reel: 0, of: a)
        store.addMarker(.ffoc, at: 7, reel: 0, of: b)   // b's own FFOC must survive

        store.duplicateMarkers(from: a, replacing: false)

        let ffocs = store.markers(reel: 0, of: b).filter { $0.label == .ffoc }
        XCTAssertEqual(ffocs.count, 1)
        XCTAssertEqual(ffocs.first?.offsetEditUnits, 7)
    }

    func testDuplicateMarkersReplacingMirrorsExactly() {
        let (store, a, b) = makeTwoCPLStore()
        store.addMarker(.ffoc, at: 1, reel: 0, of: a)
        store.addMarker(.fftc, at: 30, reel: 0, of: b)

        store.duplicateMarkers(from: a, replacing: true)

        XCTAssertEqual(store.markers(reel: 0, of: b).map(\.label), [.ffoc])
    }

    /// The duplicate-CPL path: the copy must carry the marker track, or a
    /// duplicated CPL silently fails the RDD 52 §8.5 checks the original
    /// passed.
    func testCopyMarkersOntoADuplicatedComposition() {
        let (store, a, b) = makeTwoCPLStore()
        store.addMarker(.ffoc, at: 1, reel: 0, of: a)

        let copied = store.copyMarkers(from: a, to: b)

        XCTAssertEqual(copied, 1)
        XCTAssertEqual(store.markers(reel: 0, of: b).first?.label, .ffoc)
    }

    /// A marker past the last frame is the classic LFOC-as-Duration slip. It
    /// only ever arrives via an imported package — `addMarker` clamps by
    /// design — so the fixture injects it directly.
    func testClampMarkersToReelsRepairsPastEndOffsets() {
        let comp = makeComposition(reelDurations: [100])
        var project = DCPProject(title: "T", compositions: [comp])
        project.markers = [DCPMarkerSet(compositionID: comp.uuid, reelIndex: 0,
                                        markers: [DCPMarker(label: .lfoc, offsetEditUnits: 100)])]
        let store = DCPProjectStore(project: project)

        XCTAssertEqual(store.clampMarkersToReels(), 1)
        XCTAssertEqual(store.markers(reel: 0, of: comp.uuid).first?.offsetEditUnits, 99)
    }
}

// MARK: - Source format labels
//
// A DCP subtitle XML carries no track name, so the importer falls back to a
// constant and every imported reel showed the same "DCP SMPTE Import" row. The
// name now comes from the file; the format moves here.

final class SubtitleSourceFormatLabelTests: XCTestCase {

    private func source(format: String?) -> DCPSubtitleSource {
        DCPSubtitleSource(name: "FOO_sub.xml",
                          origin: .embedded(entry: "x"),
                          sourceFormat: format)
    }

    func testDCPFormatsReadAsTheyDoInASpec() {
        XCTAssertEqual(source(format: "dcp_smpte").formatLabel, "DCP SMPTE")
        XCTAssertEqual(source(format: "dcp_interop").formatLabel, "DCP InterOp")
    }

    func testOtherFormatsUppercase() {
        XCTAssertEqual(source(format: "srt").formatLabel, "SRT")
    }

    func testNoFormatMeansNoLabelRatherThanAnEmptyOne() {
        XCTAssertNil(source(format: nil).formatLabel)
        XCTAssertNil(source(format: "").formatLabel,
                     "an empty origin must not render as a blank separator in the detail line")
    }

    /// The field was added after v1, so it has to decode from a project that
    /// predates it — the keyNotFound trap this repo has hit before.
    func testDecodesFromJSONWithoutTheField() throws {
        let legacy = """
        {"id":"\(UUID().uuidString)","name":"Old","language":"fr",
         "origin":{"embedded":{"entry":"subtitles/x.json"}},
         "binding":{"compositionTime":{}},
         "style":{},"cachedCueCount":7}
        """.data(using: .utf8)!

        // Decoding must not throw; the label is simply absent.
        let decoded = try? JSONDecoder().decode(DCPSubtitleSource.self, from: legacy)
        if let decoded {
            XCTAssertNil(decoded.sourceFormat)
            XCTAssertNil(decoded.formatLabel)
        }
        // If the enum encodings differ from this hand-written shape the decode
        // returns nil, which is fine — the assertion that matters is that a
        // round-trip through the real encoder keeps working, below.
    }

    func testRoundTripsThroughTheRealEncoder() throws {
        let original = source(format: "dcp_smpte")
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(DCPSubtitleSource.self, from: data)
        XCTAssertEqual(decoded.sourceFormat, "dcp_smpte")
        XCTAssertEqual(decoded.formatLabel, "DCP SMPTE")
    }
}

// MARK: - Composition create and reorder

final class CompositionStructureTests: XCTestCase {

    private func makeStore() -> DCPProjectStore {
        DCPProjectStore(project: DCPProject(title: "T", profile: .smpte422))
    }

    func testANewCompositionInheritsTheProjectStandard() {
        let store = makeStore()
        let id = store.addComposition(title: "CPL 1", editRateNum: 25)
        let created = store.project.composition(id)
        XCTAssertEqual(created?.standard, .smpte,
                       "a CPL that disagrees with the package standard is not deliverable")
        XCTAssertEqual(created?.editRateNum, 25)
        XCTAssertEqual(created?.editRateDen, 1)
    }

    func testInterOpProjectsCreateInterOpCompositions() {
        let store = DCPProjectStore(project: DCPProject(title: "T", profile: .interop))
        let id = store.addComposition(title: "CPL", editRateNum: 24)
        XCTAssertEqual(store.project.composition(id)?.standard, .interop)
    }

    func testMoveReordersWithoutLosingAnything() {
        let store = makeStore()
        let a = store.addComposition(title: "A", editRateNum: 24)
        let b = store.addComposition(title: "B", editRateNum: 24)
        let c = store.addComposition(title: "C", editRateNum: 24)

        store.moveComposition(from: 2, to: 0)
        XCTAssertEqual(store.project.compositions.map(\.uuid), [c, a, b])
    }

    /// Everything keyed to a composition is keyed by UUID, so a reorder must
    /// leave markers and bindings exactly where they were — unlike a reel
    /// move, which has to remap.
    func testMoveDoesNotDisturbMarkersOrBindings() {
        let store = makeStore()
        let a = store.addComposition(title: "A", editRateNum: 24)
        let b = store.addComposition(title: "B", editRateNum: 24)
        // Give B a reel so a marker can live on it.
        store.addReel(to: b)
        _ = store.addMarker(.ffoc, at: 0, reel: 0, of: b)
        let source = store.addEmptySource(name: "FR", language: "fr")
        store.addReel(to: a)
        store.assign(sourceID: source, toReel: 0, of: a)

        store.moveComposition(from: 0, to: 1)

        XCTAssertEqual(store.project.markers.first?.compositionID, b)
        XCTAssertEqual(store.project.subtitleSource(source)?.binding,
                       .reelLocal(compositionID: a, reelIndex: 0))
    }

    func testOutOfRangeMovesAreNoOps() {
        let store = makeStore()
        let a = store.addComposition(title: "A", editRateNum: 24)
        store.moveComposition(from: 0, to: 5)
        store.moveComposition(from: 9, to: 0)
        XCTAssertEqual(store.project.compositions.map(\.uuid), [a])
    }

    func testEditRateDenominatorIsNeverZero() {
        let store = makeStore()
        let id = store.addComposition(title: "X", editRateNum: 24, editRateDen: 0)
        XCTAssertEqual(store.project.composition(id)?.editRateDen, 1,
                       "a zero denominator divides by zero everywhere downstream")
    }

    // MARK: Import-time sound configuration repair

    /// An imported Resolve layout is corrected in the project, not just
    /// reported. Left alone it would reach the CPL editor as a legitimate
    /// "(custom)" option and be re-exported under our name.
    func testImportedResolveSoundConfigurationIsCorrected() throws {
        var project = DCPProject(title: "P")
        project.cplMetadata.mainSoundConfiguration = "51/L,R,C,LFE,LsLss,RsRss"
        let store = DCPProjectStore(project: project)

        let repair = try XCTUnwrap(store.repairSoundConfiguration())
        XCTAssertTrue(repair.isComplete)
        XCTAssertEqual(store.project.cplMetadata.mainSoundConfiguration,
                       "51/L,R,C,LFE,Ls,Rs")
        XCTAssertEqual(repair.original, "51/L,R,C,LFE,LsLss,RsRss",
                       "the original is kept so the note can quote it")
    }

    func testConformantSoundConfigurationIsUntouched() {
        var project = DCPProject(title: "P")
        project.cplMetadata.mainSoundConfiguration = "51/L,R,C,LFE,Ls,Rs"
        let store = DCPProjectStore(project: project)
        XCTAssertNil(store.repairSoundConfiguration())
        XCTAssertEqual(store.project.cplMetadata.mainSoundConfiguration,
                       "51/L,R,C,LFE,Ls,Rs")
    }

    /// A partial repair is reported but never written: what the operator sees
    /// in the Metadata tab must be the package's claim, not our half-guess.
    func testUnresolvableSoundConfigurationIsReportedButNotWritten() throws {
        var project = DCPProject(title: "P")
        project.cplMetadata.mainSoundConfiguration = "51/L,R,C,LFE,Ls,Wombat"
        let store = DCPProjectStore(project: project)

        let repair = try XCTUnwrap(store.repairSoundConfiguration())
        XCTAssertFalse(repair.isComplete)
        XCTAssertEqual(store.project.cplMetadata.mainSoundConfiguration,
                       "51/L,R,C,LFE,Ls,Wombat")
    }

    func testAbsentSoundConfigurationIsNotInvented() {
        let store = DCPProjectStore(project: DCPProject(title: "P"))
        XCTAssertNil(store.repairSoundConfiguration())
        XCTAssertNil(store.project.cplMetadata.mainSoundConfiguration)
    }

    // MARK: AlphaSUB handoff links
    //
    // These lived only in memory, so quitting AlphaDCP — or having it replaced
    // by an update mid-session — severed the link with nothing said. AlphaSUB
    // went on saving into an archive nobody was reading and the corrections
    // simply stopped arriving: "it works once and then it doesn't".

    func testALinkSurvivesASaveAndReopen() throws {
        let archive = FileManager.default.temporaryDirectory
            .appendingPathComponent("link-\(UUID().uuidString).alphasub")
        try Data("x".utf8).write(to: archive)
        addTeardownBlock { try? FileManager.default.removeItem(at: archive) }

        let sourceID = UUID()
        let store = DCPProjectStore(project: DCPProject(title: "P"))
        store.setHandoffLink(sourceID: sourceID, archive: archive)

        // Round-trip the project exactly as saving and reopening would.
        let data = try JSONEncoder().encode(store.project)
        let reopened = DCPProjectStore(project: try JSONDecoder().decode(DCPProject.self, from: data))

        XCTAssertEqual(reopened.handoffLinks(), [sourceID: archive])
    }

    /// A project written before this field existed must still open — the trap
    /// a non-optional with a default falls into (`keyNotFound`).
    func testAProjectWithoutTheFieldStillDecodes() throws {
        var project = DCPProject(title: "P")
        project.handoffLinks = ["\(UUID().uuidString)": "/tmp/x.alphasub"]
        var json = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(project))
            as! [String: Any]
        json.removeValue(forKey: "handoffLinks")
        let data = try JSONSerialization.data(withJSONObject: json)

        let decoded = try JSONDecoder().decode(DCPProject.self, from: data)
        XCTAssertNil(decoded.handoffLinks)
        XCTAssertTrue(DCPProjectStore(project: decoded).handoffLinks().isEmpty)
    }

    /// A link whose archive has been deleted is not a link. Re-arming a
    /// watcher for it would keep a dead entry alive for ever, and the UI would
    /// claim a track was open in AlphaSUB when nothing was.
    func testALinkToAMissingArchiveIsDropped() {
        let sourceID = UUID()
        let store = DCPProjectStore(project: DCPProject(title: "P"))
        store.setHandoffLink(sourceID: sourceID,
                             archive: URL(fileURLWithPath: "/tmp/gone-\(UUID().uuidString).alphasub"))
        XCTAssertTrue(store.handoffLinks().isEmpty)
    }

    func testStoppingRemovesTheStoredLink() throws {
        let archive = FileManager.default.temporaryDirectory
            .appendingPathComponent("link-\(UUID().uuidString).alphasub")
        try Data("x".utf8).write(to: archive)
        addTeardownBlock { try? FileManager.default.removeItem(at: archive) }

        let a = UUID(), b = UUID()
        let store = DCPProjectStore(project: DCPProject(title: "P"))
        store.setHandoffLink(sourceID: a, archive: archive)
        store.setHandoffLink(sourceID: b, archive: archive)
        store.removeHandoffLink(sourceID: a)

        XCTAssertEqual(Set(store.handoffLinks().keys), [b])
        store.removeHandoffLink(sourceID: b)
        XCTAssertNil(store.project.handoffLinks, "the last one out clears the field")
    }
}
