import XCTest
import AlphaSubDCPNaming
import AlphaSubDCPRead
@testable import AlphaDCPKit

/// What surrounds detection: the sound window it listens to, the reads it
/// plans, and placing what the operator accepted.
final class CreditsPlumbingTests: XCTestCase {

    // MARK: The sound window

    private func composition() -> DCPComposition {
        let reels = [
            DCPReel(picture: DCPAssetRef(kind: .picture, editRateNum: 24, intrinsicDuration: 1000, duration: 1000),
                    sound: DCPAssetRef(kind: .sound, editRateNum: 24, intrinsicDuration: 1000, duration: 1000)),
            DCPReel(picture: DCPAssetRef(kind: .picture, editRateNum: 24, intrinsicDuration: 900,
                                         entryPoint: 100, duration: 500),
                    sound: DCPAssetRef(kind: .sound, editRateNum: 24, intrinsicDuration: 900,
                                       entryPoint: 50, duration: 500)),
        ]
        return DCPComposition(standard: .smpte, title: "Film", reels: reels)
    }

    func testAWindowAcrossTwoReelsKeepsTheSoundUnderThePicture() throws {
        let window = composition().windowed(800..<1300)
        XCTAssertEqual(window.reels.count, 2)
        let first = try XCTUnwrap(window.reels.first?.sound)
        XCTAssertEqual(first.entryPoint, 800)
        XCTAssertEqual(first.duration, 200)
        XCTAssertEqual(window.reels[0].picture?.entryPoint, 800)
        let second = try XCTUnwrap(window.reels.last)
        XCTAssertEqual(second.picture?.entryPoint, 100)
        XCTAssertEqual(second.sound?.entryPoint, 50)
        XCTAssertEqual(second.durationEditUnits, 300)
        XCTAssertEqual(window.reels.map(\.durationEditUnits).reduce(0, +), 500)
    }

    func testAWindowInsideOneReelDropsTheOthers() throws {
        let window = composition().windowed(1200..<1400)
        XCTAssertEqual(window.reels.count, 1)
        let reel = try XCTUnwrap(window.reels.first)
        XCTAssertEqual(reel.picture?.entryPoint, 300)
        XCTAssertEqual(reel.sound?.entryPoint, 250)
        XCTAssertEqual(reel.durationEditUnits, 200)
    }

    func testASoundShorterThanItsReelStaysShort() {
        var c = composition()
        c.reels[1].sound?.duration = 400
        let window = c.windowed(1450..<1500)
        XCTAssertEqual(window.reels.first?.sound?.duration, 0, "past the end of the sound: silence, not a longer read")
        XCTAssertEqual(window.reels.first?.durationEditUnits, 50)
    }

    // MARK: Read plans

    func testIntraOnlyVideoIsReadInShortBursts() {
        XCTAssertEqual(CreditsReadPlan.ranges(for: [100, 24, 0, 4, 28, 4], intraOnly: true),
                       [0...4, 24...28, 100...100])
    }

    func testLongGOPVideoIsReadInOnePass() {
        XCTAssertEqual(CreditsReadPlan.ranges(for: [100, 24, 0], intraOnly: false), [0...100])
        XCTAssertTrue(CreditsReadPlan.ranges(for: [], intraOnly: false).isEmpty)
    }

    func testProResIsIntraOnly() {
        let code = "apch".utf8.reduce(FourCharCode(0)) { ($0 << 8) | FourCharCode($1) }
        XCTAssertTrue(CreditsReadPlan.intraOnlyCodecs.contains(code))
    }

    // MARK: Placing

    private func store() -> (DCPProjectStore, UUID) {
        let reels = [100, 50, 200].map {
            DCPReel(picture: DCPAssetRef(kind: .picture, editRateNum: 24, intrinsicDuration: $0, duration: $0))
        }
        let composition = DCPComposition(standard: .smpte, title: "CPL", reels: reels)
        return (DCPProjectStore(project: DCPProject(title: "P", compositions: [composition])), composition.uuid)
    }

    private func labels(_ store: DCPProjectStore, _ id: UUID) -> [DCPMarkerLabel: (reel: Int, offset: Int)] {
        var result: [DCPMarkerLabel: (reel: Int, offset: Int)] = [:]
        for set in store.project.markers where set.compositionID == id {
            for marker in set.markers { result[marker.label] = (set.reelIndex, marker.offsetEditUnits) }
        }
        return result
    }

    func testSetMarkersSatisfyTheFeatureRule() {
        let (store, id) = store()
        XCTAssertNotNil(store.setMarker(.ffec, reel: 2, offset: 20, in: id).placed)
        XCTAssertNotNil(store.setMarker(.ffmc, reel: 2, offset: 80, in: id).placed)
        XCTAssertEqual(labels(store, id)[.ffmc]?.offset, 80)

        var sets: [Int: [DCPMarker]] = [:]
        for set in store.project.markers where set.compositionID == id {
            sets[set.reelIndex, default: []].append(contentsOf: set.markers)
        }
        let findings = Bv21MarkerRules.validate(.init(compositionID: id, contentKind: "feature",
                                                      reelDurations: [100, 50, 200], markerSets: sets))
        XCTAssertTrue(findings.filter { $0.severity == .error }.isEmpty, "\(findings)")
    }

    /// Ticking a proposal whose label the film already has moves the marker
    /// there; unticking puts the operator's own back exactly as it was.
    func testSettingMovesAnExistingMarkerAndUnsettingPutsItBack() throws {
        let (store, id) = store()
        let own = try XCTUnwrap(store.addMarker(.ffec, at: 5, reel: 1, of: id, annotation: "by hand"))
        let result = store.setMarker(.ffec, reel: 2, offset: 20, in: id)
        XCTAssertEqual(labels(store, id)[.ffec]?.reel, 2)
        XCTAssertEqual(labels(store, id)[.ffec]?.offset, 20)
        XCTAssertEqual(store.project.markers.flatMap(\.markers).filter { $0.label == .ffec }.count, 1,
                       "one FFEC per composition, never two")
        XCTAssertEqual(result.displaced.map(\.marker.id), [own])

        store.unsetMarker(try XCTUnwrap(result.placed), restoring: result.displaced, in: id)
        let back = store.project.markers.flatMap(\.markers).filter { $0.label == .ffec }
        XCTAssertEqual(back.map(\.id), [own])
        XCTAssertEqual(back.first?.annotation, "by hand")
        XCTAssertEqual(labels(store, id)[.ffec]?.reel, 1)
        XCTAssertEqual(labels(store, id)[.ffec]?.offset, 5)
    }

    func testSettingLeavesOtherLabelsAlone() {
        let (store, id) = store()
        store.addMarker(.ffoc, at: 1, reel: 0, of: id)
        store.addMarker(.fftc, at: 30, reel: 0, of: id)
        store.setMarker(.ffec, reel: 2, offset: 20, in: id)
        let now = labels(store, id)
        XCTAssertEqual(now[.ffoc]?.offset, 1)
        XCTAssertEqual(now[.fftc]?.offset, 30)
        XCTAssertEqual(store.project.markers.flatMap(\.markers).count, 3)
    }

    func testSettingIsUndoneInOneStep() {
        let (store, id) = store()
        store.snapshotForUndo()
        store.setMarker(.ffec, reel: 2, offset: 20, in: id)
        store.setMarker(.ffmc, reel: 2, offset: 80, in: id)
        XCTAssertEqual(store.project.markers.flatMap(\.markers).count, 2)
        XCTAssertTrue(store.undo())
        XCTAssertTrue(store.project.markers.isEmpty)
    }

    func testAnUnknownCompositionPlacesNothing() {
        let (store, _) = store()
        let result = store.setMarker(.ffec, reel: 0, offset: 1, in: UUID())
        XCTAssertNil(result.placed)
        XCTAssertTrue(result.displaced.isEmpty)
    }
}
