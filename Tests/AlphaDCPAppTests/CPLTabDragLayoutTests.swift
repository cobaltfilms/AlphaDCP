import XCTest
@testable import AlphaDCPApp

/// Where a dragged CPL tab lands, how the others make room, and when a
/// scrolling strip follows the drag (GitHub issue cobaltfilms/AlphaDCP#44).
final class CPLTabDragLayoutTests: XCTestCase {

    /// Tabs laid out left to right with the strip's gap.
    private func frames(_ widths: [CGFloat]) -> [CGRect] {
        var x: CGFloat = 0
        return widths.map { width in
            defer { x += width + CPLTabDragLayout.spacing }
            return CGRect(x: x, y: 0, width: width, height: 24)
        }
    }

    private func drag(_ dx: CGFloat, _ dy: CGFloat = 0) -> CGSize { CGSize(width: dx, height: dy) }

    func testWhereADraggedTabLands() {
        let equal = frames([80, 80, 80, 80])          // middles 40, 122, 204, 286
        let unequal = frames([60, 200, 52, 120])      // middles 30, 162, 290, 378
        let cases: [(String, [CGRect], Int, CGSize, Int, UInt)] = [
            ("not moved", equal, 1, drag(0), 1, #line),
            ("not past the next middle", equal, 1, drag(81), 1, #line),
            ("past the next middle", equal, 1, drag(83), 2, #line),
            ("to the end", equal, 0, drag(400), 3, #line),
            ("leftwards one", equal, 2, drag(-83), 1, #line),
            ("leftwards to the start", equal, 3, drag(-400), 0, #line),
            ("first tab dragged left stays first", equal, 0, drag(-200), 0, #line),
            ("last tab dragged right stays last", equal, 3, drag(200), 3, #line),
            // A short tab dragged over a wide one has to pass its middle.
            ("short over wide: not yet", unequal, 0, drag(130), 0, #line),
            ("short over wide: passed", unequal, 0, drag(135), 1, #line),
            ("wide tab right past a short one", unequal, 1, drag(129), 2, #line),
            ("wide tab right, not past it", unequal, 1, drag(125), 1, #line),
            ("truncated last tab to the front", frames([240, 240, 52]), 2, drag(-400), 0, #line),
            // Released away from the strip: back to its own place.
            ("outside below", equal, 0, drag(300, 41), 0, #line),
            ("outside above", equal, 3, drag(-300, -60), 3, #line),
            ("just inside", equal, 0, drag(300, 40), 3, #line),
        ]
        for (label, layout, dragged, translation, expected, line) in cases {
            XCTAssertEqual(CPLTabDragLayout.target(dragged: dragged, frames: layout, translation: translation),
                           expected, label, line: line)
        }
    }

    func testTheOthersStepAsideByTheDraggedWidth() {
        let step = 60 + CPLTabDragLayout.spacing
        // Tab 1 (60 wide) dragged to 3: tabs 2 and 3 move left, 0 stays.
        XCTAssertEqual((0...3).map { CPLTabDragLayout.shift(of: $0, dragged: 1, target: 3, draggedWidth: 60) },
                       [0, 0, -step, -step])
        // Tab 3 dragged to 0: tabs 0 to 2 move right.
        XCTAssertEqual((0...3).map { CPLTabDragLayout.shift(of: $0, dragged: 3, target: 0, draggedWidth: 60) },
                       [step, step, step, 0])
        // On its own place, or outside: nothing moves.
        XCTAssertEqual((0...3).map { CPLTabDragLayout.shift(of: $0, dragged: 2, target: 2, draggedWidth: 60) },
                       [0, 0, 0, 0])
    }

    func testOutsideIsBeyondTheReach() {
        XCTAssertFalse(CPLTabDragLayout.isOutside(0))
        XCTAssertFalse(CPLTabDragLayout.isOutside(-CPLTabDragLayout.dropReach))
        XCTAssertTrue(CPLTabDragLayout.isOutside(CPLTabDragLayout.dropReach + 1))
        XCTAssertTrue(CPLTabDragLayout.isOutside(-CPLTabDragLayout.dropReach - 1))
    }

    /// A 200 pt strip over five 80 pt tabs (412 pt of row).
    func testDraggingAtAnEdgeScrollsToTheNextHiddenTab() {
        let row = frames([80, 80, 80, 80, 80])   // 0-80, 82-162, 164-244, 246-326, 328-408
        // Not scrolled: tab 2 is the first cut off on the right.
        let right = CPLTabDragLayout.edgeScroll(pointerX: 190, viewportWidth: 200, contentOffset: 0, frames: row)
        XCTAssertEqual(right?.index, 2)
        XCTAssertEqual(right?.edge, .trailing)
        // Away from the edges: nothing.
        XCTAssertNil(CPLTabDragLayout.edgeScroll(pointerX: 100, viewportWidth: 200, contentOffset: 0, frames: row))
        // At the left edge with nothing hidden there: nothing.
        XCTAssertNil(CPLTabDragLayout.edgeScroll(pointerX: 5, viewportWidth: 200, contentOffset: 0, frames: row))
        // Scrolled by 170: tabs 0 and 1 are hidden and 2 is cut on the left;
        // the nearest, 2, comes back first.
        let left = CPLTabDragLayout.edgeScroll(pointerX: 5, viewportWidth: 200, contentOffset: -170, frames: row)
        XCTAssertEqual(left?.index, 2)
        XCTAssertEqual(left?.edge, .leading)
        // Scrolled to the end: nothing more on the right.
        XCTAssertNil(CPLTabDragLayout.edgeScroll(pointerX: 195, viewportWidth: 200, contentOffset: -208, frames: row))
        // A strip that fits: never.
        XCTAssertNil(CPLTabDragLayout.edgeScroll(pointerX: 195, viewportWidth: 0, contentOffset: 0, frames: row))
    }
}
