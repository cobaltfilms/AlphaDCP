import XCTest
import AlphaSubDCPRead
@testable import AlphaDCPKit

/// What the Composition pane's list shows: one line per CPL, in tab order,
/// with the tab's label and the CPL's whole name, the current one marked.
final class CPLListTests: XCTestCase {

    private func cpl(_ title: String) -> DCPComposition {
        DCPComposition(standard: .smpte, title: title)
    }

    private func rows(_ compositions: [DCPComposition], current: UUID?) -> [CPLList.Row] {
        CPLList.rows(compositions: compositions,
                     labels: CPLTabLabel.labels(for: compositions) { _ in nil },
                     currentID: current)
    }

    func testOneLinePerCPLInTabOrderWithTheTabsLabelAndTheWholeName() {
        let names = ["Feature_FTR-1_F_EN-FR_FR-15_51_2K_ST_20261201_FAC_SMPTE_OV",
                     "Feature_FTR-1_F_EN-NL_BE-12_51_2K_ST_20261201_FAC_SMPTE_VF",
                     "CPL 3"]
        let compositions = names.map(cpl)
        let labels = CPLTabLabel.labels(for: compositions) { _ in nil }
        let lines = CPLList.rows(compositions: compositions, labels: labels,
                                 currentID: compositions[1].uuid)

        XCTAssertEqual(lines.map(\.id), compositions.map(\.uuid))
        XCTAssertEqual(lines.map(\.index), [0, 1, 2])
        XCTAssertEqual(lines.map(\.title), names, "the whole name, not the tab's")
        XCTAssertEqual(lines.map(\.label), labels, "the label is the tab's own")
        XCTAssertEqual(lines.map(\.isCurrent), [false, true, false])
    }

    func testWithNothingSelectedTheFirstIsCurrentAsOnTheTabs() {
        let compositions = ["A", "B"].map(cpl)
        XCTAssertEqual(rows(compositions, current: nil).map(\.isCurrent), [true, false])
        XCTAssertEqual(rows(compositions, current: UUID()).map(\.isCurrent), [true, false],
                       "a CPL that is no longer there is not current")
    }

    func testOneCompositionIsOneLine() {
        let only = cpl("Only")
        let lines = rows([only], current: only.uuid)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines.first?.title, "Only")
        XCTAssertEqual(lines.first?.isCurrent, true)
    }

    func testNoCompositionIsNoLine() {
        XCTAssertTrue(rows([], current: nil).isEmpty)
    }

    /// A name with no title is shown as such, not as its label.
    func testAnEmptyNameStaysEmpty() {
        let untitled = cpl("")
        XCTAssertEqual(rows([untitled], current: nil).first?.title, "")
    }

    /// Labels handed in short of the CPLs (never by the app) still give a
    /// line per CPL, labelled by its position.
    func testMissingLabelsFallBackToThePosition() {
        let compositions = ["A", "B"].map(cpl)
        let lines = CPLList.rows(compositions: compositions, labels: [], currentID: nil)
        XCTAssertEqual(lines.map(\.label.display), ["CPL 1", "CPL 2"])
    }

    /// "CPL 2", the label a new CPL is given, and no title at all are a
    /// place to name, said on the line; a name, even one starting "CPL", is not.
    func testALabelGivenAtCreationIsNotANameYet() {
        let compositions = ["CPL 2", "", "Feature_FTR_F_EN-FR_51_2K_20261201_SMPTE_OV", "CPL 2 short"]
            .map { DCPComposition(standard: .smpte, title: $0) }
        let rows = CPLList.rows(compositions: compositions, labels: [], currentID: nil)
        XCTAssertEqual(rows.map(\.isUnnamed), [true, true, false, false])
    }
}
