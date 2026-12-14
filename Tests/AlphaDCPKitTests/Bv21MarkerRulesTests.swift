import XCTest
import AlphaSubDCPNaming
@testable import AlphaDCPKit

/// The governing property here is *restraint*: RDD 52 constrains only four
/// marker facts, so the validator must stay silent about the rest of the
/// ST 429-7 registry. A validator that over-reports trains people to ignore it,
/// which is worse than no validator at all — hence
/// `testDoesNotDemandUnconstrainedRegistryLabels`.
final class Bv21MarkerRulesTests: XCTestCase {

    private let cpl = UUID()

    private func input(contentKind: String = "feature",
                       reels: [Int] = [14400],
                       markers: [Int: [DCPMarker]] = [:]) -> Bv21MarkerRules.CompositionInput {
        .init(compositionID: cpl, contentKind: contentKind,
              reelDurations: reels, markerSets: markers)
    }

    private func marker(_ label: DCPMarkerLabel, _ offset: Int) -> DCPMarker {
        DCPMarker(label: label, offsetEditUnits: offset)
    }

    private func errors(_ f: [Bv21MarkerRules.Finding]) -> [Bv21MarkerRules.Finding] {
        f.filter { $0.severity == .error }
    }

    // MARK: §8.5 — the feature rule

    func testFeatureWithoutFFECAndFFMCIsAnError() {
        let findings = Bv21MarkerRules.validate(input(markers: [0: [marker(.ffoc, 1)]]))
        let missing = errors(findings).filter { $0.clause == "RDD 52 §8.5" }
        XCTAssertEqual(missing.count, 2, "both FFEC and FFMC must be reported")
        XCTAssertTrue(missing.contains { $0.message.contains("FFEC") })
        XCTAssertTrue(missing.contains { $0.message.contains("FFMC") })
    }

    func testFeatureWithBothCreditMarkersHasNoErrors() {
        let findings = Bv21MarkerRules.validate(input(markers: [
            0: [marker(.ffoc, 1), marker(.lfoc, 14399),
                marker(.ffec, 13000), marker(.ffmc, 13500)]
        ]))
        XCTAssertTrue(errors(findings).isEmpty, "expected no errors, got \(errors(findings))")
    }

    /// RDD 52's note explicitly allows FFEC and FFMC to share a frame when only
    /// one kind of credit exists — so this must not be flagged.
    func testFFECAndFFMCMaySitOnTheSameFrame() {
        let findings = Bv21MarkerRules.validate(input(markers: [
            0: [marker(.ffoc, 1), marker(.lfoc, 14399),
                marker(.ffec, 13000), marker(.ffmc, 13000)]
        ]))
        XCTAssertTrue(errors(findings).isEmpty)
    }

    /// The rule keys on ContentKind, so a trailer must not be held to it.
    func testNonFeatureDoesNotRequireCreditMarkers() {
        let findings = Bv21MarkerRules.validate(
            input(contentKind: "trailer", markers: [0: [marker(.ffoc, 1), marker(.lfoc, 14399)]]))
        XCTAssertTrue(errors(findings).isEmpty)
    }

    /// Third-party CPLs are not reliably lowercase; a false pass on the one rule
    /// that matters most would be the worst outcome.
    func testContentKindComparisonIsCaseInsensitive() {
        for kind in ["feature", "Feature", "FEATURE"] {
            let findings = Bv21MarkerRules.validate(input(contentKind: kind))
            XCTAssertEqual(errors(findings).filter { $0.clause == "RDD 52 §8.5" }.count, 2,
                           "\(kind) should be treated as a feature")
        }
    }

    // MARK: §8.5 — FFOC / LFOC recommendations

    func testMissingFFOCAndLFOCAreWarningsNotErrors() {
        let findings = Bv21MarkerRules.validate(input(
            contentKind: "short", markers: [:]))
        XCTAssertTrue(errors(findings).isEmpty, "'should' clauses must not be errors")
        XCTAssertEqual(findings.filter { $0.severity == .warning }.count, 2)
    }

    func testFFOCMustBeOne() {
        let findings = Bv21MarkerRules.validate(input(
            contentKind: "short", markers: [0: [marker(.ffoc, 0), marker(.lfoc, 14399)]]))
        XCTAssertTrue(findings.contains { $0.message.contains("FFOC should be 1") })
    }

    func testLFOCMustBeLastReelDurationMinusOne() {
        // Two reels: LFOC is relative to the LAST reel, not the composition.
        let findings = Bv21MarkerRules.validate(input(
            contentKind: "short", reels: [1000, 500],
            markers: [1: [marker(.ffoc, 1), marker(.lfoc, 499)]]))
        XCTAssertFalse(findings.contains { $0.message.contains("LFOC should be") },
                       "499 == 500 - 1 is correct; got \(findings)")

        let wrong = Bv21MarkerRules.validate(input(
            contentKind: "short", reels: [1000, 500],
            markers: [1: [marker(.ffoc, 1), marker(.lfoc, 999)]]))
        XCTAssertTrue(wrong.contains { $0.message.contains("LFOC should be 499") })
    }

    // MARK: Restraint

    /// The whole point: none of these are constrained by RDD 52, so a
    /// composition lacking every one of them must still pass clean.
    func testDoesNotDemandUnconstrainedRegistryLabels() {
        let findings = Bv21MarkerRules.validate(input(markers: [
            0: [marker(.ffoc, 1), marker(.lfoc, 14399),
                marker(.ffec, 13000), marker(.ffmc, 13500)]
        ]))
        let unconstrained: [DCPMarkerLabel] = [.fftc, .lftc, .ffoi, .lfoi, .ffob, .lfob, .lfec, .lfmc]
        for label in unconstrained {
            XCTAssertFalse(findings.contains { $0.message.contains(label.rawValue) },
                           "\(label.rawValue) is legal but unconstrained — must not be reported")
        }
    }

    // MARK: Structural checks

    func testMarkerBeyondReelDurationIsAnError() {
        let findings = Bv21MarkerRules.validate(input(
            reels: [1000],
            markers: [0: [marker(.ffec, 1000), marker(.ffmc, 500)]]))
        XCTAssertTrue(errors(findings).contains {
            $0.clause == "structural" && $0.message.contains("outside reel 1")
        }, "offset == duration is out of range (valid is 0…duration-1)")
    }

    func testMarkerOnNonexistentReelIsAnError() {
        let findings = Bv21MarkerRules.validate(input(
            reels: [1000], markers: [5: [marker(.ffec, 10), marker(.ffmc, 10)]]))
        XCTAssertTrue(errors(findings).contains {
            $0.message.contains("references reel 6, which does not exist")
        })
    }

    /// Structural failures must not be mislabelled as Bv2.1 requirements.
    func testStructuralFindingsAreNotClaimedAsRDD52() {
        let findings = Bv21MarkerRules.validate(input(
            reels: [1000], markers: [0: [marker(.ffec, 99999), marker(.ffmc, 10)]]))
        let outOfRange = findings.filter { $0.message.contains("outside reel") }
        XCTAssertFalse(outOfRange.isEmpty)
        XCTAssertTrue(outOfRange.allSatisfy { $0.clause == "structural" })
    }

    // MARK: Placeholders

    func testPlaceholdersSeedOnlyWhatIsMissing() {
        let existing = [marker(.ffec, 13000)]
        let seeded = Bv21MarkerRules.placeholdersForFeature(existing: existing, atOffset: 13000)
        XCTAssertEqual(seeded.map(\.label), [.ffmc])
    }

    func testPlaceholdersSeedBothWhenEmpty() {
        let seeded = Bv21MarkerRules.placeholdersForFeature(existing: [], atOffset: 42)
        XCTAssertEqual(Set(seeded.map(\.label)), [.ffec, .ffmc])
        XCTAssertTrue(seeded.allSatisfy { $0.offsetEditUnits == 42 })
    }

    // MARK: Label metadata

    func testCounterpartsArePairedBothWays() {
        for label in DCPMarkerLabel.allCases {
            guard let mate = label.counterpart else { continue }
            XCTAssertEqual(mate.counterpart, label, "\(label.rawValue) pairing is asymmetric")
            XCTAssertNotEqual(mate.isFirstFrame, label.isFirstFrame,
                              "\(label.rawValue) and \(mate.rawValue) should be opposite ends")
        }
    }

    func testOrderedSortsByOffsetThenLabel() {
        let set = DCPMarkerSet(compositionID: cpl, reelIndex: 0, markers: [
            marker(.ffmc, 500), marker(.ffec, 500), marker(.ffoc, 1)
        ])
        XCTAssertEqual(set.ordered.map(\.label), [.ffoc, .ffec, .ffmc])
    }
}

// MARK: - The rules only apply to packages that claim Bv2.1
//
// RDD 52 is a constraint profile layered on SMPTE, not the spec. Reporting its
// clauses against an InterOp or plain SMPTE 422 package accuses it of breaking
// a specification it was never built to — and InterOp has no marker asset at
// all, so the advice cannot even be followed.

final class Bv21ProfileGatingTests: XCTestCase {

    private func input(contentKind: String,
                       enforces: Bool,
                       markers: [Int: [DCPMarker]] = [:]) -> Bv21MarkerRules.CompositionInput {
        .init(compositionID: UUID(),
              contentKind: contentKind,
              reelDurations: [1000, 1000],
              markerSets: markers,
              enforcesBv21: enforces)
    }

    func testAFeatureWithNoMarkersFailsUnderBv21() {
        let findings = Bv21MarkerRules.validate(input(contentKind: "feature", enforces: true))
        XCTAssertFalse(findings.isEmpty,
                       "if this passes, the gating test below proves nothing")
        XCTAssertTrue(findings.contains { $0.severity == .error },
                      "§8.5 makes FFEC and FFMC mandatory for a feature")
    }

    func testTheSameFeatureIsSilentWhenTheProjectIsNotBv21() {
        let findings = Bv21MarkerRules.validate(input(contentKind: "feature", enforces: false))
        XCTAssertTrue(findings.isEmpty,
                      "a SMPTE 422 or InterOp package must not be measured against RDD 52")
    }

    func testShortContentGetsOnlyRecommendationsUnderBv21() {
        let findings = Bv21MarkerRules.validate(input(contentKind: "short", enforces: true))
        XCTAssertFalse(findings.contains { $0.severity == .error },
                       "FFEC/FFMC are required for ContentKind feature only — a short must not error")
    }

    func testShortContentIsSilentWhenNotBv21() {
        XCTAssertTrue(Bv21MarkerRules.validate(input(contentKind: "short", enforces: false)).isEmpty)
    }

    /// The default keeps existing callers behaving as before.
    func testEnforcementDefaultsToOn() {
        let legacy = Bv21MarkerRules.CompositionInput(
            compositionID: UUID(),
            contentKind: "feature",
            reelDurations: [1000],
            markerSets: [:])
        XCTAssertFalse(Bv21MarkerRules.validate(legacy).isEmpty)
    }
}
