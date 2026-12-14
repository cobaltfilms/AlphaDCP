import XCTest
import AlphaSubDCPRead
@testable import AlphaDCPApp
@testable import AlphaDCPKit

/// What a project keeps of an imported CPL's own words, and how the KDM
/// window reads a time zone — both found by driving the app on 2026-11-10.
@MainActor
final class ImportedMetadataTests: XCTestCase {

    /// "Full content title" is ST 429-16's FullContentTitleText. It was filled
    /// from the CPL's ContentTitleText — the DCNC name — and an Update DCP
    /// then wrote that name over the package's own short title.
    func testTheFullContentTitleIsTheOneTheCPLDeclares() {
        var composition = DCPComposition(uuid: UUID(), standard: .smpte,
                                         title: "SampleFilm_FTR_F-166_FR-XX_FR_51_2K_STU_20260828_CBT_SMPTE_OV")
        composition.metadata.fullContentTitleText = "SampleFilm"
        XCTAssertEqual(AlphaDCPModel.cplMetadata(importedFrom: composition).contentTitleText, "SampleFilm")

        // A CPL with no metadata asset has only its title to offer.
        composition.metadata.fullContentTitleText = nil
        XCTAssertEqual(AlphaDCPModel.cplMetadata(importedFrom: composition).contentTitleText,
                       composition.title)
    }

    func testADuplicatedCPLGetsANameOfItsOwn() {
        let first = AlphaDCPModel.duplicateTitle(of: "Film", among: ["Film"])
        XCTAssertNotEqual(first, "Film")
        let second = AlphaDCPModel.duplicateTitle(of: "Film", among: ["Film", first])
        XCTAssertNotEqual(second, first)
        XCTAssertFalse(["Film", first].contains(second))
    }

    /// Choosing the cinema's zone keeps the time that was typed and moves the
    /// instant — not the reverse.
    func testChangingTheZoneKeepsTheTypedTime() throws {
        let brussels = try XCTUnwrap(TimeZone(identifier: "Europe/Brussels"))
        let montreal = try XCTUnwrap(TimeZone(identifier: "America/Toronto"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = brussels
        let typed = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 0, minute: 0)))

        let moved = KeyIssueView.sameWallClock(typed, from: brussels, to: montreal)
        calendar.timeZone = montreal
        let parts = calendar.dateComponents([.day, .hour, .minute], from: moved)
        XCTAssertEqual(parts.day, 20)
        XCTAssertEqual(parts.hour, 0)
        XCTAssertEqual(parts.minute, 0)
        XCTAssertEqual(moved.timeIntervalSince(typed), 6 * 3600, "midnight in Montréal is six hours after Brussels'")
        XCTAssertEqual(KeyIssueView.sameWallClock(moved, from: montreal, to: brussels), typed)
    }
}
