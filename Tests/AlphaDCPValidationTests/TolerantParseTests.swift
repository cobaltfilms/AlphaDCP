import XCTest
@testable import AlphaDCPValidation

/// The governing property of this engine: **it never dies on a broken
/// package**. A DCP that will not open is exactly the one an operator most
/// needs a report about, so every parse failure has to arrive as a finding
/// with a filename on it — never as a thrown error, and never as silence.
///
/// ClairMeta fails this bar (it drops unparseable XML without a word), which
/// is why these tests exist before any conformance rule does.
final class TolerantParseTests: XCTestCase {

    func testTruncatedCPLBecomesAFindingNotACrash() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) { $0.truncateXML = ["CPL": 200] }

        let report = ValidationEngine.validate(packageURL: pkg.root)

        // A file too broken to parse has no root element, so it cannot be
        // classified as a CPL — it is reported by filename instead. What must
        // never happen is the file quietly falling out of the report.
        let parse = report.findings.filter { $0.ruleID == "PARSE-XML" }
        XCTAssertEqual(parse.count, 1)
        XCTAssertEqual(parse.first?.severity, .error)
        XCTAssertTrue(parse.first?.message.hasPrefix("CPL_") ?? false,
                      "the finding must name the file: \(parse.first?.message ?? "—")")
        XCTAssertTrue(parse.first?.message.contains("well-formed") ?? false,
                      "the finding must say what is wrong: \(parse.first?.message ?? "—")")
        // And the rest of the package still got checked.
        XCTAssertGreaterThan(report.totalChecks, 0)
    }

    func testAnUnreadableCPLIsNotReportedAsAMissingCPL() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) { $0.truncateXML = ["CPL": 200] }

        let report = ValidationEngine.validate(packageURL: pkg.root)

        // One defect, one finding. "The package has no composition" would be
        // both a duplicate and a lie — the composition is right there.
        XCTAssertFalse(report.findings.contains { $0.ruleID == "ST429-2-CPL-PRESENT" })
    }

    func testTruncatedPKLStillLetsTheAssetMapBeChecked() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) { $0.truncateXML = ["PKL": 150] }

        let report = ValidationEngine.validate(packageURL: pkg.root)

        let parse = try XCTUnwrap(report.findings.first { $0.ruleID == "PARSE-XML" })
        XCTAssertTrue(parse.message.hasPrefix("PKL_"), parse.message)
        // The ASSETMAP parsed, so its own rules ran and passed.
        XCTAssertTrue(report.outcomes.contains {
            $0.rule == "ST429-9-ASSET-PRESENT" && $0.status == .pass
        })
    }

    func testMissingAssetMapIsReportedRatherThanRefused() throws {
        let tmp = TempDir()
        let folder = tmp.url.appendingPathComponent("NotADCP", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "hello".write(to: folder.appendingPathComponent("readme.txt"),
                          atomically: true, encoding: .utf8)

        let report = ValidationEngine.validate(packageURL: folder)

        XCTAssertEqual(report.verdict, .failed)
        let f = try XCTUnwrap(report.errors.first)
        XCTAssertEqual(f.ruleID, "PARSE-ASSETMAP")
        XCTAssertTrue(f.message.contains("not a DCP"))
    }

    func testAnXMLWithTheWrongRootElementSaysWhatItActuallyIs() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url)
        // Overwrite the ASSETMAP with well-formed XML that is not an AssetMap.
        try "<?xml version=\"1.0\"?><Nonsense><Id>x</Id></Nonsense>"
            .write(to: pkg.root.appendingPathComponent("ASSETMAP.xml"),
                   atomically: true, encoding: .utf8)

        let report = ValidationEngine.validate(packageURL: pkg.root)

        let f = try XCTUnwrap(report.findings.first { $0.ruleID == "PARSE-ASSETMAP" })
        XCTAssertTrue(f.message.contains("<Nonsense>"), f.message)
        XCTAssertTrue(f.message.contains("expected <AssetMap>"), f.message)
    }

    func testAHealthyPackagePassesEverything() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url)

        // Thorough, minus the frame scan: the synthetic picture track is a
        // placeholder, not JPEG 2000, and the scan would rightly say so.
        var options = ValidationOptions.thorough
        options.j2kScan = .none
        let report = ValidationEngine.validate(packageURL: pkg.root, options: options)

        XCTAssertEqual(report.verdict, .success,
                       "unexpected findings: " + report.findings.map(\.message).joined(separator: " | "))
        XCTAssertTrue(report.parseFindings.isEmpty)
        XCTAssertEqual(report.packageKind, .ov)
        XCTAssertTrue(report.isSMPTE)
    }

    func testBareUUIDsAreFlaggedButDoNotStopTheParse() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) { $0.bareUUIDs = true }

        let report = ValidationEngine.validate(packageURL: pkg.root)

        XCTAssertTrue(report.warnings.contains { $0.ruleID == "ST429-URN-UUID-FORM" })
        // Crucially: the ids still resolved, so integrity still ran.
        XCTAssertTrue(report.outcomes.contains {
            $0.rule == "ST429-8-SIZE" && $0.status == .pass
        })
    }

    func testBv21DeclarationIsDetectedOnlyWhenTheExactTripleIsPresent() throws {
        let tmp = TempDir()
        let plain = try SyntheticPackage.make(named: "PLAIN", in: tmp.url)
        let bv21 = try SyntheticPackage.make(named: "BV21", in: tmp.url) { $0.declaresBv21 = true }

        XCTAssertFalse(ValidationEngine.validate(packageURL: plain.root).declaresBv21)
        XCTAssertTrue(ValidationEngine.validate(packageURL: bv21.root).declaresBv21)
    }

    func testVersionFileMissingAssetsAreNotReportedAsErrors() throws {
        let tmp = TempDir()
        let vf = try SyntheticPackage.make(named: "FILM_VF", in: tmp.url) {
            $0.omitFromPackage = ["picture", "sound"]
        }

        let report = ValidationEngine.validate(packageURL: vf.root)

        XCTAssertEqual(report.packageKind, .vf)
        XCTAssertTrue(report.errors.isEmpty,
                      "a VF must not fail for being a VF: " + report.errors.map(\.message).joined(separator: " | "))
        XCTAssertEqual(report.notes.filter { $0.ruleID == "ST429-8-PKL-COVERS-CPL" }.count, 2)
    }
}
