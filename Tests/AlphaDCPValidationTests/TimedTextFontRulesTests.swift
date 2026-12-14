import XCTest
@testable import AlphaDCPValidation

// MARK: - QC has to look inside the font
//
// A package can pass every structural check and still show blank where an
// accent belongs. That is what happened: a Dutch VF shipped carrying the
// English delivery's subset font, QC here called it valid, and easyDCP failed
// it at the lab —
//
//   Code 35158: One or more characters required by the timed text are missing
//   in the Font file. Missing characters: 'Ë', 'ç', 'ë', 'ï'
//
// These tests hold the three halves of the answer: the defect is an error, a
// clean package stays quiet, and — the one that keeps the other two honest —
// an asset we could NOT open is reported as unchecked rather than passed.

final class TimedTextFontRuleTests: XCTestCase {

    private func context(_ facts: [PackageContext.TimedTextFontFact]) -> PackageContext {
        let root = URL(fileURLWithPath: "/tmp/pkg")
        var ctx = PackageContext(package: DiscoveredPackage(
            rootURL: root,
            assetMapURL: root.appendingPathComponent("ASSETMAP.xml"),
            pklURLs: [], cplURLs: []))
        ctx.timedTextFontFacts = facts
        return ctx
    }

    private func fact(status: PackageContext.TimedTextFontFact.Status,
                      missing: [String] = [],
                      declared: [String] = [],
                      unresolved: [String] = [],
                      resolved: Int = 1) -> PackageContext.TimedTextFontFact {
        .init(assetID: UUID(), relativePath: "sub_nl.mxf", cplID: UUID(), reelIndex: 0,
              language: "nl", status: status, declaredFonts: declared,
              resolvedFontCount: resolved, unresolvedFonts: unresolved,
              missing: missing, occurrences: 21, firstText: "Ze woont nu in België.")
    }

    private func run(_ rule: ValidationRule, _ ctx: PackageContext) -> [Finding] {
        rule.applies(to: ctx) ? rule.check(ctx) : []
    }

    // MARK: Both languages

    /// Each finding carries the English it was written in, for the exported
    /// report — an English document whatever language the app runs in. In a
    /// test the interface language is English, so the two sides must be the
    /// same sentence, which is what keeps one from drifting away from the
    /// other.
    func testEveryFindingCarriesTheEnglishItWasWrittenIn() {
        let ctx = context([
            fact(status: .checked, missing: ["ë"]),
            fact(status: .noFont, resolved: 0),
            fact(status: .noFont, declared: ["Arial"], resolved: 0),
            fact(status: .checked, unresolved: ["Missing.ttf"]),
            fact(status: .unreadable),
        ])
        let findings = TimedTextRules.all.flatMap { run($0, ctx) }
        XCTAssertEqual(findings.count, 5, "one per branch that writes a sentence")
        for finding in findings {
            XCTAssertEqual(finding.englishMessage, finding.message)
            XCTAssertEqual(finding.englishDetail, finding.detail)
        }
    }

    // MARK: The defect

    func testAFontThatCannotDrawTheTextFailsTheRule() {
        let ctx = context([fact(status: .checked, missing: ["ë", "ï", "ç", "Ë"])])
        let findings = run(TimedTextRules.FontCoversText(), ctx)

        XCTAssertEqual(findings.count, 1)
        let finding = try? XCTUnwrap(findings.first)
        XCTAssertEqual(finding?.severity, .error,
                       "a subtitle a projector draws blank is not a warning")
        for character in ["ë", "ï", "ç", "Ë"] {
            XCTAssertTrue(finding?.message.contains("'\(character)'") == true,
                          "the operator has to be told WHICH character: \(character)")
        }
        XCTAssertTrue(finding?.detail?.contains("Ze woont nu in België.") == true,
                      "and where to look at it")
        XCTAssertEqual(finding?.reelIndex, 0)
        XCTAssertEqual(finding?.assetPath, "sub_nl.mxf")
    }

    /// The language is the fastest way to see which asset got the wrong font in
    /// a multilingual package — the case that produced the bug.
    func testTheFindingNamesTheLanguage() {
        let findings = run(TimedTextRules.FontCoversText(),
                           context([fact(status: .checked, missing: ["ë"])]))
        XCTAssertTrue(findings.first?.message.contains("(nl)") == true)
    }

    func testAFontThatCoversTheTextSaysNothing() {
        XCTAssertTrue(run(TimedTextRules.FontCoversText(),
                          context([fact(status: .checked)])).isEmpty)
    }

    // MARK: Not checked is not passed
    //
    // The whole point. An encrypted asset nobody could open must never
    // contribute the same silence as one that was read and found clean.

    func testAnUnreadableAssetIsReportedAsUnchecked() {
        let ctx = context([fact(status: .unreadable)])
        XCTAssertTrue(run(TimedTextRules.FontCoversText(), ctx).isEmpty,
                      "nothing can be asserted about bytes we could not read")

        let notes = run(TimedTextRules.FontCoverageInspected(), ctx)
        XCTAssertEqual(notes.count, 1)
        XCTAssertEqual(notes.first?.severity, .info,
                       "an encrypted package is not thereby faulty")
        XCTAssertTrue(notes.first?.message.contains("NOT checked") == true)
        XCTAssertTrue(notes.first?.detail?.contains("key") == true,
                      "and the note has to say how to make it checkable")
    }

    func testACheckedAssetProducesNoUncheckedNote() {
        XCTAssertTrue(run(TimedTextRules.FontCoverageInspected(),
                          context([fact(status: .checked)])).isEmpty)
    }

    /// A package with no subtitles at all: the rules do not apply, so the
    /// report shows them skipped rather than passed.
    func testTheRulesDoNotApplyToAPackageWithNoTimedText() {
        let empty = context([])
        XCTAssertFalse(TimedTextRules.FontCoversText().applies(to: empty))
        XCTAssertFalse(TimedTextRules.FontCoverageInspected().applies(to: empty))
        XCTAssertFalse(TimedTextRules.FontIsPresent().applies(to: empty))
    }

    // MARK: Fonts that are not there at all

    func testTextWithNoFontFails() {
        let findings = run(TimedTextRules.FontIsPresent(),
                           context([fact(status: .noFont, declared: [], resolved: 0)]))
        XCTAssertEqual(findings.first?.severity, .error)
        XCTAssertTrue(findings.first?.detail?.contains("declares no LoadFont") == true)
    }

    func testADeclaredFontMissingFromThePackageFails() {
        let findings = run(TimedTextRules.FontIsPresent(),
                           context([fact(status: .checked,
                                         declared: ["urn:uuid:49423ff2-9166-4a2a-9aa6-3abd3974a7b6"],
                                         unresolved: ["urn:uuid:49423ff2-9166-4a2a-9aa6-3abd3974a7b6"])]))
        XCTAssertEqual(findings.count, 1)
        XCTAssertTrue(findings.first?.message.contains("49423ff2") == true,
                      "name the font that is missing, not just that one is")
    }

    /// Image-based subtitles (InterOp PNG spots) ask nothing of a font, so a
    /// package carrying none is not broken — flagging it would be a false
    /// alarm on every subtitle-as-picture delivery.
    func testImageOnlySubtitlesNeedNoFont() {
        let ctx = context([fact(status: .noText, resolved: 0)])
        XCTAssertTrue(run(TimedTextRules.FontIsPresent(), ctx).isEmpty)
        XCTAssertTrue(run(TimedTextRules.FontCoversText(), ctx).isEmpty)
    }
}

// MARK: - Reading a real package

/// The rules above judge facts; these produce the facts from files on disk —
/// a package with a real subtitle document and a real font beside it.
final class TimedTextFontExtractionTests: XCTestCase {

    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("alphadcp-fontqc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    /// A Latin system font. Deliberately NOT a Unicode-complete one: the point
    /// of the fixture is that it cannot draw everything, which is exactly the
    /// shipped defect in miniature.
    private func latinFont() throws -> Data {
        for path in ["/System/Library/Fonts/Supplemental/Arial.ttf",
                     "/Library/Fonts/Arial.ttf",
                     "/System/Library/Fonts/Helvetica.ttc"] {
            if let data = try? Data(contentsOf: URL(fileURLWithPath: path)) { return data }
        }
        throw XCTSkip("no Latin system font on this machine")
    }

    private func subtitleXML(fontID: UUID, lines: [String]) -> Data {
        let spots = lines.enumerated().map { index, line in
            """
                <Subtitle SpotNumber="\(index + 1)" TimeIn="00:00:0\(index):00" TimeOut="00:00:0\(index + 1):00">
                  <Text Valign="bottom" Vposition="8.0">\(line)</Text>
                </Subtitle>
            """
        }.joined(separator: "\n")
        return Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <SubtitleReel xmlns="http://www.smpte-ra.org/schemas/428-7/2010/DCST">
          <Id>urn:uuid:\(UUID().uuidString.lowercased())</Id>
          <ContentTitleText>FONT TEST</ContentTitleText>
          <IssueDate>2026-08-27T10:00:00+00:00</IssueDate>
          <ReelNumber>1</ReelNumber>
          <EditRate>24 1</EditRate>
          <TimeCodeRate>24</TimeCodeRate>
          <SubtitleList>
            <Font ID="\(fontID.uuidString.lowercased())" Size="42">
        \(spots)
            </Font>
          </SubtitleList>
          <LoadFont ID="theFont">urn:uuid:\(fontID.uuidString.lowercased())</LoadFont>
        </SubtitleReel>
        """.utf8)
    }

    /// - Parameter shipFont: write the font file into the package or not.
    private func facts(lines: [String], shipFont: Bool = true) throws
        -> [PackageContext.TimedTextFontFact] {
        let font = try latinFont()
        let fontID = UUID()
        let xml = subtitleXML(fontID: fontID, lines: lines)

        let pkg = try SyntheticPackage.make(in: scratch) { builder in
            builder.tracks = [
                ("picture", "MainPicture", Data(repeating: 0xA1, count: 512)),
                ("subtitle", "MainSubtitle", xml),
            ]
            builder.subtitleLanguage = "nl"
        }
        if shipFont {
            // Beside the document, named for its uuid — how a lab's DLP folder
            // and an InterOp package both carry a font.
            try font.write(to: pkg.root.appendingPathComponent(fontID.uuidString.lowercased()))
        }

        guard let map = PackageDiscovery.assetMapURL(in: pkg.root) else {
            XCTFail("fixture is not a package"); return []
        }
        let discovered = PackageDiscovery.inventory(root: pkg.root, assetMapURL: map)
        let ctx = PackageContextBuilder.build(discovered)
        return ctx.timedTextFontFacts
    }

    /// The shipped defect, reproduced without the shipped files: a Latin font
    /// against text it has no glyphs for.
    func testAFontMissingTheTextsCharactersIsFound() throws {
        let facts = try facts(lines: ["Ze woont nu in België.", "漢字"])
        let fact = try XCTUnwrap(facts.first)
        XCTAssertEqual(fact.status, .checked, "the document and its font were both read")
        XCTAssertEqual(fact.resolvedFontCount, 1, "the LoadFont reference resolved to the file")
        XCTAssertEqual(fact.missing, ["漢", "字"])
        XCTAssertEqual(fact.occurrences, 1)
        XCTAssertEqual(fact.language, "nl")
    }

    /// The other half, and the one that decides whether the check is usable:
    /// ordinary accented text must not raise a thing. A validator that cries
    /// wolf on every subset font is one an operator turns off.
    func testTextTheFontCoversRaisesNothing() throws {
        let facts = try facts(lines: ["Ze woont nu in België.", "Ça va, Ë ï ç ë."])
        let fact = try XCTUnwrap(facts.first)
        XCTAssertEqual(fact.status, .checked)
        XCTAssertEqual(fact.missing, [], "Arial draws every one of these")
    }

    func testAFontTheDocumentNamesButThePackageOmitsIsUnresolved() throws {
        let facts = try facts(lines: ["Hello."], shipFont: false)
        let fact = try XCTUnwrap(facts.first)
        XCTAssertEqual(fact.unresolvedFonts.count, 1)
        XCTAssertEqual(fact.status, .noFont,
                       "text with no font that resolves is text nothing can draw")
    }

    /// The engine end to end: the rule fires from files on disk, not just from
    /// hand-built facts.
    func testTheEngineReportsItAsAnError() throws {
        let font = try latinFont()
        let fontID = UUID()
        let pkg = try SyntheticPackage.make(in: scratch) { builder in
            builder.tracks = [
                ("picture", "MainPicture", Data(repeating: 0xA1, count: 512)),
                ("subtitle", "MainSubtitle", subtitleXML(fontID: fontID, lines: ["漢字"])),
            ]
        }
        try font.write(to: pkg.root.appendingPathComponent(fontID.uuidString.lowercased()))

        let report = ValidationEngine.validate(packageURL: pkg.root, options: .quick)
        XCTAssertTrue(report.errors.allSatisfy { $0.ruleID != "ST428-7-FONT-COVERAGE" },
                      "the structure-only preset reads no essence, so it must not claim to have checked")

        let full = ValidationEngine.validate(packageURL: pkg.root,
                                             options: ValidationOptions(hashPolicy: .none))
        XCTAssertTrue(full.errors.contains { $0.ruleID == "ST428-7-FONT-COVERAGE" },
                      "the default preset does read it, and this package is broken")
    }
}

// MARK: - The package that actually failed

/// The regression test for the delivery that started this: a Dutch VF whose
/// subtitle asset carried the English delivery's subset font. easyDCP failed it
/// with code 35158; our QC passed it. This asserts the two now agree.
///
/// Env-gated because the package lives on a delivery drive:
///   ALPHADCP_TEST_BROKEN_FONT_DCP — the package folder
///   ALPHASUB_TEST_SUBKEY          — its subtitle content key, as hex
final class BrokenFontDeliveryTests: XCTestCase {

    func testTheDeliveredVFIsReportedWithTheCharactersEasyDCPNamed() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["ALPHADCP_TEST_BROKEN_FONT_DCP"],
              FileManager.default.fileExists(atPath: path) else {
            throw XCTSkip("Set ALPHADCP_TEST_BROKEN_FONT_DCP to the failed VF.")
        }
        let keys = (env["ALPHASUB_TEST_SUBKEY"] ?? "")
            .split(separator: ",")
            .compactMap { hex -> Data? in
                var bytes = Data()
                var iterator = hex.makeIterator()
                while let a = iterator.next(), let b = iterator.next() {
                    guard let byte = UInt8(String([a, b]), radix: 16) else { return nil }
                    bytes.append(byte)
                }
                return bytes.isEmpty ? nil : bytes
            }

        let report = ValidationEngine.validate(
            packageURL: URL(fileURLWithPath: path),
            options: ValidationOptions(hashPolicy: .none, contentKeys: keys))

        let coverage = report.findings.filter { $0.ruleID == "ST428-7-FONT-COVERAGE" }
        let unchecked = report.findings.filter { $0.ruleID == "ST428-7-FONT-NOT-CHECKED" }
        // Without the key the honest answer is "not checked" — and that must be
        // said out loud rather than passing quietly.
        guard keys.isEmpty == false else {
            XCTAssertFalse(unchecked.isEmpty,
                           "an encrypted asset with no key must be reported as unchecked")
            return
        }
        XCTAssertTrue(unchecked.isEmpty, "the key was supplied, so nothing should be unchecked")
        XCTAssertEqual(coverage.count, 1, "one asset, one finding")
        for character in ["'ë'", "'ï'", "'ç'", "'Ë'"] {
            XCTAssertTrue(coverage.first?.message.contains(character) == true,
                          "easyDCP named \(character); so must we")
        }
    }
}
