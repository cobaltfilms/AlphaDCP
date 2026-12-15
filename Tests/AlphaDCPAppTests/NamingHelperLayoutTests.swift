import XCTest
@testable import AlphaDCPApp

/// The naming helper's responsive layout: how many columns a width holds,
/// how the convention's groups are shared out between them, and the size
/// it opens at.
final class NamingHelperLayoutTests: XCTestCase {

    func testThreeTwoThenOneColumnAsThePanelNarrows() {
        let column = NamingHelperLayout.minimumColumnWidth
        XCTAssertEqual(NamingHelperLayout.columnCount(forWidth: 3 * column), 3)
        XCTAssertEqual(NamingHelperLayout.columnCount(forWidth: 3 * column - 1), 2)
        XCTAssertEqual(NamingHelperLayout.columnCount(forWidth: 2 * column), 2)
        XCTAssertEqual(NamingHelperLayout.columnCount(forWidth: 2 * column - 1), 1)
        XCTAssertEqual(NamingHelperLayout.columnCount(forWidth: 4000), 3, "never more than three")
        XCTAssertEqual(NamingHelperLayout.columnCount(forWidth: 0), 1)
        XCTAssertEqual(NamingHelperLayout.columnCount(forWidth: .infinity), 1)
        XCTAssertEqual(NamingHelperLayout.columnCount(forWidth: NamingHelperLayout.minimumSize.width), 1)
        XCTAssertEqual(NamingHelperLayout.columnCount(forWidth: NamingHelperLayout.defaultSize.width), 3)
    }

    /// Whole groups, in order, every one in exactly one column, as even as
    /// the rows allow.
    func testTheGroupsAreSharedOutInOrder() {
        // content, language, territory, audio, resolution, studio, standard, package
        let weights = [8, 4, 3, 1, 1, 2, 1, 1]
        XCTAssertEqual(NamingHelperLayout.columns(weights: weights, count: 1), [0..<8])
        XCTAssertEqual(NamingHelperLayout.columns(weights: weights, count: 2), [0..<2, 2..<8])
        XCTAssertEqual(NamingHelperLayout.columns(weights: weights, count: 3), [0..<1, 1..<3, 3..<8])
        for count in 1...5 {
            let runs = NamingHelperLayout.columns(weights: weights, count: count)
            XCTAssertEqual(runs.count, min(count, weights.count))
            XCTAssertEqual(runs.first?.lowerBound, 0)
            XCTAssertEqual(runs.last?.upperBound, weights.count)
            XCTAssertTrue(runs.allSatisfy { !$0.isEmpty })
            for (a, b) in zip(runs, runs.dropFirst()) { XCTAssertEqual(a.upperBound, b.lowerBound) }
        }
        XCTAssertEqual(NamingHelperLayout.columns(weights: [], count: 3), [])
    }

    func testItOpensAtTheSizeKeptAndNeverBelowTheMinimum() {
        XCTAssertEqual(NamingHelperLayout.openingSize(storedWidth: 0, storedHeight: 0),
                       NamingHelperLayout.defaultSize)
        XCTAssertEqual(NamingHelperLayout.openingSize(storedWidth: 800, storedHeight: 600),
                       CGSize(width: 800, height: 600))
        XCTAssertEqual(NamingHelperLayout.openingSize(storedWidth: 100, storedHeight: 100),
                       NamingHelperLayout.minimumSize)
        // Kept on a larger display: within the screen it opens on.
        XCTAssertEqual(NamingHelperLayout.openingSize(storedWidth: 2400, storedHeight: 1500,
                                                      visible: CGSize(width: 1440, height: 875)),
                       CGSize(width: 1440, height: 875))
        XCTAssertEqual(NamingHelperLayout.openingSize(storedWidth: 2400, storedHeight: 1500,
                                                      visible: CGSize(width: 400, height: 300)),
                       NamingHelperLayout.minimumSize)
        XCTAssertNotEqual(NamingHelperLayout.Keys.width, NamingHelperLayout.Keys.height)
        XCTAssertNil(UserDefaults(suiteName: "NamingHelperLayoutTests-\(UUID())")?
            .object(forKey: NamingHelperLayout.Keys.width), "a new key")
    }
}
