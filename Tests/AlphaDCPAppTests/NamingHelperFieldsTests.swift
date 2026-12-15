import XCTest
import SwiftUI
import AppKit
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPNaming
import AlphaDCPKit
@testable import AlphaDCPApp

/// What the naming helper's controls write into a name, and what they show
/// when the helper is opened again on that name: every control has to come
/// back from the name it made, or the next Use rewrites the name without it.
@MainActor
final class NamingHelperFieldsTests: XCTestCase {

    private let base = "AQuietSea_FTR_F-185_EN-FR_BE_51_2K_ALS_20261201_ALS_SMPTE_OV"

    private func built(_ naming: ISDCFNameModel, type: String = "OV") -> String {
        naming.builder(standard: .smpte, packageType: type, fallbackTitle: "AQuietSea").build()
    }

    /// The content-type field of a name (`FTR-1-AltCut`).
    private func typeField(_ name: String) -> String {
        String(name.split(separator: "_")[1])
    }

    /// Read `name`, build it again: the helper opened and Use pressed with
    /// nothing changed.
    private func reread(_ name: String, rate: Int? = nil) -> (ISDCFNameModel, String) {
        let naming = ISDCFNameModel()
        naming.seed(from: name, compositionRate: rate)
        return (naming, built(naming))
    }

    // MARK: 1. Version 1 written when the operator asks for it

    func testVersionOneIsLeftOutByDefaultAndWrittenWhenAsked() {
        let naming = ISDCFNameModel()
        naming.title = "AQuietSea"
        XCTAssertFalse(naming.showsVersionOne)
        XCTAssertEqual(typeField(built(naming)), "FTR")
        naming.showsVersionOne = true
        XCTAssertEqual(typeField(built(naming)), "FTR-1")
    }

    func testANameThatSaysVersionOneOpensWithTheControlOn() {
        let name = base.replacingOccurrences(of: "_FTR_", with: "_FTR-1_")
        let (naming, again) = reread(name)
        XCTAssertTrue(naming.showsVersionOne)
        XCTAssertEqual(naming.versionNumber, 1)
        XCTAssertEqual(typeField(again), "FTR-1")
        XCTAssertEqual(naming.customModifiers, "", "the 1 is the version, not a modifier")

        let (plain, plainAgain) = reread(base)
        XCTAssertFalse(plain.showsVersionOne)
        XCTAssertEqual(typeField(plainAgain), "FTR")
    }

    /// From 2 up the version is always written; the control says so.
    func testTheControlIsOnAndFixedFromVersionTwo() {
        let naming = ISDCFNameModel()
        XCTAssertFalse(naming.writesVersion)
        XCTAssertTrue(naming.canChooseToWriteVersion)
        naming.versionNumber = 2
        XCTAssertTrue(naming.writesVersion)
        XCTAssertFalse(naming.canChooseToWriteVersion)
        naming.versionNumber = 1
        naming.writesVersion = true
        XCTAssertTrue(naming.showsVersionOne)
        XCTAssertEqual(typeField(built(naming)), "FTR-1")
    }

    /// Through the main window: a CPL named with version 1 shown, reopened,
    /// shows the control on, and a Use that changes something else keeps it.
    func testTheCPLsVersionOneSurvivesTheHelper() {
        let model = AlphaDCPModel()
        model.createProject(title: "A Quiet Sea", profile: .smpteBv21, fps: 25)
        model.document!.dcpCompositions = [DCPComposition(standard: .smpte, title: "CPL 1")]
        let id = model.store!.project.compositions[0].uuid

        model.openNamingHelper(for: .composition(id))
        model.naming.showsVersionOne = true
        var name = ExportNaming.helperName(for: model.store!.project.compositions[0], naming: model.naming,
                                           standard: .smpte, packageType: "OV", tracks: [])
        XCTAssertEqual(typeField(name), "FTR-1")
        model.useNamingResult(name, for: model.namingRequest!)
        XCTAssertEqual(model.store!.project.compositions[0].title, name)

        model.openNamingHelper(for: .composition(id))
        XCTAssertTrue(model.naming.showsVersionOne)
        model.naming.resolution = "4K"
        name = ExportNaming.helperName(for: model.store!.project.compositions[0], naming: model.naming,
                                       standard: .smpte, packageType: "OV", tracks: [])
        XCTAssertEqual(typeField(name), "FTR-1")
        model.useNamingResult(name, for: model.namingRequest!)
        XCTAssertTrue(model.store!.project.compositions[0].title.contains("_FTR-1_"))
    }

    // MARK: 3. OV | VF fits beside its label

    /// The switch is two short codes, whatever the interface language, so it
    /// stays on the Package row in a 220 pt column: the row's icon, a name
    /// field of at least 40 pt and the helper's tag leave it about 130 pt.
    func testTheOVVFSwitchIsNarrow() {
        XCTAssertEqual(PackageTypeSwitch.codes, ["OV", "VF"])
        for size in [ControlSize.small, .regular] {
            let host = NSHostingView(rootView: PackageTypeSwitch(selection: .constant("OV"))
                .controlSize(size))
            let width = host.fittingSize.width
            XCTAssertGreaterThan(width, 0)
            XCTAssertLessThanOrEqual(width, 100, "\(size): \(width) pt")
        }
    }

    // MARK: 2. Custom modifiers in the case typed

    func testACustomModifierKeepsItsCase() {
        let naming = ISDCFNameModel()
        naming.title = "AQuietSea"
        for typed in ["AltCut", "altcut", "ALTCUT", "Alt-Cut2"] {
            naming.customModifiers = typed
            XCTAssertEqual(typeField(built(naming)), "FTR-\(typed)")
        }
        naming.dimension = "3D"
        naming.showsVersionOne = true
        naming.customModifiers = "AltCut"
        XCTAssertEqual(typeField(built(naming)), "FTR-1-3D-AltCut")
    }

    func testACustomModifierComesBackAsWritten() {
        for field in ["FTR-AltCut", "FTR-2-3D-AltCut-48", "FTR-redCut"] {
            let name = base.replacingOccurrences(of: "_FTR_", with: "_\(field)_")
            let (naming, again) = reread(name, rate: 48)
            XCTAssertEqual(typeField(again), field)
            XCTAssertTrue(naming.customModifiers.hasSuffix("Cut"), naming.customModifiers)
            XCTAssertNotEqual(naming.customModifiers, naming.customModifiers.uppercased())
        }
    }

    /// The frame rate written after a modifier is the frame rate, not part
    /// of the modifier: taken as one, the composition's rate was written a
    /// second time (`FTR-AltCut-25-25`).
    func testTheFrameRateAfterAModifierIsNotTheModifier() {
        let name = base.replacingOccurrences(of: "_FTR_", with: "_FTR-AltCut-25_")
        let (naming, again) = reread(name, rate: 25)
        XCTAssertEqual(naming.customModifiers, "AltCut")
        XCTAssertEqual(naming.frameRate, 25)
        XCTAssertEqual(typeField(again), "FTR-AltCut-25")
        naming.frameRate = 25          // what `ExportNaming.prepare` sets from the CPL
        XCTAssertEqual(typeField(built(naming)), "FTR-AltCut-25")
    }

    /// A number after a modifier that is not the composition's rate is part
    /// of the modifier: a year, a cut length, a trailer's duration.
    func testANumberThatIsNotTheRateStaysAModifier() {
        let restored = base.replacingOccurrences(of: "_FTR_", with: "_FTR-Restored-2024_")
        var (naming, again) = reread(restored, rate: 24)
        XCTAssertEqual(naming.customModifiers, "Restored-2024")
        XCTAssertEqual(naming.frameRate, nil, "not 2024 fps")
        XCTAssertEqual(typeField(again), "FTR-Restored-2024")

        let teaser = base.replacingOccurrences(of: "_FTR_", with: "_TLR-Teaser-30_")
        (naming, again) = reread(teaser, rate: 24)
        naming.frameRate = 24          // what `ExportNaming.prepare` sets from the CPL
        XCTAssertEqual(naming.customModifiers, "Teaser-30")
        XCTAssertEqual(typeField(built(naming)), "TLR-Teaser-30", "kept, not cut to TLR-Teaser")

        // Rate unknown: nothing is taken for it.
        (naming, again) = reread(base.replacingOccurrences(of: "_FTR_", with: "_FTR-AltCut-25_"))
        XCTAssertEqual(naming.customModifiers, "AltCut-25")
        XCTAssertEqual(typeField(again), "FTR-AltCut-25")
    }

    /// Use writes the CPL's title with the modifier as typed, and the helper
    /// reopened on it shows it so.
    func testACustomModifierReachesTheCPLAsTyped() {
        let model = AlphaDCPModel()
        model.createProject(title: "A Quiet Sea", profile: .smpteBv21, fps: 25)
        model.document!.dcpCompositions = [DCPComposition(standard: .smpte, title: base)]
        let id = model.store!.project.compositions[0].uuid
        model.openNamingHelper(for: .composition(id))
        model.naming.customModifiers = "AltCut"
        let name = ExportNaming.helperName(for: model.store!.project.compositions[0], naming: model.naming,
                                           standard: .smpte, packageType: "OV", tracks: [])
        model.useNamingResult(name, for: model.namingRequest!)
        XCTAssertEqual(typeField(model.store!.project.compositions[0].title), "FTR-AltCut")
        model.openNamingHelper(for: .composition(id))
        XCTAssertEqual(model.naming.customModifiers, "AltCut")
        model.cancelNaming(model.namingRequest!)
    }

    // MARK: 5. Every field the shared builder writes, read back

    func testBurnedInSubtitlesAreTheLowerCaseCode() {
        let naming = ISDCFNameModel()
        naming.title = "AQuietSea"
        naming.subtitleLanguage = "FR"
        XCTAssertFalse(naming.subtitlesBurnedIn)
        naming.subtitlesBurnedIn = true
        XCTAssertTrue(built(naming).contains("_EN-fr_"), built(naming))
        let (again, rebuilt) = reread(built(naming))
        XCTAssertTrue(again.subtitlesBurnedIn, "read back on")
        XCTAssertTrue(rebuilt.contains("_EN-fr_"))
        again.subtitlesBurnedIn = false
        XCTAssertTrue(built(again).contains("_EN-FR_"))
        // Nothing to burn in: no subtitles.
        naming.subtitleLanguage = "XX"
        XCTAssertFalse(naming.canBurnInSubtitles)
        naming.subtitlesBurnedIn = true
        XCTAssertTrue(built(naming).contains("_EN-XX_"))
    }

    func testEveryCaptionSuffixIsWrittenAndReadBack() {
        XCTAssertEqual(ISDCFNameModel.captionChoices, ["", "CCAP", "OCAP", "OPNCAP"])
        for suffix in ISDCFNameModel.captionChoices {
            let naming = ISDCFNameModel()
            naming.title = "AQuietSea"
            naming.subtitleLanguage = "FR"
            naming.captions = suffix
            let name = built(naming)
            XCTAssertTrue(name.contains(suffix.isEmpty ? "_EN-FR_" : "_EN-FR-\(suffix)_"), name)
            let (again, rebuilt) = reread(name)
            XCTAssertEqual(again.captions, suffix)
            XCTAssertEqual(rebuilt, name)
        }
    }

    /// Each control of the helper, set, gives the token the shared builder
    /// writes, and a helper opened on that name holds the same value.
    func testEveryFieldOfTheHelperRoundTrips() {
        func check(_ label: String, _ set: (ISDCFNameModel) -> Void, token: String,
                   _ same: (ISDCFNameModel, ISDCFNameModel) -> Bool,
                   type: String = "OV", file: StaticString = #filePath, line: UInt = #line) {
            let naming = ISDCFNameModel()
            naming.title = "AQuietSea"
            set(naming)
            let name = built(naming, type: type)
            XCTAssertTrue(("_" + name + "_").contains("_\(token)_"), "\(label): \(name)", file: file, line: line)
            let again = ISDCFNameModel()
            again.seed(from: name)
            XCTAssertTrue(same(naming, again), "\(label) read back", file: file, line: line)
            XCTAssertEqual(again.builder(standard: .smpte, packageType: type, fallbackTitle: "").build(), name,
                           label, file: file, line: line)
        }
        check("title", { $0.title = "AQuietSea" }, token: "AQuietSea") { $0.title == $1.title }
        check("type", { $0.contentType = "TLR" }, token: "TLR") { $0.contentType == $1.contentType }
        check("version", { $0.versionNumber = 3 }, token: "FTR-3") { $0.versionNumber == $1.versionNumber }
        check("version 1", { $0.showsVersionOne = true }, token: "FTR-1") { $0.showsVersionOne == $1.showsVersionOne }
        check("dimension", { $0.dimension = "3D" }, token: "FTR-3D") { $0.dimension == $1.dimension }
        check("modifiers", { $0.customModifiers = "AltCut" }, token: "FTR-AltCut") { $0.customModifiers == $1.customModifiers }
        check("frame rate", { $0.frameRate = 48 }, token: "FTR-48") { $0.frameRate == $1.frameRate }
        check("aspect", { $0.aspectRatio = "S-239" }, token: "S-239") { $0.aspectRatio == $1.aspectRatio }
        check("audio language", { $0.audioLanguage = "DE" }, token: "DE-XX") { $0.audioLanguage == $1.audioLanguage }
        check("subtitles", { $0.subtitleLanguage = "NL" }, token: "EN-NL") { $0.subtitleLanguage == $1.subtitleLanguage }
        check("burned in", { $0.subtitleLanguage = "NL"; $0.subtitlesBurnedIn = true }, token: "EN-nl") {
            $0.subtitlesBurnedIn == $1.subtitlesBurnedIn
        }
        check("captions", { $0.subtitleLanguage = "NL"; $0.captions = "OCAP" }, token: "EN-NL-OCAP") { $0.captions == $1.captions }
        check("territory", { $0.territory = "BE" }, token: "BE") { $0.territory == $1.territory }
        check("rating", { $0.territory = "BE"; $0.rating = "12" }, token: "BE-12") { $0.rating == $1.rating }
        check("audio", { $0.audioConfig = "71" }, token: "71") { $0.audioConfig == $1.audioConfig }
        check("resolution", { $0.resolution = "4K" }, token: "4K") { $0.resolution == $1.resolution }
        check("studio", { $0.studio = "STU" }, token: "STU") { $0.studio == $1.studio }
        check("facility", { $0.facility = "FAC" }, token: "FAC") { $0.facility == $1.facility }
        // OV or VF is the export's choice, not read from a name: the helper
        // reading a CPL's title would otherwise change what the export does.
        check("package type", { $0.packageType = "VF" }, token: "VF", { _, again in again.packageType == "OV" },
              type: "VF")
        check("package version", { $0.packageType = "VF"; $0.packageVersion = 2 }, token: "VF-2",
              { $0.packageVersion == $1.packageVersion }, type: "VF")
    }

    /// A known limit of the shared parser, pinned so its fix is noticed: the
    /// audio field is read upper-cased, so `51-Atmos` (the builder's own
    /// quick-pick) comes back `51-ATMOS`.
    func testTheAudioFieldComesBackUpperCased() {
        let name = base.replacingOccurrences(of: "_51_", with: "_51-Atmos_")
        let (naming, again) = reread(name)
        XCTAssertEqual(naming.audioConfig, "51-ATMOS")
        XCTAssertTrue(again.contains("_51-ATMOS_"), again)
    }
}
