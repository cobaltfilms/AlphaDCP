import XCTest
@testable import AlphaDCPValidation

// MARK: - The name checked against the content
//
// The reported failure: a VF exported as `…_IT-XX_…` — the field that means
// "no subtitles" — while carrying an English subtitle track. Nothing in the
// package makes its own name true, and nothing here checked it, so the package
// validated clean and would have been scheduled as the undubbed version.
//
// ClairMeta does notice the presence case and files it as a *note* among 265
// checks. These are errors: a lab is entitled to reject a package whose name
// misdescribes it, and the operator can fix it in seconds if told.
//
// Each test breaks the name in exactly one way. The silence tests matter as
// much as the firing ones — a naming rule that cries wolf on a correctly named
// package is how an operator learns to ignore the validator, which is the
// house lesson from the FFEC/FFMC false positive.

final class NamingRulesTests: XCTestCase {

    /// A well-formed DCNC name with the subtitle half of the language field
    /// set to `code`.
    ///
    /// The content type carries NO modifiers. It used to read `FTR-2-25`, which
    /// made the fixture itself misnamed once the version and frame-rate rules
    /// existed: the synthetic CPL declares VersionNumber 1 at 24 fps, so every
    /// test here was quietly asserting three mismatches at once. Each test
    /// breaks one thing.
    private func name(subtitle code: String, package: String = "OV") -> String {
        "TestFilm_FTR_S_IT-\(code)_INT_51_2K_XYZ_20260812_CBT_SMPTE_\(package)"
    }

    // MARK: Subtitle presence

    /// The reported bug.
    func testXXNameWithSubtitlesIsAnError() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) { $0.name = self.name(subtitle: "XX") }

        let report = ValidationEngine.validate(packageURL: pkg.root)
        let f = try XCTUnwrap(report.errors.first { $0.ruleID == "ISDCF-NAME-SUBTITLE-PRESENCE" },
                              "a package named XX that carries subtitles must be reported")
        XCTAssertTrue(f.message.contains("XX"), f.message)
        XCTAssertTrue(f.detail?.contains("reel 1") ?? false, f.detail ?? "")
        XCTAssertEqual(report.verdict, .failed)
    }

    /// The mirror case: a name promising subtitles for a package with none.
    /// Just as wrong, and the half a fix aimed only at the reported direction
    /// would have left open.
    func testNamedLanguageWithNoSubtitlesIsAnError() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) {
            $0.name = self.name(subtitle: "EN")
            $0.tracks.removeAll { $0.label == "subtitle" }
        }

        let report = ValidationEngine.validate(packageURL: pkg.root)
        let f = try XCTUnwrap(report.errors.first { $0.ruleID == "ISDCF-NAME-SUBTITLE-PRESENCE" })
        XCTAssertTrue(f.message.contains("carries none"), f.message)
    }

    func testXXNameWithNoSubtitlesIsSilent() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) {
            $0.name = self.name(subtitle: "XX")
            $0.tracks.removeAll { $0.label == "subtitle" }
        }
        XCTAssertTrue(namingFindings(pkg).isEmpty, "a correctly named XX package must be silent")
    }

    func testNamedLanguageWithSubtitlesIsSilent() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) { $0.name = self.name(subtitle: "EN") }
        XCTAssertTrue(namingFindings(pkg).isEmpty)
    }

    /// A name that states no language field at all cannot contradict anything.
    /// Silence, not a guess — the rule judges claims, it does not invent them.
    func testANonDCNCNameIsNotJudged() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) { $0.name = "Just A Folder Name" }
        XCTAssertTrue(namingFindings(pkg).isEmpty)
    }

    // MARK: Subtitle language

    /// Only checkable because the CPL now carries `<Language>` on its subtitle
    /// assets — while the exporter dropped that element there was nothing to
    /// compare the name against.
    func testANameContradictingTheSubtitleAssetsLanguageIsAnError() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) {
            $0.name = self.name(subtitle: "EN")
            $0.subtitleLanguage = "fr"
        }

        let report = ValidationEngine.validate(packageURL: pkg.root)
        let f = try XCTUnwrap(report.errors.first { $0.ruleID == "ISDCF-NAME-SUBTITLE-LANGUAGE" })
        XCTAssertTrue(f.message.contains("EN") && f.message.contains("fr"), f.message)
        XCTAssertEqual(f.reelIndex, 0)
    }

    func testAnAgreeingLanguageIsSilent() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) {
            $0.name = self.name(subtitle: "EN")
            $0.subtitleLanguage = "en"
        }
        XCTAssertTrue(namingFindings(pkg).isEmpty)
    }

    /// ISDCF gives almost every region its own code — `en-US` is EUS, not EN —
    /// so comparing DCNC tags directly would make the commonest tag a Mac
    /// produces an ERROR in a package correctly named EN. It must not be one.
    func testARegionalTagIsNotAnError() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) {
            $0.name = self.name(subtitle: "EN")
            $0.subtitleLanguage = "en-US"
        }
        let report = ValidationEngine.validate(packageURL: pkg.root)
        XCTAssertTrue(report.errors.filter { $0.ruleID.hasPrefix("ISDCF-NAME-") }.isEmpty,
                      "en-US in an EN package must not be an error")
        let f = try XCTUnwrap(namingFindings(pkg)
            .first { $0.ruleID == "ISDCF-NAME-SUBTITLE-LANGUAGE" })
        XCTAssertEqual(f.severity, .recommended)
    }

    /// But a region difference is still worth saying: `pt` is PT (European),
    /// `pt-BR` is QBP (Brazilian), and shipping one under the other's name is a
    /// redelivery. Reported — just not as an error, which is the balance that
    /// keeps the rule readable.
    func testADistinguishedRegionIsReportedNotIgnored() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) {
            $0.name = "TestFilm_FTR_S_IT-PT_INT_51_2K_XYZ_20260812_CBT_SMPTE_OV"
            $0.subtitleLanguage = "pt-BR"
        }
        let f = try XCTUnwrap(namingFindings(pkg)
            .first { $0.ruleID == "ISDCF-NAME-SUBTITLE-LANGUAGE" })
        XCTAssertEqual(f.severity, .recommended)
        XCTAssertTrue(f.message.contains("pt-BR") && f.message.contains("QBP"), f.message)
    }

    /// The wrong language outright stays an error — that is the case where the
    /// audience gets subtitles nobody ordered.
    func testAWrongBaseLanguageIsStillAnError() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) {
            $0.name = self.name(subtitle: "EN")
            $0.subtitleLanguage = "fr-CA"
        }
        let f = try XCTUnwrap(ValidationEngine.validate(packageURL: pkg.root)
            .errors.first { $0.ruleID == "ISDCF-NAME-SUBTITLE-LANGUAGE" })
        XCTAssertTrue(f.message.contains("fr-CA"), f.message)
    }

    /// A field naming several subtitle languages is compared per code: an
    /// asset in any of them agrees, one in none of them is an error that
    /// quotes the field.
    func testEachSubtitleCodeOfTheFieldIsCompared() throws {
        for field in ["FR-NL", "FR+NL"] {
            let tmp = TempDir()
            let agreeing = try SyntheticPackage.make(in: tmp.url) {
                $0.name = self.name(subtitle: field)
                $0.subtitleLanguage = "nl"
            }
            XCTAssertTrue(namingFindings(agreeing).isEmpty, field)

            let tmp2 = TempDir()
            let wrong = try SyntheticPackage.make(in: tmp2.url) {
                $0.name = self.name(subtitle: field)
                $0.subtitleLanguage = "de"
            }
            let f = try XCTUnwrap(ValidationEngine.validate(packageURL: wrong.root)
                .errors.first { $0.ruleID == "ISDCF-NAME-SUBTITLE-LANGUAGE" }, field)
            XCTAssertTrue(f.message.contains(field) && f.message.contains("de"), f.message)
        }
    }

    /// Caption suffixes and case do not make a subtitle code of their own.
    func testACaptionSuffixAndALowerCaseCodeAreNotLanguages() throws {
        for field in ["FR-CCAP", "fr"] {
            let tmp = TempDir()
            let pkg = try SyntheticPackage.make(in: tmp.url) {
                $0.name = self.name(subtitle: field)
                $0.subtitleLanguage = "fr"
            }
            XCTAssertTrue(namingFindings(pkg).isEmpty, field)
        }
    }

    /// An asset that declares nothing is a presence question, not a
    /// contradiction — the language rule must not fill in the blank.
    func testAnUndeclaredAssetLanguageIsNotJudged() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) {
            $0.name = self.name(subtitle: "EN")   // no subtitleLanguage set
        }
        XCTAssertTrue(namingFindings(pkg).filter { $0.ruleID == "ISDCF-NAME-SUBTITLE-LANGUAGE" }.isEmpty)
    }

    // MARK: OV / VF

    /// `omitFromPackage` is precisely what a Version File is, so an OV-named
    /// package built that way is claiming to be self-contained and is not.
    func testAnOVNameMissingItsAssetsIsAnError() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) {
            $0.name = self.name(subtitle: "EN", package: "OV")
            $0.omitFromPackage = ["picture"]
        }

        let report = ValidationEngine.validate(packageURL: pkg.root)
        let f = try XCTUnwrap(report.errors.first { $0.ruleID == "ISDCF-NAME-PACKAGE-TYPE" })
        XCTAssertTrue(f.message.contains("OV"), f.message)
    }

    func testAVFNameShippingEverythingIsAnError() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) {
            $0.name = self.name(subtitle: "EN", package: "VF")
        }

        let report = ValidationEngine.validate(packageURL: pkg.root)
        let f = try XCTUnwrap(report.errors.first { $0.ruleID == "ISDCF-NAME-PACKAGE-TYPE" })
        XCTAssertTrue(f.message.contains("VF"), f.message)
    }

    func testARealVFIsSilent() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) {
            $0.name = self.name(subtitle: "EN", package: "VF")
            $0.omitFromPackage = ["picture", "sound"]
        }
        XCTAssertTrue(namingFindings(pkg).filter { $0.ruleID == "ISDCF-NAME-PACKAGE-TYPE" }.isEmpty)
    }

    func testACompleteOVIsSilent() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) {
            $0.name = self.name(subtitle: "EN", package: "OV")
        }
        XCTAssertTrue(namingFindings(pkg).isEmpty)
    }

    // MARK: Helper

    private func namingFindings(_ pkg: SyntheticPackage) -> [Finding] {
        ValidationEngine.validate(packageURL: pkg.root)
            .findings.filter { $0.ruleID.hasPrefix("ISDCF-NAME-") }
    }
}

// MARK: - The content-type modifiers: version and frame rate
//
// `FTR-2-25` is a feature, version 2, at 25 fps (ISDCF DCNC 9.6). Both restate
// something the CPL already declares — ST 429-16 `<VersionNumber>` and the
// asset `EditRate` — and both can disagree with it.
//
// ClairMeta checks the frame rate and has NO version check, so a package named
// `FTR-2` shipping `<VersionNumber>1</VersionNumber>` passes every validator.
// Two cuts of one feature both declaring version 1 is how a booth plays the
// wrong one, and the number is free to get right.

final class NamingVersionAndRateRulesTests: XCTestCase {

    private func name(_ contentType: String) -> String {
        "TestFilm_\(contentType)_S_IT-EN_INT_51_2K_XYZ_20260812_CBT_SMPTE_OV"
    }

    private func findings(_ pkg: SyntheticPackage, _ ruleID: String) -> [Finding] {
        ValidationEngine.validate(packageURL: pkg.root)
            .findings.filter { $0.ruleID == ruleID }
    }

    // MARK: Version

    /// The reported package: the name said version 2, the metadata said 1.
    func testANameVersionContradictingTheMetadataIsAnError() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) {
            $0.name = self.name("FTR-2")
            $0.versionNumber = 1
        }
        let f = try XCTUnwrap(findings(pkg, "ISDCF-NAME-VERSION-NUMBER").first)
        XCTAssertEqual(f.severity, .error)
        XCTAssertTrue(f.message.contains("version 2") && f.message.contains("VersionNumber 1"),
                      f.message)
    }

    func testAgreementIsSilent() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) {
            $0.name = self.name("FTR-2")
            $0.versionNumber = 2
        }
        XCTAssertTrue(findings(pkg, "ISDCF-NAME-VERSION-NUMBER").isEmpty)
    }

    /// The commonest package in the world: no version modifier, metadata 1.
    /// Must be silent, or the rule fires on nearly everything.
    func testNoVersionAnywhereIsSilent() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) {
            $0.name = self.name("FTR")
            $0.versionNumber = 1
        }
        XCTAssertTrue(findings(pkg, "ISDCF-NAME-VERSION-NUMBER").isEmpty)
    }

    /// The name understating rather than contradicting: metadata 3, name silent,
    /// which reads as version 1. Worth saying, not worth failing on.
    func testAnUnstatedVersionIsARecommendation() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) {
            $0.name = self.name("FTR")
            $0.versionNumber = 3
        }
        let f = try XCTUnwrap(findings(pkg, "ISDCF-NAME-VERSION-NUMBER").first)
        XCTAssertEqual(f.severity, .recommended)
        XCTAssertTrue(f.detail?.contains("FTR-3") ?? false,
                      "it should say what to rename it to: \(f.detail ?? "")")
    }

    /// DCNC's version modifier is a single digit, so version 12 cannot be stated
    /// in the name at all — say that instead of suggesting an impossible name.
    func testAVersionBeyondNineSaysItCannotBeNamed() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) {
            $0.name = self.name("FTR")
            $0.versionNumber = 12
        }
        let f = try XCTUnwrap(findings(pkg, "ISDCF-NAME-VERSION-NUMBER").first)
        XCTAssertEqual(f.severity, .recommended)
        XCTAssertTrue(f.detail?.contains("single digit") ?? false, f.detail ?? "")
        XCTAssertFalse(f.detail?.contains("FTR-12") ?? false,
                       "must not suggest a name the convention cannot express")
    }

    // MARK: Frame rate

    func testANameRateContradictingThePictureIsAnError() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) {
            $0.name = self.name("FTR-2-25")
            $0.versionNumber = 2
            $0.editRate = 24
        }
        let f = try XCTUnwrap(findings(pkg, "ISDCF-NAME-FRAME-RATE").first)
        XCTAssertEqual(f.severity, .error)
        XCTAssertTrue(f.message.contains("25") && f.message.contains("24"), f.message)
    }

    func testAMatchingRateIsSilent() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) {
            $0.name = self.name("FTR-2-25")
            $0.versionNumber = 2
            $0.editRate = 25
        }
        XCTAssertTrue(findings(pkg, "ISDCF-NAME-FRAME-RATE").isEmpty)
    }

    /// DCNC states the rate only when it is not 24, so a name that omits it
    /// cannot contradict anything — matching ClairMeta, which only compares when
    /// the name states the field.
    func testAnUnstatedRateIsNotJudged() throws {
        let tmp = TempDir()
        let pkg = try SyntheticPackage.make(in: tmp.url) {
            $0.name = self.name("FTR")
            $0.editRate = 48
        }
        XCTAssertTrue(findings(pkg, "ISDCF-NAME-FRAME-RATE").isEmpty)
    }
}
