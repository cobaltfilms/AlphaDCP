import XCTest
import AlphaSubDCPRead
import AlphaDCPValidation
@testable import AlphaDCPApp

/// Our own engine's findings, as rows of the one QC report.
///
/// The report reads everything off its checks — verdict, counters, the lists
/// the panel shows — so what has to hold here is small: each rule becomes a
/// row of the right family, with the level its findings carry, and nothing is
/// counted that did not run.
final class QCReportTests: XCTestCase {

    private func outcome(_ rule: String, _ name: String, clause: String = "SMPTE ST 428-7 §5.6",
                         status: RuleOutcome.Status = .pass,
                         _ findings: [Finding] = []) -> RuleOutcome {
        RuleOutcome(rule: rule, name: name, clause: clause, scope: .timedText,
                    status: status, findings: findings)
    }

    private func finding(_ severity: Severity, _ message: String, detail: String? = nil,
                         english: String? = nil, englishDetail: String? = nil) -> Finding {
        Finding(ruleID: "R", severity: severity, message: message, detail: detail,
                englishMessage: english, englishDetail: englishDetail)
    }

    func testARuleBecomesARowOfItsFamily() {
        let rows = TimedTextFontQC.checks(
            from: [outcome("ST428-7-FONT-PRESENT", "Every declared font is in the package")],
            category: .timedText)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].name, "Every declared font is in the package")
        XCTAssertEqual(rows[0].identifier, "ST428-7-FONT-PRESENT")
        XCTAssertEqual(rows[0].category, .timedText)
        XCTAssertEqual(rows[0].reference, "SMPTE ST 428-7 §5.6")
        XCTAssertEqual(rows[0].source, .native)
        XCTAssertEqual(rows[0].status, .pass)
    }

    /// The level is the finding's own. A warning used to be filed with the
    /// notes while its row said WARN — one of the ways the report came to
    /// contradict itself.
    func testAFindingKeepsItsLevel() {
        let rows = TimedTextFontQC.checks(from: [
            outcome("A", "a", status: .fail, [finding(.error, "broken")]),
            outcome("B", "b", status: .warn, [finding(.warning, "odd")]),
            outcome("C", "c", [finding(.info, "measured")]),
            outcome("D", "d", [finding(.recommended, "could be better")]),
        ], category: .picture)
        XCTAssertEqual(rows.map(\.status), [.fail, .warn, .note, .note])

        let report = DCPValidator.Report(packageName: "P").merging(.init(checks: rows))
        XCTAssertEqual(report.errors.map(\.message), ["broken"])
        XCTAssertEqual(report.warnings.map(\.message), ["odd"])
        XCTAssertEqual(report.info.map(\.message), ["measured", "could be better"])
        XCTAssertEqual(report.verdict, .failed)
        XCTAssertFalse(report.valid)
    }

    /// A package with no subtitles did not pass the font checks: they had
    /// nothing to look at. The row says so and is not counted.
    func testARuleThatDidNotApplyIsNotACheckThatPassed() {
        let rows = TimedTextFontQC.checks(from: [
            outcome("ST428-7-FONT-COVERAGE", "Embedded fonts cover the subtitle text", status: .skipped),
            outcome("ST428-7-FONT-PRESENT", "Every declared font is in the package"),
        ], category: .timedText)
        XCTAssertEqual(rows.map(\.status), [.skipped, .pass])
        let report = DCPValidator.Report(packageName: "P").merging(.init(checks: rows))
        XCTAssertEqual(report.totalChecks, 1)
        XCTAssertEqual(report.passedChecks, 1)
        XCTAssertEqual(report.tally.skipped, 1)
        XCTAssertTrue(report.htmlReport(application: "AlphaDCP").contains(">N/A<"))
    }

    /// The panel shows the finding in the app's language; the exported report
    /// shows the English it was written in.
    func testTheReportCarriesTheEnglishOfATranslatedFinding() {
        let rows = TimedTextFontQC.checks(from: [
            outcome("ST428-7-FONT-PRESENT", "Every declared font is in the package", status: .fail, [
                finding(.error, "sub.xml affiche du texte mais n'embarque aucune police utilisable.",
                        detail: "Le document ne déclare aucun LoadFont.",
                        english: "sub.xml renders text but carries no usable font.",
                        englishDetail: "The document declares no LoadFont."),
            ]),
        ], category: .timedText)
        XCTAssertEqual(rows[0].messages[0].text,
                       "sub.xml affiche du texte mais n'embarque aucune police utilisable. Le document ne déclare aucun LoadFont.")
        XCTAssertEqual(rows[0].messages[0].reportText,
                       "sub.xml renders text but carries no usable font. The document declares no LoadFont.")
    }

    /// A finding written in English only is its own report text.
    func testAnUntranslatedFindingIsItsOwnReportText() {
        let rows = TimedTextFontQC.checks(from: [
            outcome("J2K", "JPEG 2000 bit rate", [finding(.info, "average 103.2 Mb/s", detail: "Over all frames.")]),
        ], category: .picture)
        XCTAssertEqual(rows[0].messages[0].reportText, "average 103.2 Mb/s Over all frames.")
        XCTAssertEqual(rows[0].messages[0].text, rows[0].messages[0].reportText)
    }

    // MARK: A real package, on demand
    //
    // QC_PACKAGE=<a DCP folder>  QC_OUT=<where to write the report>
    // [QC_DEEP=1]  [QC_ASDCP_INFO=<path to asdcp-info>]
    //
    // Runs both engines exactly as the QC button does and writes the page, so
    // it can be looked at in a browser. Reads the package; writes only QC_OUT.

    func testRunTheWholeQCOnAPackage() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let package = env["QC_PACKAGE"], let output = env["QC_OUT"] else {
            throw XCTSkip("set QC_PACKAGE and QC_OUT to run the QC on a real package")
        }
        // The test runner is not the app, so the bundled asdcp tools are not
        // beside it; QC_ASDCP_INFO points at an asdcp-info (with asdcp-unwrap
        // next to it), which both engines then use as the app uses its own.
        if let tool = env["QC_ASDCP_INFO"] {
            MXFProbe.asdcpInfoOverride = tool
            addTeardownBlock { MXFProbe.asdcpInfoOverride = nil }
        }
        let start = Date()
        let report = await TimedTextFontQC.report(packageURL: URL(fileURLWithPath: package),
                                                  deep: env["QC_DEEP"] == "1", contentKeys: [])
        print("QC took \(Date().timeIntervalSince(start)) s — \(report.summary) — tally \(report.tally)")
        try Data(report.htmlReport(application: "AlphaDCP 1.4.3").utf8)
            .write(to: URL(fileURLWithPath: output))
    }
}
