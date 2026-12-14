import XCTest
import AlphaSubDCPRead
@testable import AlphaDCPApp

/// The toolbar's QC matrix reads the QC report family by family.
final class DCPQCMatrixTests: XCTestCase {

    private func check(_ category: DCPValidator.Category, _ level: DCPValidator.Level?,
                       name: String = "a check", skipped: Bool = false) -> DCPValidator.CheckResult {
        DCPValidator.CheckResult(name: name, identifier: name, category: category,
                                 messages: level.map { [.init(level: $0, text: "finding")] } ?? [],
                                 skipped: skipped)
    }

    func testEachFamilyTakesItsWorstVerdict() {
        var report = DCPValidator.Report(packageName: "Film_FTR_OV")
        report.checks = [
            check(.package, nil),
            check(.package, .warning),
            check(.composition, .error),
            check(.composition, nil),
            check(.picture, nil),
            check(.sound, nil, skipped: true),
            check(.immersiveAudio, nil),
            check(.composition, .warning, name: "check_cpl_marker_order"),
        ]
        let state = DCPQCMatrixState(report: report)
        XCTAssertTrue(state.hasReport)
        XCTAssertEqual(state.light(.structure), .warning)
        XCTAssertEqual(state.light(.composition), .error)
        XCTAssertEqual(state.light(.picture), .ok)
        XCTAssertEqual(state.light(.sound), .ok, "immersive audio counts as sound; a skipped check says nothing")
        XCTAssertEqual(state.light(.markers), .warning, "marker checks get their own light")
        XCTAssertEqual(state.light(.integrity), .notChecked, "no hash check ran")
        XCTAssertEqual(state.light(.naming), .notChecked)
    }

    func testWithoutAReportNothingIsChecked() {
        let state = DCPQCMatrixState()
        XCTAssertFalse(state.hasReport)
        XCTAssertTrue(DCPQCFamily.allCases.allSatisfy { state.light($0) == .notChecked })
    }
}
