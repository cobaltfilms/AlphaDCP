import XCTest
import AlphaSubDCPNaming
import AlphaDCPKit
@testable import AlphaDCPApp

/// "\"feature\" requires FFEC + FFMC markers" under the Content kind picker was
/// shown for every project whose ContentKind is feature, InterOp included.
/// The requirement is RDD 52 §8.5, a Bv2.1 clause: outside Bv2.1 it is not a
/// requirement, and an InterOp package has no marker track to satisfy it with.
/// GitHub issue cobaltfilms/AlphaDCP#12.
final class FeatureMarkerNoteTests: XCTestCase {

    func testShownForAFeatureUnderBv21() {
        XCTAssertTrue(CPLMetadataEditor.showsFeatureMarkerNote(contentKind: "feature", profile: .smpteBv21))
        // Third-party CPLs are not reliably lowercase; the rule is not either.
        XCTAssertTrue(CPLMetadataEditor.showsFeatureMarkerNote(contentKind: "Feature", profile: .smpteBv21))
    }

    func testHiddenOutsideBv21() {
        for profile in DCPProfile.allCases where !profile.enforcesBv21 {
            XCTAssertFalse(CPLMetadataEditor.showsFeatureMarkerNote(contentKind: "feature", profile: profile),
                           "\(profile): RDD 52 §8.5 does not bind this profile")
        }
    }

    func testHiddenForAnotherKind() {
        XCTAssertFalse(CPLMetadataEditor.showsFeatureMarkerNote(contentKind: "trailer", profile: .smpteBv21))
    }

    /// The note and the rule it announces agree: where the note is hidden,
    /// the rule reports no missing FFEC/FFMC either.
    func testTheNoteFollowsTheRule() {
        for profile in DCPProfile.allCases {
            let findings = Bv21MarkerRules.validate(.init(compositionID: UUID(), contentKind: "feature",
                                                          reelDurations: [240], markerSets: [:],
                                                          enforcesBv21: profile.enforcesBv21))
            let ruleRequires = findings.contains { $0.clause == "RDD 52 §8.5" && $0.severity == .error }
            XCTAssertEqual(CPLMetadataEditor.showsFeatureMarkerNote(contentKind: "feature", profile: profile),
                           ruleRequires, "\(profile)")
        }
    }
}
