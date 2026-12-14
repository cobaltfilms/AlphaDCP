import XCTest
import AlphaSubDCPRead
@testable import AlphaDCPKit

/// The settings object is where the layouts, the swap and a hand-typed patch
/// meet. Which of the three wins, and what a change to one does to the others,
/// is the part that cannot be seen by looking at the window.
@MainActor
final class OutputChannelMappingTests: XCTestCase {

    private func settings() -> DCPMonitoringSettings {
        let suite = "alphadcp.tests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            fatalError("no defaults suite")
        }
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return DCPMonitoringSettings(defaults: defaults)
    }

    func testTheDefaultIsFiveOneStraightThrough() {
        let monitoring = settings()
        XCTAssertFalse(monitoring.discreteOutput, "a machine with no multichannel output must not pay for one")
        XCTAssertEqual(monitoring.outputChannelMap.assignments, [1, 2, 3, 4, 5, 6])
        XCTAssertNil(monitoring.discreteChannelsNeeded, "stereo fold until asked otherwise")
    }

    func testTurningOnDiscreteOutputAsksForTheChannelsThePatchUses() {
        let monitoring = settings()
        monitoring.discreteOutput = true
        XCTAssertEqual(monitoring.discreteChannelsNeeded, 6)

        monitoring.outputLayout = .sevenOneDSBed
        monitoring.inputLayout = .isdcfSixteen
        // The room's rears come from 11 and 12 of the sixteen-slot container —
        // 9 and 10 are the SDDS front pair — so the extraction has to reach
        // twelve channels even though the bed is six. This asserted 10 until
        // the ASC StEM2 package showed where the rears actually live; stopping
        // at 10 would have decoded two empty slots and lost the surrounds.
        XCTAssertEqual(monitoring.discreteChannelsNeeded, 12)
    }

    /// The setting the whole feature exists for.
    func testTheSwapExchangesCentreAndLFEWithoutTouchingAnythingElse() {
        let monitoring = settings()
        monitoring.discreteOutput = true
        XCTAssertEqual(monitoring.outputChannelMap.assignments, [1, 2, 3, 4, 5, 6])
        monitoring.swapCentreLFEAtOutput = true
        XCTAssertEqual(monitoring.outputChannelMap.assignments, [1, 2, 4, 3, 5, 6])
        monitoring.swapCentreLFEAtOutput = false
        XCTAssertEqual(monitoring.outputChannelMap.assignments, [1, 2, 3, 4, 5, 6])
    }

    /// The swap follows the layouts, so it stays correct after the room
    /// changes — it is not a one-off edit of slots 3 and 4.
    func testTheSwapSurvivesALayoutChange() {
        let monitoring = settings()
        monitoring.discreteOutput = true
        monitoring.swapCentreLFEAtOutput = true
        monitoring.inputLayout = .isdcfSixteen
        monitoring.outputLayout = .sevenOneSDDS
        let map = monitoring.outputChannelMap
        XCTAssertEqual(map.sourceChannel(forOutput: 2), 4, "output 3 still carries LFE")
        XCTAssertEqual(map.sourceChannel(forOutput: 3), 3, "output 4 still carries the centre")
        XCTAssertEqual(map.sourceChannel(forOutput: 0), 1)
        XCTAssertEqual(map.sourceChannel(forOutput: 5), 6)
    }

    /// A hand edit wins, and keeps winning. A later layout change quietly
    /// undoing it would be worse than having no manual mode.
    func testAHandTypedPatchOverridesTheLayouts() {
        let monitoring = settings()
        monitoring.discreteOutput = true
        var patch = monitoring.outputChannelMap
        patch.setSource(6, forOutput: 0)
        monitoring.outputMapOverride = patch

        monitoring.outputLayout = .stereo
        monitoring.swapCentreLFEAtOutput = true
        XCTAssertEqual(monitoring.outputChannelMap.sourceChannel(forOutput: 0), 6,
                       "the layouts must not reach back into a hand-typed patch")
        XCTAssertEqual(monitoring.outputChannelMap.outputChannelCount, 6)

        monitoring.outputMapOverride = nil
        XCTAssertEqual(monitoring.outputChannelMap.assignments, [1, 2],
                       "clearing it hands the patch back to the layouts")
    }

    /// The warnings a room needs before it plays something. An SDDS package
    /// into a Dolby room has no rears to give and loses its front pair.
    func testItReportsWhatCannotBeFilledAndWhatWillNotBeHeard() {
        let monitoring = settings()
        monitoring.discreteOutput = true
        monitoring.inputLayout = .sevenOneSDDS
        monitoring.outputLayout = .sevenOneDS
        XCTAssertEqual(monitoring.unmatchedOutputRoles, [.leftRearSurround, .rightRearSurround])
        XCTAssertEqual(monitoring.droppedProgrammeChannels, [.leftCentre, .rightCentre])

        // A hand-typed patch is the operator's business, so nothing is claimed
        // about it.
        monitoring.outputMapOverride = monitoring.outputChannelMap
        XCTAssertTrue(monitoring.unmatchedOutputRoles.isEmpty)
    }

    /// Every setting here survives a relaunch — the patch is a property of the
    /// room, and a room does not change between sessions.
    func testEverythingPersists() {
        let suite = "alphadcp.tests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return XCTFail("no suite") }
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }

        let first = DCPMonitoringSettings(defaults: defaults)
        first.discreteOutput = true
        first.inputLayout = .isdcfSixteen
        first.outputLayout = .sevenOneDS
        first.swapCentreLFEAtOutput = true

        let second = DCPMonitoringSettings(defaults: defaults)
        XCTAssertTrue(second.discreteOutput)
        XCTAssertEqual(second.inputLayout.channels, DCPChannelLayout.isdcfSixteen.channels)
        XCTAssertEqual(second.outputLayout.channels, DCPChannelLayout.sevenOneDS.channels)
        XCTAssertTrue(second.swapCentreLFEAtOutput)
        XCTAssertEqual(second.outputChannelMap.assignments,
                       first.outputChannelMap.assignments)
    }

    /// The card is opened for what Blackmagic accepts, not for what the patch
    /// happens to be wide.
    func testTheCardWidthRoundsUpFromThePatch() {
        let monitoring = settings()
        monitoring.discreteOutput = true
        XCTAssertEqual(monitoring.outputChannelMap.deckLinkChannelCount, 8)
        monitoring.outputLayout = .stereo
        XCTAssertEqual(monitoring.outputChannelMap.deckLinkChannelCount, 2)
        monitoring.outputLayout = .isdcfSixteen
        XCTAssertEqual(monitoring.outputChannelMap.deckLinkChannelCount, 16)
    }
}
