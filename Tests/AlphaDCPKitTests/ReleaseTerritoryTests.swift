import XCTest
import AlphaSubDCPRead
import AlphaSubDCPWrite
@testable import AlphaDCPKit

/// #42: "INT" (the naming code) or "001" (the CPL's) — either is accepted
/// where it is typed, both are shown, and what is stored is what is written.
final class ReleaseTerritoryTests: XCTestCase {

    func testInternationalReadsInEitherSpelling() {
        for typed in ["INT", "int", " 001 "] {
            let territory = DCPReleaseTerritory.parse(typed)
            XCTAssertEqual(territory?.isdcf, "INT", typed)
            XCTAssertEqual(territory?.cpl, "001", typed)
        }
        let label = DCPReleaseTerritory.parse("001")?.menuLabel ?? ""
        XCTAssertTrue(label.contains("INT") && label.contains("001"), label)
        XCTAssertEqual(DCPReleaseTerritory.parse("INT")?.cplLabel.hasPrefix("001"), true)
    }

    func testACountryIsTheSameInBoth() {
        let territory = DCPReleaseTerritory.parse("be")
        XCTAssertEqual(territory?.isdcf, "BE")
        XCTAssertEqual(territory?.cpl, "BE")
        XCTAssertNotNil(territory?.name)
    }

    func testEmptyIsNotATerritory() {
        XCTAssertNil(DCPReleaseTerritory.parse(nil))
        XCTAssertNil(DCPReleaseTerritory.parse("  "))
    }

    private func writtenByEveryWriter(_ stored: String) -> [String?] {
        let composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "ExampleFilm",
                                         reels: [DCPReel(uuid: UUID())])
        var project = DCPProject(title: "ExampleFilm", compositions: [composition])
        project.cplMetadata.releaseTerritory = stored
        let exported = DCPExportPlanner.compositionMetadata(from: project, composition: composition,
                                                            packageName: "ExampleFilm").releaseTerritory
        let updated = DCPExportPlanner.updateRequest(project: project, composition: composition)
            .metadata?.releaseTerritory
        return [exported, updated]
    }

    /// Every writer applies the shared writer's one rule — trimmed, a
    /// registry name code as its CPL tag — and nothing else. Since
    /// AlphaShared's 2026-12 follow-ups that rule maps UK and the other
    /// registry pairs as well as INT; free text and country codes are
    /// written as stored.
    func testEveryWriterWritesTheStoredValueByTheSharedRule() {
        let cases: [(stored: String, written: String)] = [
            ("UK", "GB"), (" be ", "be"), ("Worldwide", "Worldwide"), ("GB", "GB"),
            ("INT", "001"), ("int", "001"), ("001", "001"), ("FR", "FR"),
            ("NAM", "003"), ("LAS", "419"), ("ANT", "AN"), ("CS", "RS"), ("CUW", "CW"),
        ]
        for c in cases {
            XCTAssertEqual(writtenByEveryWriter(c.stored), [c.written, c.written], c.stored)
            XCTAssertEqual(c.written, DCPPackageWriter.CompositionMetadata.releaseTerritory(isdcf: c.stored),
                           "the shared writer's own rule")
        }
    }

    func testTheCommonTerritoriesStartWithInternational() {
        XCTAssertEqual(DCPReleaseTerritory.common.first?.cpl, "001")
    }

    /// The registry's pairs, both ways.
    func testTheUnitedKingdomIsUKInTheNameAndGBInTheCPL() {
        for typed in ["UK", "gb"] {
            XCTAssertEqual(DCPReleaseTerritory.parse(typed)?.isdcf, "UK", typed)
            XCTAssertEqual(DCPReleaseTerritory.parse(typed)?.cpl, "GB", typed)
        }
        for pair in DCPReleaseTerritory.differingCodes {
            XCTAssertEqual(DCPReleaseTerritory.parse(pair.cpl)?.isdcf, pair.isdcf)
            XCTAssertEqual(DCPReleaseTerritory.parse(pair.isdcf)?.cpl, pair.cpl)
        }
    }

    /// The table is AlphaShared's: every registry pair, not only INT and UK,
    /// in both directions and wherever a territory is typed or derived.
    func testEveryRegistryPairIsReadBothWays() {
        let pairs: [(isdcf: String, cpl: String)] = [
            ("INT", "001"), ("UK", "GB"), ("NAM", "003"), ("LAS", "419"),
            ("ANT", "AN"), ("CS", "RS"), ("CUW", "CW"),
        ]
        XCTAssertEqual(DCPReleaseTerritory.differingCodes.map { "\($0.isdcf)/\($0.cpl)" },
                       DCPPackageWriter.CompositionMetadata.isdcfTerritoryPairs.map { "\($0.name)/\($0.cpl)" },
                       "the shared table, not a copy")
        for pair in pairs {
            for typed in [pair.isdcf, pair.cpl, pair.isdcf.lowercased(), " \(pair.cpl) "] {
                XCTAssertEqual(DCPReleaseTerritory.parse(typed)?.isdcf, pair.isdcf, typed)
                XCTAssertEqual(DCPReleaseTerritory.parse(typed)?.cpl, pair.cpl, typed)
                XCTAssertEqual(DCPReleaseTerritory.cplInput(typed), pair.cpl, typed)
                XCTAssertEqual(DCPReleaseTerritory.nameInput(typed), pair.isdcf, typed)
            }
            XCTAssertEqual(DCPReleaseTerritory.cplCode(fromName: pair.isdcf), pair.cpl, pair.isdcf)
            XCTAssertEqual(DCPReleaseTerritory.cplCode(fromName: pair.cpl), pair.cpl, pair.cpl)
            XCTAssertEqual(DCPReleaseTerritory.nameFix(for: pair.cpl), pair.isdcf, pair.cpl)
            XCTAssertNil(DCPReleaseTerritory.nameFix(for: pair.isdcf), pair.isdcf)
            XCTAssertNil(DCPReleaseTerritory.cplFix(for: pair.cpl), pair.cpl)
            XCTAssertNil(DCPReleaseTerritory.cplFix(for: pair.isdcf),
                         "\(pair.isdcf) is written \(pair.cpl) by the shared rule: nothing to fix")
            XCTAssertFalse(DCPReleaseTerritory.nameAndCPLDisagree(cpl: pair.cpl, name: pair.isdcf))
        }
    }

    /// The mapping runs where a territory is typed or chosen.
    func testTypedAndChosenTerritoriesAreStoredInTheFieldsOwnCode() {
        XCTAssertEqual(DCPReleaseTerritory.cplInput("UK"), "GB")
        XCTAssertEqual(DCPReleaseTerritory.cplInput("int"), "001")
        XCTAssertEqual(DCPReleaseTerritory.cplInput("be"), "BE")
        XCTAssertEqual(DCPReleaseTerritory.cplInput(" Worldwide "), "Worldwide", "free text is not rewritten")
        XCTAssertNil(DCPReleaseTerritory.cplInput("  "))
        XCTAssertEqual(DCPReleaseTerritory.nameInput("001"), "INT")
        XCTAssertEqual(DCPReleaseTerritory.nameInput("GB"), "UK")
        XCTAssertEqual(DCPReleaseTerritory.nameInput("Worldwide"), "Worldwide")
        let codes = DCPReleaseTerritory.nameOptions.map(\.code)
        XCTAssertTrue(codes.contains("UK"), "United Kingdom is offered as UK for the name")
        XCTAssertFalse(codes.contains("GB"))
    }

    /// The CPL code taken from the naming helper when the CPL states none.
    func testTheNamesCodeBecomesTheCPLsWhenTheCPLStatesNone() {
        XCTAssertEqual(DCPReleaseTerritory.cplCode(fromName: "UK"), "GB")
        XCTAssertEqual(DCPReleaseTerritory.cplCode(fromName: "INT"), "001")
        XCTAssertEqual(DCPReleaseTerritory.cplCode(fromName: "GB"), "GB", "an imported _GB_ name as main wrote it")
        XCTAssertEqual(DCPReleaseTerritory.cplCode(fromName: "be"), "be", "as main wrote it")
        XCTAssertNil(DCPReleaseTerritory.cplCode(fromName: " "))
    }

    /// A stored or imported value the registry spells otherwise is flagged
    /// with its fix, not rewritten.
    ///
    /// A stored UK is no longer one of them for the CPL: the shared writer
    /// rule writes it GB (AlphaShared 2026-12 follow-ups).
    func testValuesTheRegistrySpellsOtherwiseAreFlagged() {
        XCTAssertEqual(DCPReleaseTerritory.cplFix(for: "be"), "BE")
        for fine in ["INT", "001", "GB", "UK", "BE", "Worldwide", nil] as [String?] {
            XCTAssertNil(DCPReleaseTerritory.cplFix(for: fine), fine ?? "nil")
        }
        XCTAssertEqual(DCPReleaseTerritory.nameFix(for: "GB"), "UK")
        XCTAssertEqual(DCPReleaseTerritory.nameFix(for: "001"), "INT")
        XCTAssertEqual(DCPReleaseTerritory.nameFix(for: "be"), "BE")
        for fine in ["INT", "UK", "BE", "Worldwide"] {
            XCTAssertNil(DCPReleaseTerritory.nameFix(for: fine), fine)
        }
    }

    /// The name takes the naming helper's territory, so FR typed here
    /// under a naming helper at INT is a disagreement the tab must flag.
    func testANameAndACPLForDifferentReleasesDisagree() {
        XCTAssertTrue(DCPReleaseTerritory.nameAndCPLDisagree(cpl: "FR", name: "INT"))
        XCTAssertFalse(DCPReleaseTerritory.nameAndCPLDisagree(cpl: "001", name: "INT"))
        XCTAssertFalse(DCPReleaseTerritory.nameAndCPLDisagree(cpl: "GB", name: "UK"))
        XCTAssertFalse(DCPReleaseTerritory.nameAndCPLDisagree(cpl: nil, name: "INT"))
    }

    // MARK: An imported territory the export corrects

    /// An imported CPL's `UK` is written `GB`, and the Metadata tab says so.
    func testAnImportedUKIsWrittenGBAndSaysSo() throws {
        XCTAssertEqual(DCPReleaseTerritory.written("UK"), "GB")
        let correction = try XCTUnwrap(DCPReleaseTerritory.exportCorrection(of: "UK"))
        XCTAssertEqual(correction.stated, "UK")
        XCTAssertEqual(correction.written, "GB")
        // The same for the registry's other pairs the writer maps; nothing added.
        XCTAssertEqual(DCPReleaseTerritory.exportCorrection(of: "INT")?.written, "001")
    }

    func testAnImportedGBSaysNothing() {
        XCTAssertNil(DCPReleaseTerritory.exportCorrection(of: "GB"))
        XCTAssertNil(DCPReleaseTerritory.exportCorrection(of: " GB "))
        XCTAssertNil(DCPReleaseTerritory.exportCorrection(of: "BE"))
        XCTAssertNil(DCPReleaseTerritory.exportCorrection(of: nil))
        XCTAssertNil(DCPReleaseTerritory.exportCorrection(of: ""))
    }

    /// The Metadata tab stores what it writes: a territory the operator sets,
    /// even typed `UK`, leaves no note.
    func testATerritoryTheOperatorSetsSaysNothing() {
        for typed in ["UK", "uk", "GB", "United Kingdom", "BE", "INT"] {
            XCTAssertNil(DCPReleaseTerritory.exportCorrection(of: DCPReleaseTerritory.cplInput(typed)), typed)
        }
    }
}
