import XCTest
import AlphaSubCore
import AlphaSubFormats

/// Pins the from-the-bottom position convention: Core's model stores
/// `VerticalPosition.percentage` as percent UP FROM THE BOTTOM — exactly the
/// `Vposition` / `Valign="bottom"` convention the DCP XML uses — so the value
/// the export panel displays, the value Core stores, and the value written to
/// the XML are one and the same number. `DCPExportVPosition` (AlphaDCPApp)
/// delegates its display direction to the public `DCPVertical.attributes`
/// exercised here — the same function the exporters use.
final class DCPFromBottomPositionTests: XCTestCase {

    /// A cue the XML calls 8 is stored as 8 and displays as 8 — no conversion
    /// anywhere along the path.
    func testStored8DisplaysAs8FromBottom() {
        let attrs = DCPVertical.attributes(vertical: .percentage(8))
        XCTAssertEqual(attrs.valign, "bottom")
        XCTAssertEqual(attrs.vposition, 8, accuracy: 0.0001)
    }

    /// Stored ⇄ displayed is the identity across the working range, including
    /// a genuine fraction.
    func testDisplayedStoredRoundTrip() {
        for stored in [92.0, 50.0, 92.5, 75.25, 8.0] {
            let displayed = DCPVertical.attributes(vertical: .percentage(stored)).vposition
            XCTAssertEqual(displayed, stored, accuracy: 0.0001,
                           "stored \(stored) should display as \(stored)")
        }
    }

    /// The house default: bottom safe area renders as Vposition 8 from the
    /// bottom — the value the panel shows for a fresh track.
    func testBottomSafeAreaIs8FromBottom() {
        let attrs = DCPVertical.attributes(vertical: .safeArea(.bottom))
        XCTAssertEqual(attrs.valign, "bottom")
        XCTAssertEqual(attrs.vposition, 8, accuracy: 0.0001)
    }

    /// Documented edge: the top of the screen (stored 100) displays as 100
    /// from the bottom, and the bottom edge is floored at 1 — a real DCP
    /// never carries Vposition 0 with Valign="bottom".
    func testExtremesClamp() {
        XCTAssertEqual(DCPVertical.attributes(vertical: .percentage(100)).vposition, 100, accuracy: 0.0001)
        XCTAssertEqual(DCPVertical.attributes(vertical: .percentage(0)).vposition, 1, accuracy: 0.0001)
    }
}
