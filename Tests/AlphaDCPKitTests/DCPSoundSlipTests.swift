import XCTest
import AlphaSubCore
import AlphaSubDCPNaming
import AlphaSubDCPRead
@testable import AlphaDCPKit

/// The sound slid under the picture: one number per reel — the sound's entry
/// point — inside what its file holds. Picture, markers and subtitles stay.
final class DCPSoundSlipTests: XCTestCase {

    /// One reel per duration over ONE picture file and ONE sound file laid end
    /// to end, the sound file `handle` frames longer at each end than what the
    /// reels play (a master with its leader and tail still in the file).
    private func makeStore(_ durations: [Int], handle: Int = 0) -> (DCPProjectStore, UUID) {
        let picture = UUID(), sound = UUID()
        let total = durations.reduce(0, +)
        var entry = 0
        let reels = durations.map { d -> DCPReel in
            defer { entry += d }
            return DCPReel(picture: DCPAssetRef(uuid: picture, kind: .picture, editRateNum: 24,
                                                intrinsicDuration: total, entryPoint: entry, duration: d),
                           sound: DCPAssetRef(uuid: sound, kind: .sound, editRateNum: 24,
                                              intrinsicDuration: total + 2 * handle,
                                              entryPoint: entry + handle, duration: d))
        }
        let comp = DCPComposition(uuid: UUID(), standard: .smpte, title: "T", reels: reels)
        return (DCPProjectStore(project: DCPProject(title: "T", compositions: [comp])), comp.uuid)
    }

    private func reels(_ store: DCPProjectStore, _ comp: UUID) -> [DCPReel] {
        store.project.composition(comp)?.reels ?? []
    }
    private func soundEntries(_ store: DCPProjectStore, _ comp: UUID) -> [Int?] {
        reels(store, comp).map { $0.sound?.entryPoint }
    }
    private func pictureEntries(_ store: DCPProjectStore, _ comp: UUID) -> [Int?] {
        reels(store, comp).map { $0.picture?.entryPoint }
    }

    // MARK: The whole track

    /// Later under the picture = the window starts earlier in the file.
    func testLaterMovesTheWindowBackInItsFileAndLeavesThePicture() throws {
        let (store, comp) = makeStore([1000], handle: 48)
        let report = try XCTUnwrap(store.slipSound(later: 3, of: comp))
        XCTAssertEqual(report.applied, 3)
        XCTAssertEqual(report.reelsMoved, 1)
        XCTAssertEqual(soundEntries(store, comp), [45])
        XCTAssertEqual(pictureEntries(store, comp), [0])
        XCTAssertEqual(reels(store, comp).map(\.durationEditUnits), [1000])
        XCTAssertEqual(reels(store, comp).first?.sound?.duration, 1000)
        XCTAssertEqual(report.roomLater, 45)
        XCTAssertEqual(report.roomEarlier, 51)
    }

    func testEarlierMovesTheWindowOnInItsFile() throws {
        let (store, comp) = makeStore([1000], handle: 48)
        let report = try XCTUnwrap(store.slipSound(later: -5, of: comp))
        XCTAssertEqual(report.applied, -5)
        XCTAssertEqual(soundEntries(store, comp), [53])
    }

    /// Every reel moves by the same amount, so the reels stay in step.
    func testEveryReelMovesByTheSameAmount() throws {
        let (store, comp) = makeStore([300, 200, 500], handle: 10)
        let report = try XCTUnwrap(store.slipSound(later: 4, of: comp))
        XCTAssertEqual(report.applied, 4)
        XCTAssertEqual(report.reelsMoved, 3)
        XCTAssertEqual(soundEntries(store, comp), [6, 306, 506])
    }

    /// The file is never padded: the slip stops where the file does.
    func testTheSlipIsCutDownToWhatTheFileHolds() throws {
        let (store, comp) = makeStore([1000], handle: 2)
        let report = try XCTUnwrap(store.slipSound(later: 5, of: comp))
        XCTAssertEqual(report.requested, 5)
        XCTAssertEqual(report.applied, 2)
        XCTAssertEqual(soundEntries(store, comp), [0])
        XCTAssertEqual(report.roomLater, 0)
    }

    /// A reel whose sound file is exactly the reel: nothing to slide in.
    func testWithNoSpareFramesNothingMoves() throws {
        let (store, comp) = makeStore([1000])
        let before = store.project
        let report = try XCTUnwrap(store.slipSound(later: 1, of: comp))
        XCTAssertEqual(report.applied, 0)
        XCTAssertEqual(report.reelsMoved, 0)
        XCTAssertEqual(store.project, before)
        XCTAssertEqual(try XCTUnwrap(store.slipSound(later: -1, of: comp)).applied, 0)
    }

    func testZeroFramesAndACompositionWithoutSound() throws {
        let (store, comp) = makeStore([1000], handle: 5)
        XCTAssertEqual(try XCTUnwrap(store.slipSound(later: 0, of: comp)).applied, 0)
        XCTAssertNil(store.slipSound(later: 1, of: UUID()))
        var silent = DCPComposition(uuid: UUID(), standard: .smpte, title: "S", reels: [
            DCPReel(picture: DCPAssetRef(kind: .picture, editRateNum: 24, intrinsicDuration: 100,
                                         entryPoint: 0, duration: 100))])
        silent.title = "S"
        let other = DCPProjectStore(project: DCPProject(title: "S", compositions: [silent]))
        XCTAssertNil(other.slipSound(later: 1, of: silent.uuid))
    }

    // MARK: Some reels

    func testOnlyTheReelsAskedForMove() throws {
        let (store, comp) = makeStore([300, 200, 500], handle: 10)
        let report = try XCTUnwrap(store.slipSound(later: -2, reels: [1], of: comp))
        XCTAssertEqual(report.reelsMoved, 1)
        XCTAssertEqual(soundEntries(store, comp), [10, 312, 510])
    }

    /// The leader cut off (⌘B, ⌫): its frames are still in the sound file, so
    /// the sound of the film can come later by up to that much.
    func testAfterTheLeaderIsDeletedItsFramesAreRoomForTheSound() throws {
        let (store, comp) = makeStore([1000])
        XCTAssertNil(store.cutReel(atCompositionOffset: 240, of: comp))
        _ = try XCTUnwrap(store.deleteReels([0], of: comp))
        // The file ends with the film: earlier is not possible yet.
        XCTAssertEqual(try XCTUnwrap(store.slipSound(later: -1, of: comp)).applied, 0)
        let report = try XCTUnwrap(store.slipSound(later: 2, of: comp))
        XCTAssertEqual(report.applied, 2)
        XCTAssertEqual(soundEntries(store, comp), [238])
        XCTAssertEqual(pictureEntries(store, comp), [240])
        XCTAssertEqual(report.roomLater, 238)
        XCTAssertEqual(report.roomEarlier, 2, "the two frames it has just moved back by")
    }

    // MARK: From the playhead on

    func testFromAPointInsideAReelTheReelIsCutThereAndWhatFollowsMoves() throws {
        let (store, comp) = makeStore([1000], handle: 10)
        let report = try XCTUnwrap(store.slipSound(later: 3, fromCompositionOffset: 400, of: comp))
        XCTAssertEqual(report.applied, 3)
        XCTAssertTrue(report.cutFirst)
        XCTAssertEqual(reels(store, comp).map(\.durationEditUnits), [400, 600])
        XCTAssertEqual(soundEntries(store, comp), [10, 407])
        XCTAssertEqual(pictureEntries(store, comp), [0, 400], "the picture runs on unbroken")
    }

    func testFromAReelBoundaryNothingIsCut() throws {
        let (store, comp) = makeStore([300, 200, 500], handle: 10)
        let report = try XCTUnwrap(store.slipSound(later: -4, fromCompositionOffset: 300, of: comp))
        XCTAssertFalse(report.cutFirst)
        XCTAssertEqual(report.reelsMoved, 2)
        XCTAssertEqual(reels(store, comp).count, 3)
        XCTAssertEqual(soundEntries(store, comp), [10, 314, 514])
    }

    func testFromZeroIsTheWholeTrack() throws {
        let (store, comp) = makeStore([300, 200], handle: 10)
        let report = try XCTUnwrap(store.slipSound(later: 1, fromCompositionOffset: 0, of: comp))
        XCTAssertEqual(report.reelsMoved, 2)
        XCTAssertFalse(report.cutFirst)
    }

    /// The sound cannot move: the reel is not cut either.
    func testWhenTheSoundCannotMoveTheReelIsNotCut() throws {
        let (store, comp) = makeStore([1000])
        let before = store.project
        let report = try XCTUnwrap(store.slipSound(later: -3, fromCompositionOffset: 400, of: comp))
        XCTAssertEqual(report.applied, 0)
        XCTAssertFalse(report.cutFirst)
        XCTAssertEqual(store.project, before)
    }

    func testPastTheEndThereIsNothingToSlip() {
        let (store, comp) = makeStore([1000], handle: 10)
        XCTAssertNil(store.slipSound(later: 1, fromCompositionOffset: 1000, of: comp))
    }

    /// The cut made on the way moves the markers after it onto the new reel,
    /// as any cut does.
    func testMarkersAfterThePointFollowTheirFrameOntoTheNewReel() throws {
        let (store, comp) = makeStore([1000], handle: 10)
        _ = store.addMarker(.ffec, at: 700, reel: 0, of: comp)
        _ = try XCTUnwrap(store.slipSound(later: 2, fromCompositionOffset: 400, of: comp))
        let after = DCPProjectStore(project: store.project)
        let (plain, plainComp) = makeStore([1000], handle: 10)
        _ = plain.addMarker(.ffec, at: 700, reel: 0, of: plainComp)
        XCTAssertNil(plain.cutReel(atCompositionOffset: 400, of: plainComp))
        XCTAssertEqual(after.project.markers.map(\.reelIndex), plain.project.markers.map(\.reelIndex))
        XCTAssertEqual(after.project.markers.map { $0.markers.map(\.offsetEditUnits) },
                       plain.project.markers.map { $0.markers.map(\.offsetEditUnits) })
    }

    func testUndoPutsTheSoundBack() throws {
        let (store, comp) = makeStore([1000], handle: 10)
        store.snapshotForUndo()
        _ = try XCTUnwrap(store.slipSound(later: 3, fromCompositionOffset: 400, of: comp))
        XCTAssertTrue(store.undo())
        XCTAssertEqual(reels(store, comp).count, 1)
        XCTAssertEqual(soundEntries(store, comp), [10])
    }
}
