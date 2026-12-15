import XCTest
import AlphaSubDCPRead
@testable import AlphaDCPApp

/// What the Quality Control views count, and the words they count it in:
/// checks, never messages, and a singular for one.
@MainActor
final class QCWordingTests: XCTestCase {

    typealias Check = DCPValidator.CheckResult

    /// One check failing on five files, one with a warning, two passing.
    private func report() -> DCPValidator.Report {
        let failing = Check(name: "Hash of every asset matches the packing list", identifier: "check_assets_pkl_hash",
                            category: .packingList, reference: "SMPTE ST 429-8:2007 6.3",
                            messages: (1...5).map { .init(level: .error, text: "Hash mismatch for reel\($0).mxf") })
        let warning = Check(name: "First Timed Text Event greater than 4s", identifier: "check_subtitle_cpl_first_tt_event",
                            category: .timedText, reference: "SMPTE RDD 52:2020 7.2.4",
                            messages: [.init(level: .warning, text: "First event at 00:00:01:22")])
        let passing = [Check(name: "Asset map", identifier: "check_assetmap", category: .package),
                       Check(name: "Sound", identifier: "check_sound", category: .sound)]
        return DCPValidator.Report(packageName: "Demo_FTR", checks: [failing, warning] + passing)
    }

    func testOneFailingCheckOnFiveFilesIsOneError() {
        let report = report()
        XCTAssertEqual(report.errors.count, 5, "the report still keeps every message")
        let counts = QCWording.Counts(report: report)
        XCTAssertEqual(counts, QCWording.Counts(failed: 1, warnings: 1, passed: 2))
        XCTAssertEqual(QCWording.sentence(report), "QC found 1 error.")
        XCTAssertEqual(QCWording.verdict(report), "Failed")
    }

    func testTheStatusBarStripCountsTheSameChecks() {
        let state = DCPQCMatrixState(report: report())
        XCTAssertEqual(state.errors, 1)
        XCTAssertEqual(state.warnings, 1)
    }

    func testCountsHaveASingular() {
        XCTAssertEqual(QCWording.errors(1), "1 error")
        XCTAssertEqual(QCWording.errors(5), "5 errors")
        XCTAssertEqual(QCWording.warnings(1), "1 warning")
        XCTAssertEqual(QCWording.warnings(2), "2 warnings")
        XCTAssertEqual(QCWording.passed(1), "1 passed")
        XCTAssertEqual(QCWording.passed(16), "16 passed")
        XCTAssertEqual(QCWording.didNotApply(1), "1 did not apply")
        XCTAssertEqual(QCWording.errors(0), "No errors")
        XCTAssertEqual(QCWording.warnings(0), "No warnings")
        XCTAssertEqual(QCWording.passed(0), "None passed")
    }

    func testAFamilyShowsItsWorstOutcomeFirst() {
        XCTAssertEqual(QCWording.Result(.init()), .notChecked)
        XCTAssertEqual(QCWording.Result(.init(failed: 1, warnings: 2, passed: 3)), .errors(1))
        XCTAssertEqual(QCWording.Result(.init(warnings: 2, passed: 3)), .warnings(2))
        XCTAssertEqual(QCWording.Result(.init(passed: 3, skipped: 1)), .passed(3))
        XCTAssertEqual(QCWording.Result(.init(skipped: 4)), .didNotApply(4))
        XCTAssertEqual(QCWording.Result(.init()).number, "\u{2014}")
        XCTAssertEqual(QCWording.tally(.init(failed: 1, passed: 3)), "1 error · 3 passed")
        XCTAssertEqual(QCWording.tally(.init()), "not checked")
    }

    func testSentencesCountChecks() {
        var report = report()
        report.checks.removeFirst()
        XCTAssertEqual(QCWording.sentence(report), "QC passed with 1 warning.")
        XCTAssertEqual(QCWording.verdict(report), "Passed with warnings")
        // A second run of the same check is the same check: still one.
        report.checks.append(report.checks[0])
        XCTAssertEqual(QCWording.sentence(report), "QC passed with 1 warning.")
        var other = report.checks[0]
        other.identifier = "check_subtitle_other"
        other.name = "Another subtitle check"
        report.checks.append(other)
        XCTAssertEqual(QCWording.sentence(report), "QC passed with 2 warnings.")
        report.checks.removeAll { $0.status == .warn }
        XCTAssertEqual(QCWording.verdict(report), "Passed")
    }

    /// The French catalog has a singular and a plural, and no "(s)".
    func testFrenchCountsReadAsSentences() {
        RenderLocalization.begin("fr")
        defer { RenderLocalization.end() }
        XCTAssertEqual(QCWording.warnings(1), "1 avertissement")
        XCTAssertEqual(QCWording.errors(5), "5 erreurs")
        XCTAssertEqual(QCWording.errors(1), "1 erreur")
        XCTAssertEqual(QCWording.errors(0), "Aucune erreur", "French has no plural for none")
        XCTAssertEqual(QCWording.sentence(report()), "Le contrôle a trouvé 1 erreur.")
        XCTAssertEqual(DCPFindings.displayClause("structural"), "structure")
        XCTAssertEqual(DCPFindings.displayClause("RDD 52 §7.2.5"), "RDD 52 §7.2.5")
    }

    func testAMessageNamingAFileIsCutAroundTheName() {
        let parts = QCWording.fileName(in: "Hash mismatch for j2c_00000000_reel1.mxf, expected abc")
        XCTAssertEqual(parts?.before, "Hash mismatch for ")
        XCTAssertEqual(parts?.name, "j2c_00000000_reel1.mxf")
        XCTAssertEqual(parts?.after, ", expected abc")
        XCTAssertEqual(QCWording.fileName(in: "Missing /Volumes/X/CPL.xml")?.name, "/Volumes/X/CPL.xml")
        XCTAssertFalse(QCWording.namesAFile("First Timed Text event of CPL happens earlier than 4 seconds: 00:00:01:22"))
        XCTAssertFalse(QCWording.namesAFile("The package is not signed."))
        XCTAssertTrue(QCWording.namesAFile("Font (arial.ttf) not found"))
    }

    /// Every summary label holds on one line in the narrow column, in each
    /// interface language: every field of the group is the same height.
    func testSummaryLabelsFitTheNarrowColumnInEveryLanguage() {
        for language in ["en", "fr", "de", "nl", "es", "pt", "it"] {
            if language != "en" { RenderLocalization.begin(language) }
            let labels = [String(localized: "Package"), String(localized: "Standard"), String(localized: "Checks"),
                          String(localized: "Analysis"), String(localized: "Keys"), String(localized: "Report")]
            let width = QCSummaryGroup.labelWidth(for: labels, cap: .infinity)
            XCTAssertLessThanOrEqual(width, QCGrid.labelNarrow, "\(language): \(labels)")
            if language != "en" { RenderLocalization.end() }
        }
    }

    /// A file name goes under its words when beside them its distinguishing
    /// end would be cut, and for every message of the check at once.
    func testAFileNameTakesItsOwnLineWhenItsEndWouldBeLost() {
        let messages: [DCPValidator.CheckResult.Message] = (1...5).map {
            .init(level: .error, text: "Hash mismatch for j2c_00000000-1111-4222-8333-44444444444\($0)_reel\($0).mxf")
        }
        XCTAssertTrue(QCMessageRow.needsOwnLineForNames(messages, width: 150), "the navigator at 220 pt")
        XCTAssertFalse(QCMessageRow.needsOwnLineForNames(messages, width: 600), "the window")
        XCTAssertFalse(QCMessageRow.needsOwnLineForNames(messages, width: 0), "not measured yet")
        let sentence = [DCPValidator.CheckResult.Message(level: .warning, text: "The package is not signed.")]
        XCTAssertFalse(QCMessageRow.needsOwnLineForNames(sentence, width: 100), "no file name, nothing to keep")
    }
}
