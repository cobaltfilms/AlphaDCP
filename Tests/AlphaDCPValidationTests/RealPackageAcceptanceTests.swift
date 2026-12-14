import XCTest
@testable import AlphaDCPValidation

/// Acceptance against real packages, which synthetic fixtures cannot replace:
/// every fixture in this suite was written by the same mind that wrote the
/// parser, so a shared wrong assumption would pass both. Real DCPs authored by
/// easyDCP and by our own writer are the only check on that.
///
/// Skipped unless `ALPHADCP_TEST_DCP_ROOT` points at a folder holding DCPs, so
/// the suite stays green on a machine that has none. The packages this was
/// developed against are a set of real packages of one short film, four of
/// which have easyDCP 4.3.4 validation reports beside them (three Success,
/// one Warning). Such material is not distributed with this repository.
final class RealPackageAcceptanceTests: XCTestCase {

    private var root: URL {
        get throws {
            guard let path = ProcessInfo.processInfo.environment["ALPHADCP_TEST_DCP_ROOT"],
                  FileManager.default.fileExists(atPath: path) else {
                throw XCTSkip("Set ALPHADCP_TEST_DCP_ROOT to a folder containing DCPs.")
            }
            return URL(fileURLWithPath: path)
        }
    }

    func testFindsTheRealPackages() throws {
        let root = try self.root
        let found = PackageDiscovery.discover(at: root)
        XCTAssertFalse(found.isEmpty, "no DCP found under \(root.path)")
        for pkg in found {
            XCTAssertFalse(pkg.cplURLs.isEmpty, "\(pkg.name) has no CPL")
            XCTAssertFalse(pkg.pklURLs.isEmpty, "\(pkg.name) has no PKL")
            XCTAssertTrue(pkg.unreadableXML.isEmpty,
                          "\(pkg.name) has unreadable XML: \(pkg.unreadableXML.map(\.url.lastPathComponent))")
        }
    }

    /// The bar: a package easyDCP passes must produce
    /// zero errors here. A false error is worse than a missed check — it is
    /// how an operator learns to ignore the validator.
    ///
    /// One deliberate exception, `intentionalDivergences`: rules we added
    /// BECAUSE easyDCP's validator is too lenient — real defects it passes
    /// that a lab then rejects. The reference case is the ExampleFilm
    /// set (easyDCP report says Success; the lab rejected the marker track's
    /// IntrinsicDuration, written as the LFOC offset instead of the reel
    /// duration). Those errors are printed, not failed on; everything else
    /// must still be silent.
    /// `ST429-16-SOUND-CONFIG-SYMBOLS` joins them for the same reason: the
    /// one delivery in that set declares `51/L,R,C,LFE,LsLss,RsRss`, which
    /// names two channels no symbol register defines. easyDCP reports Success
    /// — its XSD types the element as a bare `xs:string`, and ClairMeta does
    /// not read it at all.
    static let intentionalDivergences: Set<String> = [
        "ST429-7-MARKER-IN-RANGE",
        "ST429-7-MARKER-TRACK-SPAN",
        "ST429-16-SOUND-CONFIG-SYMBOLS",
    ]

    /// Metadata-only copies are excluded, and this is a real distinction rather
    /// than a convenience: a folder holding a package's XML with its essence
    /// left on the delivery drive genuinely *is* missing the files its ASSETMAP
    /// lists, and saying so is the correct answer. It is simply not the fixture
    /// this test is about. Which ones were skipped is printed, because a test
    /// that quietly narrowed its own subject would read as broader coverage
    /// than it has.
    func testKnownGoodPackagesProduceNoErrors() throws {
        let reports = ValidationEngine.validateTree(at: try root, options: .quick)
        XCTAssertFalse(reports.isEmpty)

        var checked = 0
        for report in reports {
            let missingEssence = report.findings.contains {
                $0.ruleID == "ST429-9-ASSET-PRESENT"
                    && !($0.assetPath?.lowercased().hasSuffix(".xml") ?? true)
            }
            if missingEssence {
                print("skipped (metadata-only copy, essence not on disk): \(report.packageName)")
                continue
            }
            checked += 1
            let errors = report.errors
            let divergences = errors.filter { Self.intentionalDivergences.contains($0.ruleID) }
            for d in divergences {
                print("known divergence from easyDCP's bar in \(report.packageName): [\(d.ruleID)] \(d.message)")
            }
            let unexpected = errors.filter { !Self.intentionalDivergences.contains($0.ruleID) }
            XCTAssertTrue(unexpected.isEmpty,
                          "\(report.packageName): " + unexpected.map { "[\($0.ruleID)] \($0.message)" }
                              .joined(separator: " | "))
        }
        XCTAssertGreaterThan(checked, 0, "every package on this machine was skipped")
        print("validated \(checked) complete package(s) of \(reports.count) found")
    }

    /// The complementary half: a metadata-only copy must be reported as such,
    /// and for the right reason. Silence about a package whose essence is
    /// absent would be the more dangerous outcome — it is exactly the state a
    /// half-finished drive copy leaves behind.
    func testAMetadataOnlyCopyIsReportedAsMissingItsEssence() throws {
        let reports = ValidationEngine.validateTree(at: try root, options: .quick)
        let incomplete = reports.filter { report in
            report.findings.contains {
                $0.ruleID == "ST429-9-ASSET-PRESENT"
                    && !($0.assetPath?.lowercased().hasSuffix(".xml") ?? true)
            }
        }
        try XCTSkipIf(incomplete.isEmpty, "no metadata-only copy on this machine")
        for report in incomplete {
            XCTAssertEqual(report.verdict, .failed)
            // And nothing else went wrong with it: the XML of a metadata-only
            // copy is still a valid package description.
            let otherErrors = report.errors.filter { $0.ruleID != "ST429-9-ASSET-PRESENT" }
            XCTAssertTrue(otherErrors.isEmpty,
                          "\(report.packageName) also reported: "
                          + otherErrors.map { "[\($0.ruleID)] \($0.message)" }.joined(separator: " | "))
        }
    }

    /// Structure is parsed, not merely tolerated: every real CPL must yield
    /// reels with picture and sound, an edit rate, and a resolvable id.
    func testRealCompositionsParseCompletely() throws {
        for ctx in PackageContextBuilder.build(at: try root, options: .quick) {
            for cpl in ctx.cpls {
                XCTAssertNotNil(cpl.id, "\(cpl.url.lastPathComponent) has no parseable Id")
                XCTAssertNotNil(cpl.contentTitleText)
                XCTAssertFalse(cpl.reels.isEmpty)
                XCTAssertNotNil(cpl.editRate, "\(cplName(cpl)) has no edit rate")
                for (index, reel) in cpl.reels.enumerated() {
                    XCTAssertNotNil(reel.picture, "\(cplName(cpl)) reel \(index + 1) has no picture")
                    XCTAssertNotNil(reel.sound, "\(cplName(cpl)) reel \(index + 1) has no sound")
                }
            }
        }
    }
}
