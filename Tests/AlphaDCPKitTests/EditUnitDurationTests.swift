import XCTest
@testable import AlphaDCPKit

/// Reel durations read in frames, or as timecode at the edit rate.
final class EditUnitDurationTests: XCTestCase {
    func testTimecodeAtTheEditRate() {
        XCTAssertEqual(EditUnitDuration.timecode(editUnits: 29773, editRate: 24), "00:20:40:13")
        XCTAssertEqual(EditUnitDuration.timecode(editUnits: 25 * 3600 + 24, editRate: 25), "01:00:00:24")
        XCTAssertEqual(EditUnitDuration.timecode(editUnits: 0, editRate: 48), "00:00:00:00")
        XCTAssertEqual(EditUnitDuration.timecode(editUnits: 49, editRate: 48), "00:00:01:01")
    }
}
