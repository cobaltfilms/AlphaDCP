import XCTest
import AlphaSubCore
import AlphaSubDCPNaming
import AlphaSubDCPRead
import AlphaDCPKit
@testable import AlphaDCPApp

/// A feature DCP that carries every marker RDD 52 §8.5 asks for was told, in
/// red, that two of them were missing.
///
/// The reader had parsed them correctly all along — into `DCPReel.markers`,
/// which is not where the conformance rules look. They read `project.markers`,
/// and the import never populated it. So the strip reported violations of a
/// clause the package satisfied, which is the one failure mode a validator
/// cannot afford: an operator who is shown two false errors stops reading the
/// true ones.
@MainActor
final class ImportedMarkerTests: XCTestCase {

    /// A two-reel feature with the full §8.5 marker set, as a real Bv2.1
    /// package carries it: FFOC on reel 1, the credits markers and LFOC on the
    /// last reel.
    private func featureComposition() -> DCPComposition {
        var composition = DCPComposition(uuid: UUID(), standard: .smpte,
                                         title: "Feature", contentKind: "feature",
                                         issuer: "test")
        var reel1 = DCPReel(uuid: UUID())
        reel1.markers = [DCPMarker(label: .ffoc, offsetEditUnits: 1)]
        var reel2 = DCPReel(uuid: UUID())
        reel2.markers = [
            DCPMarker(label: .ffec, offsetEditUnits: 100),
            DCPMarker(label: .ffmc, offsetEditUnits: 100),
            DCPMarker(label: .lfoc, offsetEditUnits: 239),
        ]
        composition.reels = [reel1, reel2]
        return composition
    }

    func testImportCarriesEveryReelsMarkersIntoTheProject() {
        let model = AlphaDCPModel()
        let composition = featureComposition()

        let sets = model.importedMarkerSets(from: [composition])

        XCTAssertEqual(sets.count, 2, "one set per reel that has markers")
        XCTAssertEqual(Set(sets.map(\.reelIndex)), [0, 1])
        XCTAssertTrue(sets.allSatisfy { $0.compositionID == composition.uuid })
        let labels = Set(sets.flatMap { $0.markers.map(\.label) })
        XCTAssertEqual(labels, [.ffoc, .ffec, .ffmc, .lfoc])
    }

    /// The regression itself, stated as the rules see it: an imported feature
    /// with FFEC and FFMC present must produce no §8.5 finding about them.
    func testAnImportedFeatureWithItsMarkersReportsNoMissingMarkers() {
        let model = AlphaDCPModel()
        let composition = featureComposition()
        let sets = model.importedMarkerSets(from: [composition])

        var markerSets: [Int: [DCPMarker]] = [:]
        for set in sets where set.compositionID == composition.uuid {
            markerSets[set.reelIndex, default: []].append(contentsOf: set.markers)
        }
        let findings = Bv21MarkerRules.validate(.init(
            compositionID: composition.uuid,
            contentKind: composition.contentKind,
            reelDurations: [240, 240],
            markerSets: markerSets))

        XCTAssertTrue(findings.isEmpty,
                      "a conformant feature must produce nothing: "
                      + findings.map(\.message).joined(separator: " | "))
    }

    /// The same composition with the markers dropped on import is what used to
    /// happen, and it is what produced the two red errors. Pinned so the empty
    /// case still reports — the rule itself was never wrong.
    func testTheRuleStillFiresWhenTheMarkersAreGenuinelyAbsent() {
        let composition = featureComposition()
        let findings = Bv21MarkerRules.validate(.init(
            compositionID: composition.uuid,
            contentKind: composition.contentKind,
            reelDurations: [240, 240],
            markerSets: [:]))

        XCTAssertTrue(findings.contains { $0.message.contains("FFEC") })
        XCTAssertTrue(findings.contains { $0.message.contains("FFMC") })
    }

    /// A reel with no marker track contributes no set at all, rather than an
    /// empty one — an empty set renders as a marker lane with nothing in it.
    func testReelsWithoutMarkersContributeNothing() {
        let model = AlphaDCPModel()
        var composition = DCPComposition(uuid: UUID(), standard: .smpte,
                                         title: "No markers", contentKind: "trailer",
                                         issuer: "test")
        composition.reels = [DCPReel(uuid: UUID()), DCPReel(uuid: UUID())]

        XCTAssertTrue(model.importedMarkerSets(from: [composition]).isEmpty)
    }
}
