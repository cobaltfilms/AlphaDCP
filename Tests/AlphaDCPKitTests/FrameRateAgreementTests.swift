import XCTest
import AlphaSubDCPRead
@testable import AlphaDCPKit

/// A track file states its own edit rate; the CPL states the composition's,
/// and every reel Duration counts the CPL's units. When they disagree the CPL
/// describes a length the essence does not have, and no later choice repairs
/// it — so the export is refused rather than confirmed.
///
/// The rule is pure so both export paths can ask it: the planner, and the
/// authoring panel, which builds its own requests and has diverged before.
final class FrameRateAgreementTests: XCTestCase {

    private func ref(_ kind: DCPAssetKind, num: Int, den: Int = 1) -> DCPAssetRef {
        DCPAssetRef(kind: kind, editRateNum: num, editRateDen: den,
                    intrinsicDuration: 240, duration: 240)
    }

    private func composition(num: Int = 24, den: Int = 1,
                             reels: [DCPReel]) -> DCPComposition {
        DCPComposition(uuid: UUID(), standard: .smpte, title: "Film",
                       editRateNum: num, editRateDen: den, reels: reels)
    }

    private func reel(picture: DCPAssetRef? = nil,
                      sound: DCPAssetRef? = nil,
                      subtitle: DCPAssetRef? = nil) -> DCPReel {
        var r = DCPReel(uuid: UUID())
        r.picture = picture; r.sound = sound; r.subtitle = subtitle
        return r
    }

    func testAgreeingRatesRaiseNothing() {
        let c = composition(num: 25, reels: [reel(picture: ref(.picture, num: 25),
                                                  sound: ref(.sound, num: 25))])
        XCTAssertTrue(DCPExportPlanner.frameRateMismatches(in: c).isEmpty)
    }

    func testPictureAtAnotherRateIsReported() {
        let c = composition(num: 25, reels: [reel(picture: ref(.picture, num: 24))])
        let found = DCPExportPlanner.frameRateMismatches(in: c)
        XCTAssertEqual(found.count, 1)
        XCTAssertTrue(found[0].contains("Reel 1"), found[0])
        XCTAssertTrue(found[0].contains("picture"), found[0])
        XCTAssertTrue(found[0].contains("24"), found[0])
        XCTAssertTrue(found[0].contains("25"), found[0])
    }

    /// A 429-3 sound track file is wrapped at the PICTURE rate. A ref still
    /// carrying 48000/1 is a loose WAV the routed writer lays down itself —
    /// not a mismatch, and reporting one would block every routed export.
    func testSamplingRateIsNotReadAsAFrameRate() {
        let c = composition(num: 25, reels: [reel(sound: ref(.sound, num: 48000))])
        XCTAssertTrue(DCPExportPlanner.frameRateMismatches(in: c).isEmpty)
    }

    /// An InterOp subtitle XML has no edit rate of its own.
    func testUnsetRateIsSkipped() {
        let c = composition(num: 25, reels: [reel(subtitle: ref(.subtitle, num: 0, den: 0))])
        XCTAssertTrue(DCPExportPlanner.frameRateMismatches(in: c).isEmpty)
    }

    /// 24000/1001 is not 24. Comparing as rationals rather than as rounded
    /// doubles is what keeps a pulled-down master from passing as a 24 fps one.
    func testNTSCPulldownIsNotTwentyFour() {
        let c = composition(num: 24, reels: [reel(picture: ref(.picture, num: 24000, den: 1001))])
        let found = DCPExportPlanner.frameRateMismatches(in: c)
        XCTAssertEqual(found.count, 1)
        XCTAssertTrue(found[0].contains("23.976"), found[0])
    }

    /// Equal rates written differently are the same rate.
    func testEquivalentRationalsAgree() {
        let c = composition(num: 24, den: 1, reels: [reel(picture: ref(.picture, num: 48, den: 2))])
        XCTAssertTrue(DCPExportPlanner.frameRateMismatches(in: c).isEmpty)
    }

    /// One message per offending slot: each names a reel to go and fix, and
    /// collapsing them would hide how many there are.
    func testEverySlotAndReelIsNamed() {
        let c = composition(num: 25, reels: [
            reel(picture: ref(.picture, num: 24), sound: ref(.sound, num: 25)),
            reel(picture: ref(.picture, num: 25), subtitle: ref(.subtitle, num: 30)),
        ])
        let found = DCPExportPlanner.frameRateMismatches(in: c)
        XCTAssertEqual(found.count, 2)
        XCTAssertTrue(found.contains { $0.contains("Reel 1") && $0.contains("picture") })
        XCTAssertTrue(found.contains { $0.contains("Reel 2") && $0.contains("subtitle") })
    }

    /// Nothing to compare against.
    func testCompositionWithoutARateComparesNothing() {
        let c = composition(num: 0, den: 0, reels: [reel(picture: ref(.picture, num: 24))])
        XCTAssertTrue(DCPExportPlanner.frameRateMismatches(in: c).isEmpty)
    }

    // MARK: The composition's own rate — ST 429-2 §8.2

    func testEveryPermittedRateIsAccepted() {
        for fps in [24, 25, 30, 48, 50, 60] {
            let c = composition(num: fps, reels: [reel(picture: ref(.picture, num: fps))])
            XCTAssertNil(DCPExportPlanner.unsupportedEditRate(in: c), "\(fps) should be allowed")
        }
    }

    /// §8.2 is an enumerated list, and the fractional broadcast rates are not
    /// on it — however consistently the package uses one.
    func testFractionalRateIsRefusedEvenWhenEverythingAgrees() {
        let c = composition(num: 24000, den: 1001,
                            reels: [reel(picture: ref(.picture, num: 24000, den: 1001))])
        XCTAssertTrue(DCPExportPlanner.frameRateMismatches(in: c).isEmpty,
                      "the essence agrees with the composition")
        let bad = DCPExportPlanner.unsupportedEditRate(in: c)
        XCTAssertNotNil(bad)
        XCTAssertTrue(bad!.contains("23.976"), bad!)
    }

    func testEquivalentRationalOfAPermittedRateIsAccepted() {
        let c = composition(num: 48, den: 2, reels: [])
        XCTAssertNil(DCPExportPlanner.unsupportedEditRate(in: c))
    }

    /// The two rules carry different consequences and are asked separately:
    /// §8.7 refuses the export, §8.2 only warns. Naming them alike is what
    /// turned the warning into a refusal and broke 23.976 support.
    func testTheTwoRulesStayApart() {
        let c = composition(num: 24000, den: 1001,
                            reels: [reel(picture: ref(.picture, num: 25))])
        XCTAssertNotNil(DCPExportPlanner.unsupportedEditRate(in: c))
        let refusals = DCPExportPlanner.frameRateMismatches(in: c)
        XCTAssertEqual(refusals.count, 1)
        XCTAssertTrue(refusals[0].contains("Reel 1"), refusals[0])
        XCTAssertFalse(refusals.contains { $0.contains("429-2") },
                       "the advisory rate must not reach the refusal list")
    }
}
