import XCTest
@testable import AlphaDCPKit

/// The <Issuer> a package is written with: the organisation the signing
/// certificate was made out to, unless the composition arrived with its own.
final class DCPIssuerNameTests: XCTestCase {

    func testAnEmptyIssuerTakesTheSigningOrganisation() {
        XCTAssertEqual(DCPIssuerName.resolve("", organization: "Studio Lumière"), "Studio Lumière")
        XCTAssertEqual(DCPIssuerName.resolve("  ", organization: " Studio Lumière "), "Studio Lumière")
    }

    /// Every project saved by 1.4.3 and earlier carries the old constant on
    /// the compositions it assembled. It was never a name anyone chose.
    func testThePlaceholderOfEarlierProjectsIsNoIssuer() {
        XCTAssertEqual(DCPIssuerName.resolve("AlphaSub", organization: "Studio Lumière"), "Studio Lumière")
    }

    /// An imported composition says who made it; re-exporting keeps that.
    func testAnIssuerTheCompositionArrivedWithIsKept() {
        XCTAssertEqual(DCPIssuerName.resolve("Example Lab", organization: "Studio Lumière"), "Example Lab")
    }

    /// A signer never given a name carries the placeholder in its own
    /// certificate. The package then names the tool, not the other product.
    func testWithNoOrganisationAnywhereThePackageNamesTheApp() {
        XCTAssertEqual(DCPIssuerName.resolve("", organization: nil), "AlphaDCP")
        XCTAssertEqual(DCPIssuerName.resolve("", organization: ""), "AlphaDCP")
        XCTAssertEqual(DCPIssuerName.resolve("AlphaSub", organization: "AlphaSub"), "AlphaDCP")
        XCTAssertEqual(DCPIssuerName.name(forOrganization: "AlphaSub"), "AlphaDCP")
    }
}
