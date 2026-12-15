import XCTest
import AlphaSubDCPNaming
import AlphaDCPKit
@testable import AlphaDCPApp

/// #42: the naming helper stores the name code when a
/// territory is typed or chosen, and the name carries what is stored.
@MainActor
final class NamingTerritoryTests: XCTestCase {

    private func name(_ territory: String) -> String {
        let naming = ISDCFNameModel()
        naming.title = "ExampleFilm"
        naming.territory = territory
        return naming.builder(standard: .smpte, packageType: "OV", fallbackTitle: "ExampleFilm").build()
    }

    /// 001 typed and submitted is stored INT, which the name carries.
    func testTyped001IsStoredAsINT() {
        let stored = DCPReleaseTerritory.nameInput("001")
        XCTAssertEqual(stored, "INT")
        XCTAssertTrue(name(stored).contains("_INT_"), name(stored))
    }

    /// Choosing United Kingdom: UK in the name, GB in the CPL.
    func testChoosingTheUnitedKingdomGivesUKInTheNameAndGBInTheCPL() throws {
        let option = try XCTUnwrap(DCPReleaseTerritory.nameOptions.first { $0.name == "United Kingdom" })
        XCTAssertTrue(name(option.code).contains("_UK"), name(option.code))
        XCTAssertEqual(DCPReleaseTerritory.cplCode(fromName: option.code), "GB")
    }

    /// A stored CPL tag is written as the registry's name code: AlphaShared's
    /// name builder writes `nameTerritory` whatever was stored (2026-12
    /// follow-ups), so an imported `…_GB_…` name is re-exported `…_UK_…`.
    func testAStoredCPLTagIsWrittenAsTheNameCode() {
        XCTAssertTrue(name("GB").contains("_UK"), name("GB"))
        XCTAssertTrue(name("001").contains("_INT"), name("001"))
        XCTAssertTrue(name("419").contains("_LAS"), name("419"))
        XCTAssertTrue(name("BE").contains("_BE"), name("BE"))
    }
}
