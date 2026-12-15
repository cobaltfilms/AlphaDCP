import XCTest
@testable import AlphaDCPApp

/// In shuttle and reverse the routed output is not fed (the player's own
/// output plays the full mix), so its bars sat empty as if silent.
final class AudioMeterOutputBankTests: XCTestCase {
    private typealias Panel = AudioMeterPanel

    func testShuttleAndReverseSayTheOutputsAreNotMetered() {
        XCTAssertEqual(Panel.outputBank(activeOutputs: [0, 1], isShuttling: false), .bars([0, 1]))
        XCTAssertEqual(Panel.outputBank(activeOutputs: [0, 1], isShuttling: true), .notMetered([0, 1]))
    }

    func testNothingRoutedIsNoOutputWhateverTheSpeed() {
        XCTAssertEqual(Panel.outputBank(activeOutputs: nil, isShuttling: true), .none)
        XCTAssertEqual(Panel.outputBank(activeOutputs: [], isShuttling: false), .none)
    }
}
