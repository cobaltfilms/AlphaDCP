import XCTest
import AlphaSubDCPRead
@testable import AlphaDCPKit

/// Reels as timeline ranges.
///
/// The arithmetic is easy; the risk is entirely in what a reel edit *implies*.
/// Two properties are load-bearing and neither fails loudly if broken:
///
///   * a split produces two windows over ONE file, so both halves must keep the
///     same asset UUID — different UUIDs would claim two track files exist;
///   * a merge is only expressible as one window if the segments are genuinely
///     adjacent, so a gap must be refused rather than papered over.
final class DCPReelEditingTests: XCTestCase {

    // MARK: Fixtures

    /// One asset UUID shared across reels, as if a single MXF spans the whole
    /// composition — the case where cut and merge are actually meaningful.
    private let pictureUUID = UUID()
    private let soundUUID = UUID()

    private func asset(_ kind: DCPAssetKind, uuid: UUID,
                       entry: Int, duration: Int, intrinsic: Int = 10_000) -> DCPAssetRef {
        var ref = DCPAssetRef(uuid: uuid, kind: kind, editRateNum: 24,
                              intrinsicDuration: intrinsic,
                              entryPoint: entry, duration: duration)
        ref.filePath = "/tmp/\(kind.rawValue).mxf"
        return ref
    }

    /// Reels tiling one file end to end: [0..1000), [1000..1500), [1500..2000).
    private func contiguousReels() -> [DCPReel] {
        [(0, 1000), (1000, 500), (1500, 500)].map { entry, duration in
            DCPReel(uuid: UUID(),
                    picture: asset(.picture, uuid: pictureUUID, entry: entry, duration: duration),
                    sound: asset(.sound, uuid: soundUUID, entry: entry, duration: duration))
        }
    }

    // MARK: Cut

    func testCutSplitsAtTheRightPoint() throws {
        let outcome = try DCPReelEditing.cut(contiguousReels(), atCompositionOffset: 400)

        XCTAssertEqual(outcome.reels.count, 4)
        XCTAssertEqual(outcome.reels[0].durationEditUnits, 400)
        XCTAssertEqual(outcome.reels[1].durationEditUnits, 600)
        XCTAssertEqual(outcome.reels[2].durationEditUnits, 500, "later reels untouched")
    }

    /// Two windows over one file, not two files.
    func testBothHalvesKeepTheSameAssetUUID() throws {
        let outcome = try DCPReelEditing.cut(contiguousReels(), atCompositionOffset: 400)
        XCTAssertEqual(outcome.reels[0].picture?.uuid, pictureUUID)
        XCTAssertEqual(outcome.reels[1].picture?.uuid, pictureUUID)
        XCTAssertEqual(outcome.reels[0].sound?.uuid, soundUUID)
        XCTAssertEqual(outcome.reels[1].sound?.uuid, soundUUID)
    }

    func testCutAdvancesTheEntryPointOfTheSecondHalf() throws {
        let outcome = try DCPReelEditing.cut(contiguousReels(), atCompositionOffset: 400)
        XCTAssertEqual(outcome.reels[0].picture?.entryPoint, 0)
        XCTAssertEqual(outcome.reels[1].picture?.entryPoint, 400)
    }

    /// `intrinsicDuration` describes the FILE, not the window, so a cut must
    /// leave it alone — shrinking it would claim the media got shorter.
    func testCutLeavesIntrinsicDurationAlone() throws {
        let outcome = try DCPReelEditing.cut(contiguousReels(), atCompositionOffset: 400)
        XCTAssertEqual(outcome.reels[0].picture?.intrinsicDuration, 10_000)
        XCTAssertEqual(outcome.reels[1].picture?.intrinsicDuration, 10_000)
    }

    /// RDD 52 §8.2: every Duration inside a reel must be equal. Cutting all
    /// slots at one offset is what makes that true by construction.
    func testAllTracksAreCutAtTheSamePoint() throws {
        let outcome = try DCPReelEditing.cut(contiguousReels(), atCompositionOffset: 400)
        for reel in outcome.reels {
            if let picture = reel.picture, let sound = reel.sound {
                XCTAssertEqual(picture.duration, sound.duration,
                               "picture and sound must stay the same length")
            }
        }
    }

    func testCutOnABoundaryIsRefused() {
        XCTAssertThrowsError(try DCPReelEditing.cut(contiguousReels(), atCompositionOffset: 1000)) {
            XCTAssertEqual($0 as? DCPReelEditing.EditError, .cutOnBoundary)
        }
    }

    func testCutBeyondTheEndIsRefused() {
        XCTAssertThrowsError(try DCPReelEditing.cut(contiguousReels(), atCompositionOffset: 99_999))
    }

    func testCutShiftsLaterIndices() throws {
        let outcome = try DCPReelEditing.cut(contiguousReels(), atCompositionOffset: 400)
        XCTAssertEqual(outcome.indexMap.newIndex(for: 0), 0)
        XCTAssertEqual(outcome.indexMap.newIndex(for: 1), 2, "reel 1 is now reel 2")
        XCTAssertEqual(outcome.indexMap.newIndex(for: 2), 3)
    }

    // MARK: Merge

    func testMergeJoinsContiguousReels() throws {
        let outcome = try DCPReelEditing.merge(contiguousReels(), indices: [1, 2])

        XCTAssertEqual(outcome.reels.count, 2)
        XCTAssertEqual(outcome.reels[1].durationEditUnits, 1000, "500 + 500")
        XCTAssertEqual(outcome.reels[1].picture?.entryPoint, 1000, "starts where the first did")
    }

    /// The refusal that matters. Segments that do not butt up against each
    /// other cannot be one window; producing one anyway would make the picture
    /// jump mid-reel, and the package would still validate.
    func testMergeRefusesAGap() {
        var reels = contiguousReels()
        reels[2].picture?.entryPoint = 1600     // 100-frame gap after reel 1
        reels[2].sound?.entryPoint = 1600

        XCTAssertThrowsError(try DCPReelEditing.merge(reels, indices: [1, 2])) { error in
            guard case .assetsNotContiguous(let kind, _) = error as? DCPReelEditing.EditError else {
                return XCTFail("expected assetsNotContiguous, got \(error)")
            }
            XCTAssertEqual(kind, .picture)
        }
    }

    func testMergeRefusesDifferentFiles() {
        var reels = contiguousReels()
        reels[2].picture?.uuid = UUID()         // a different track file

        XCTAssertThrowsError(try DCPReelEditing.merge(reels, indices: [1, 2])) { error in
            guard case .assetsNotContiguous(_, let reason) = error as? DCPReelEditing.EditError else {
                return XCTFail("expected assetsNotContiguous, got \(error)")
            }
            XCTAssertTrue(reason.contains("different"), reason)
        }
    }

    /// A merged reel cannot have sound that stops halfway through.
    func testMergeRefusesATrackMismatch() {
        var reels = contiguousReels()
        reels[2].sound = nil

        XCTAssertThrowsError(try DCPReelEditing.merge(reels, indices: [1, 2])) {
            XCTAssertEqual($0 as? DCPReelEditing.EditError, .trackMismatch(kind: .sound))
        }
    }

    func testMergeRefusesNonConsecutiveReels() {
        XCTAssertThrowsError(try DCPReelEditing.merge(contiguousReels(), indices: [0, 2])) {
            XCTAssertEqual($0 as? DCPReelEditing.EditError, .reelsNotConsecutive)
        }
    }

    func testMergeNeedsTwoReels() {
        XCTAssertThrowsError(try DCPReelEditing.merge(contiguousReels(), indices: [1])) {
            XCTAssertEqual($0 as? DCPReelEditing.EditError, .needAtLeastTwoReelsToMerge)
        }
    }

    /// A reel that disappears into a merge maps onto the survivor, so anything
    /// attached to it follows rather than vanishing.
    func testMergeMapsTheAbsorbedReelOntoTheSurvivor() throws {
        let outcome = try DCPReelEditing.merge(contiguousReels(), indices: [1, 2])
        XCTAssertEqual(outcome.indexMap.newIndex(for: 0), 0)
        XCTAssertEqual(outcome.indexMap.newIndex(for: 1), 1)
        XCTAssertEqual(outcome.indexMap.newIndex(for: 2), 1, "absorbed into reel 1")
    }

    func testMergeabilityMatchesMerge() {
        var reels = contiguousReels()
        XCTAssertNil(DCPReelEditing.mergeability(reels, indices: [1, 2]))
        reels[2].picture?.entryPoint = 1600
        XCTAssertNotNil(DCPReelEditing.mergeability(reels, indices: [1, 2]))
    }

    // MARK: Move

    func testMoveReordersReels() throws {
        let reels = contiguousReels()
        let outcome = try DCPReelEditing.move(reels, from: 2, to: 0)
        XCTAssertEqual(outcome.reels[0].uuid, reels[2].uuid)
        XCTAssertEqual(outcome.reels[1].uuid, reels[0].uuid)
    }

    /// Moving changes playback order without touching essence — that is the
    /// point. Each reel keeps its own window into the file.
    func testMoveLeavesWindowsAlone() throws {
        let reels = contiguousReels()
        let outcome = try DCPReelEditing.move(reels, from: 2, to: 0)
        XCTAssertEqual(outcome.reels[0].picture?.entryPoint, 1500)
        XCTAssertEqual(outcome.reels[0].picture?.duration, 500)
    }

    func testMoveForwardsRemapsCorrectly() throws {
        let outcome = try DCPReelEditing.move(contiguousReels(), from: 0, to: 2)
        XCTAssertEqual(outcome.indexMap.newIndex(for: 0), 2)
        XCTAssertEqual(outcome.indexMap.newIndex(for: 1), 0)
        XCTAssertEqual(outcome.indexMap.newIndex(for: 2), 1)
    }

    func testMoveBackwardsRemapsCorrectly() throws {
        let outcome = try DCPReelEditing.move(contiguousReels(), from: 2, to: 0)
        XCTAssertEqual(outcome.indexMap.newIndex(for: 2), 0)
        XCTAssertEqual(outcome.indexMap.newIndex(for: 0), 1)
        XCTAssertEqual(outcome.indexMap.newIndex(for: 1), 2)
    }

    func testMoveToSamePositionIsIdentity() throws {
        let outcome = try DCPReelEditing.move(contiguousReels(), from: 1, to: 1)
        XCTAssertEqual(outcome.indexMap, .identity(count: 3))
    }

    func testMoveOutOfRangeIsRefused() {
        XCTAssertThrowsError(try DCPReelEditing.move(contiguousReels(), from: 0, to: 9))
        XCTAssertThrowsError(try DCPReelEditing.move(contiguousReels(), from: 9, to: 0))
    }

    // MARK: Round trips

    /// Cutting and re-merging must land back where it started — the strongest
    /// single statement that the two operations agree about what a window is.
    func testCutThenMergeRestoresTheOriginal() throws {
        let original = contiguousReels()
        let cut = try DCPReelEditing.cut(original, atCompositionOffset: 400)
        let merged = try DCPReelEditing.merge(cut.reels, indices: [0, 1])

        XCTAssertEqual(merged.reels.count, original.count)
        XCTAssertEqual(merged.reels[0].durationEditUnits, original[0].durationEditUnits)
        XCTAssertEqual(merged.reels[0].picture?.entryPoint, original[0].picture?.entryPoint)
        XCTAssertEqual(merged.reels[0].picture?.duration, original[0].picture?.duration)
    }

    func testTotalDurationIsInvariantUnderEveryOperation() throws {
        let original = contiguousReels()
        let total = original.reduce(0) { $0 + $1.durationEditUnits }

        let cut = try DCPReelEditing.cut(original, atCompositionOffset: 400)
        XCTAssertEqual(cut.reels.reduce(0) { $0 + $1.durationEditUnits }, total)

        let merged = try DCPReelEditing.merge(original, indices: [1, 2])
        XCTAssertEqual(merged.reels.reduce(0) { $0 + $1.durationEditUnits }, total)

        let moved = try DCPReelEditing.move(original, from: 0, to: 2)
        XCTAssertEqual(moved.reels.reduce(0) { $0 + $1.durationEditUnits }, total)
    }

    // MARK: Queries

    func testBoundariesAreCumulative() {
        XCTAssertEqual(DCPReelEditing.boundaries(contiguousReels()), [0, 1000, 1500])
    }

    func testReelIndexAtOffset() {
        let reels = contiguousReels()
        XCTAssertEqual(DCPReelEditing.reelIndex(reels, atCompositionOffset: 0), 0)
        XCTAssertEqual(DCPReelEditing.reelIndex(reels, atCompositionOffset: 999), 0)
        XCTAssertEqual(DCPReelEditing.reelIndex(reels, atCompositionOffset: 1000), 1)
        XCTAssertEqual(DCPReelEditing.reelIndex(reels, atCompositionOffset: 1999), 2)
        XCTAssertNil(DCPReelEditing.reelIndex(reels, atCompositionOffset: 2000))
    }
}

// MARK: - Add / remove / duplicate / clear
//
// These four all shift reel indices, and markers and subtitle bindings are
// keyed BY index. The remap is the whole risk; the reel array itself is easy.

final class ReelAddRemoveDuplicateTests: XCTestCase {

    private func reels(_ n: Int) -> [DCPReel] {
        (0..<n).map { i in
            var reel = DCPReel(uuid: UUID())
            reel.picture = DCPAssetRef(uuid: UUID(), kind: .picture,
                                       editRateNum: 24, editRateDen: 1,
                                       intrinsicDuration: 100 * (i + 1),
                                       entryPoint: 0, duration: 100 * (i + 1))
            return reel
        }
    }

    // MARK: append

    func testAppendEmptyLeavesEveryExistingIndexAlone() {
        let outcome = DCPReelEditing.appendEmpty(reels(3))
        XCTAssertEqual(outcome.reels.count, 4)
        XCTAssertNil(outcome.reels[3].picture, "the appended reel must be empty")
        for old in 0..<3 {
            XCTAssertEqual(outcome.indexMap.newIndex(for: old), old)
        }
    }

    // MARK: remove

    func testRemoveShiftsEverythingAfterItEarlier() throws {
        let outcome = try DCPReelEditing.remove(reels(4), at: 1)
        XCTAssertEqual(outcome.reels.count, 3)
        XCTAssertEqual(outcome.indexMap.newIndex(for: 0), 0)
        XCTAssertNil(outcome.indexMap.newIndex(for: 1), "the removed reel maps to nothing")
        XCTAssertEqual(outcome.indexMap.newIndex(for: 2), 1)
        XCTAssertEqual(outcome.indexMap.newIndex(for: 3), 2)
    }

    func testRemoveKeepsTheRightReels() throws {
        let original = reels(3)
        let outcome = try DCPReelEditing.remove(original, at: 0)
        XCTAssertEqual(outcome.reels.map(\.uuid), [original[1].uuid, original[2].uuid])
    }

    func testRemoveOutOfRangeThrows() {
        XCTAssertThrowsError(try DCPReelEditing.remove(reels(2), at: 5))
    }

    // MARK: duplicate

    func testDuplicateInsertsAfterAndShiftsTheRest() throws {
        let outcome = try DCPReelEditing.duplicate(reels(3), at: 0)
        XCTAssertEqual(outcome.reels.count, 4)
        XCTAssertEqual(outcome.indexMap.newIndex(for: 0), 0)
        XCTAssertEqual(outcome.indexMap.newIndex(for: 1), 2, "reel 1 is pushed past the copy")
        XCTAssertEqual(outcome.indexMap.newIndex(for: 2), 3)
    }

    func testDuplicateGivesTheCopyAFreshReelIDButTheSameAssets() throws {
        let original = reels(2)
        let outcome = try DCPReelEditing.duplicate(original, at: 1)
        let copy = outcome.reels[2]
        XCTAssertNotEqual(copy.uuid, original[1].uuid, "two reels sharing a UUID is an invalid CPL")
        XCTAssertEqual(copy.picture?.uuid, original[1].picture?.uuid,
                       "the copy must reference the same essence — that is what makes it cheap")
        XCTAssertEqual(copy.durationEditUnits, original[1].durationEditUnits)
    }

    func testDuplicatingTheLastReelAppends() throws {
        let outcome = try DCPReelEditing.duplicate(reels(2), at: 1)
        XCTAssertEqual(outcome.reels.count, 3)
        XCTAssertEqual(outcome.indexMap.newIndex(for: 1), 1)
    }

    // MARK: clear

    func testClearEmptiesOnlyTheNamedSlot() throws {
        var input = reels(1)
        input[0].sound = DCPAssetRef(uuid: UUID(), kind: .sound,
                                     editRateNum: 24, editRateDen: 1,
                                     intrinsicDuration: 100, entryPoint: 0, duration: 100)
        let outcome = try DCPReelEditing.clear(input, at: 0, kind: .picture)
        XCTAssertNil(outcome.reels[0].picture)
        XCTAssertNotNil(outcome.reels[0].sound, "clearing picture must not touch sound")
    }
}

// MARK: - The remap, through the store
//
// The operations above are pure; these prove the document actually follows.

final class ReelStructuralRemapTests: XCTestCase {

    private func makeStore(reelCount: Int) -> (DCPProjectStore, UUID) {
        var composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "CPL")
        composition.editRateNum = 24
        composition.editRateDen = 1
        composition.reels = (0..<reelCount).map { _ in
            var reel = DCPReel(uuid: UUID())
            reel.picture = DCPAssetRef(uuid: UUID(), kind: .picture,
                                       editRateNum: 24, editRateDen: 1,
                                       intrinsicDuration: 240, entryPoint: 0, duration: 240)
            return reel
        }
        return (DCPProjectStore(project: DCPProject(title: "T", compositions: [composition])),
                composition.uuid)
    }

    func testRemovingAReelMovesMarkersOnLaterReelsDown() {
        let (store, cpl) = makeStore(reelCount: 3)
        _ = store.addMarker(.ffoc, at: 0, reel: 2, of: cpl)

        XCTAssertNil(store.removeReel(0, of: cpl))
        XCTAssertEqual(store.project.markers.first?.reelIndex, 1,
                       "a marker on reel 2 must follow it to reel 1, not stay put")
    }

    func testRemovingAReelDropsItsOwnMarkers() {
        let (store, cpl) = makeStore(reelCount: 2)
        _ = store.addMarker(.ffoc, at: 0, reel: 1, of: cpl)

        XCTAssertNil(store.removeReel(1, of: cpl))
        XCTAssertTrue(store.project.markers.isEmpty)
    }

    func testRemovingAReelDegradesASubtitleBoundToIt() {
        let (store, cpl) = makeStore(reelCount: 2)
        let source = store.addEmptySource(name: "FR", language: "fr")
        store.assign(sourceID: source, toReel: 1, of: cpl)

        XCTAssertNil(store.removeReel(1, of: cpl))
        XCTAssertEqual(store.project.subtitleSource(source)?.binding, .compositionTime,
                       "a binding to a reel that no longer exists must degrade, not dangle")
    }

    func testDuplicatingAReelPushesLaterMarkersLater() {
        let (store, cpl) = makeStore(reelCount: 3)
        _ = store.addMarker(.ffoc, at: 0, reel: 2, of: cpl)

        XCTAssertNil(store.duplicateReel(0, of: cpl))
        XCTAssertEqual(store.project.markers.first?.reelIndex, 3,
                       "duplicating reel 0 shifts everything after it one later")
    }

    /// The mirror case: a marker on the duplicated reel itself must stay with
    /// the original and must NOT be cloned into the copy. Cloning would invent
    /// a second FFEC the user never placed, and RDD 52 §8.5 counts them.
    func testDuplicatingDoesNotCloneTheReelsOwnMarkers() {
        let (store, cpl) = makeStore(reelCount: 2)
        _ = store.addMarker(.ffec, at: 0, reel: 0, of: cpl)

        XCTAssertNil(store.duplicateReel(0, of: cpl))
        let sets = store.project.markers.filter { $0.compositionID == cpl }
        XCTAssertEqual(sets.count, 1, "the copy must not inherit the original's markers")
        XCTAssertEqual(sets.first?.reelIndex, 0)
    }

    func testAddingAReelDisturbsNothing() {
        let (store, cpl) = makeStore(reelCount: 2)
        _ = store.addMarker(.ffoc, at: 0, reel: 1, of: cpl)
        let source = store.addEmptySource(name: "FR", language: "fr")
        store.assign(sourceID: source, toReel: 1, of: cpl)

        XCTAssertNil(store.addReel(to: cpl))
        XCTAssertEqual(store.project.compositions[0].reels.count, 3)
        XCTAssertEqual(store.project.markers.first?.reelIndex, 1)
        XCTAssertEqual(store.project.subtitleSource(source)?.binding,
                       .reelLocal(compositionID: cpl, reelIndex: 1))
    }

    func testClearingPictureLeavesTheReelInPlace() {
        let (store, cpl) = makeStore(reelCount: 2)
        _ = store.addMarker(.ffoc, at: 0, reel: 1, of: cpl)

        XCTAssertNil(store.clearAsset(.picture, onReel: 0, of: cpl))
        XCTAssertNil(store.project.compositions[0].reels[0].picture)
        XCTAssertEqual(store.project.compositions[0].reels.count, 2)
        XCTAssertEqual(store.project.markers.first?.reelIndex, 1, "clearing a slot must not reindex")
    }
}
