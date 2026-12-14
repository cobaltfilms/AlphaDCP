import XCTest
import AlphaSubColor
@testable import AlphaDCPKit

/// The playback white-point adaptation is the operator's to choose: a DCP does
/// not record how it was made, and a package made without adaptation decoded
/// with Bradford plays magenta-blue.
@MainActor
final class MonitoringAdaptationTests: XCTestCase {

    private func freshDefaults() throws -> UserDefaults {
        let suite = "alphadcp.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return defaults
    }

    /// None, like Import Video: a D65 grade exported with None plays like its
    /// source. Bradford by default played it magenta-blue (2026-10-05).
    func testNoneIsTheDefaultSoADCPMadeWithNonePlaysLikeItsSource() throws {
        let settings = DCPMonitoringSettings(defaults: try freshDefaults())
        XCTAssertEqual(settings.monitoringAdaptation, ChromaticAdaptation.none)
        XCTAssertEqual(settings.colorTreatment.adaptation, ChromaticAdaptation.none)
    }

    func testTheChoiceReachesTheColourTreatmentAndPersists() throws {
        let defaults = try freshDefaults()
        let first = DCPMonitoringSettings(defaults: defaults)
        first.monitoringAdaptation = .none
        XCTAssertEqual(first.colorTreatment.adaptation, ChromaticAdaptation.none)

        let second = DCPMonitoringSettings(defaults: defaults)
        XCTAssertEqual(second.monitoringAdaptation, ChromaticAdaptation.none)
    }
}
