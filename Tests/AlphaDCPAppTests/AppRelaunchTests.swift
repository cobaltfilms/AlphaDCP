import XCTest
@testable import AlphaDCPApp

/// Relaunch asks what Quit asks before it starts the new copy: answered
/// "stay", there is no second copy.
final class AppRelaunchTests: XCTestCase {

    private func relaunch(confirming answer: Bool, steps: @escaping (String) -> Void) -> AppRelaunch {
        AppRelaunch(confirm: { steps("ask"); return answer },
                    endSheets: { steps("sheets") },
                    launchCopy: { steps("launch") },
                    quit: { steps("quit") })
    }

    func testStayingStartsNoSecondCopy() {
        var steps: [String] = []
        relaunch(confirming: false) { steps.append($0) }.run()
        XCTAssertEqual(steps, ["ask"], "asked, and nothing else: no copy started, nothing quit")
    }

    func testGoingAsksFirstThenStartsTheCopyThenQuits() {
        var steps: [String] = []
        relaunch(confirming: true) { steps.append($0) }.run()
        XCTAssertEqual(steps, ["ask", "sheets", "launch", "quit"])
    }
}
