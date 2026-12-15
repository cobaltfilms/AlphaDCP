import XCTest
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPNaming
import AlphaDCPKit
@testable import AlphaDCPApp

/// Use on an existing convention title writes only the fields the operator
/// changed — or asked to write ("Write It") — each in its own token or part
/// of a token; the whole name is built only for an unnamed CPL, a title that
/// is not a convention name, or when asked for. Every title here is one a
/// whole rebuild would change somewhere else too.
@MainActor
final class NamingUseTests: XCTestCase {

    private let temp = "Film_FTR-Temp-3D_F_EN-fr_INT_51-Atmos_2K_ABC_20240102_XYZ_SMPTE_OV"
    private let plain = "Film_FTR_F_EN-XX_INT_51_2K_ABC_20240102_XYZ_SMPTE_OV"
    private let today = Date(timeIntervalSince1970: 1_797_000_000)   // 2026-12-11
    private var todayToken: String { ExportNameCheck.today(today) }

    /// The helper opened on `title` (at `rate`); `opening` stands for what
    /// opening sets from the CPL (its subtitle track, its metadata); then
    /// `change`, and what Use writes.
    private func use(_ title: String, rate: Int = 24, dated: Bool = false, rebuild: Bool = false,
                     written: Set<NamingUse.Field> = [],
                     opening: (ISDCFNameModel) -> Void = { _ in },
                     _ change: (ISDCFNameModel) -> Void = { _ in }) -> NamingUse.Outcome {
        let naming = ISDCFNameModel()
        naming.seed(from: title, compositionRate: rate)
        naming.frameRate = rate
        opening(naming)
        let opened = naming.fields
        change(naming)
        let builder = naming.builder(standard: .smpte, packageType: naming.packageType,
                                     fallbackTitle: "Untitled")
        return NamingUse.outcome(original: title, opened: opened, current: naming.fields, builder: builder,
                                 written: written, datedToday: dated, rebuild: rebuild, today: today)
    }

    private func disagreements(_ title: String,
                               opening: (ISDCFNameModel) -> Void) -> [NamingUse.Field: NamingUse.Disagreement] {
        let naming = ISDCFNameModel()
        naming.seed(from: title, compositionRate: 24)
        opening(naming)
        return NamingUse.disagreements(original: title, opened: naming.fields, facts: nil)
    }

    /// A project whose one CPL is titled `title`, `stored` in its Metadata
    /// tab, the helper opened on it the way the main window opens it.
    private func opened(_ title: String, language: String? = nil,
                        stored: (inout DCPCPLMetadata) -> Void = { _ in })
        -> (model: AlphaDCPModel, request: NamingRequest) {
        let model = AlphaDCPModel()
        model.createProject(title: "Film", profile: .smpteBv21, fps: 24)
        var composition = DCPComposition(standard: .smpte, title: title)
        composition.language = language
        model.document!.dcpCompositions = [composition]
        model.store!.updateCPLMetadata(stored)
        model.openNamingHelper(for: .composition(model.store!.project.compositions[0].uuid))
        return (model, model.namingRequest!)
    }

    private func rows(_ opened: (model: AlphaDCPModel, request: NamingRequest))
        -> [NamingUse.Field: NamingUse.Disagreement] {
        NamingUse.disagreements(original: opened.request.titleOpened,
                                opened: opened.request.fieldsOpened,
                                facts: opened.model.nameFacts(for: opened.request))
    }

    /// `title` with `slot`'s token replaced by `token` (nil: taken out).
    private func replacing(_ title: String, _ old: String, with new: String?) -> String {
        var parts = title.components(separatedBy: "_")
        let index = parts.firstIndex(of: old)!
        if let new { parts[index] = new } else { parts.remove(at: index) }
        return parts.joined(separator: "_")
    }

    // MARK: Nothing changed, one field changed

    func testNothingChangedWritesTheTitleAsItIs() {
        for title in [temp, plain, "TheLongQuietSeaVoyage_FTR_F_EN-XX_INT_51_2K_ABC_20240102_XYZ_SMPTE_OV",
                      "Film_FTR-AltCut-3D_F_EN-XX_INT_51_2K_ABC_20240102_XYZ_SMPTE_OV",
                      "Film_FTR_F_EN-XX_INT_51_2K_ABC_20240102_XYZ_SMPTE_VF",
                      "Film_FTR_F_EN-XX_INT_51_2K_20240102_XYZ_SMPTE_OV"] {
            XCTAssertEqual(use(title), .edited(title), title)
        }
    }

    func testChangingTheFacilityChangesOnlyItsToken() {
        XCTAssertEqual(use(temp) { $0.facility = "FAC" }.name, replacing(temp, "XYZ", with: "FAC"))
        let long = "TheLongQuietSeaVoyage_FTR_F_EN-XX_INT_51_2K_ABC_20240102_XYZ_SMPTE_OV"
        XCTAssertEqual(use(long) { $0.facility = "FAC" }.name, replacing(long, "XYZ", with: "FAC"))
        let vf = "Film_FTR_F_EN-XX_INT_51_2K_ABC_20240102_XYZ_SMPTE_VF"
        XCTAssertEqual(use(vf) { $0.facility = "FAC" }.name, replacing(vf, "XYZ", with: "FAC"),
                       "a VF stays one with the switch untouched")
    }

    func testDateItTodayChangesOnlyTheDate() {
        XCTAssertEqual(use(temp, dated: true).name, replacing(temp, "20240102", with: todayToken))
    }

    func testEachFieldIsReplacedWhereItStands() {
        XCTAssertEqual(use(temp) { $0.studio = "STU" }.name, replacing(temp, "ABC", with: "STU"))
        XCTAssertEqual(use(temp) { $0.resolution = "4K" }.name, replacing(temp, "2K", with: "4K"))
        XCTAssertEqual(use(temp) { $0.aspectRatio = "S-239" }.name, replacing(temp, "F", with: "S-239"))
        XCTAssertEqual(use(temp) { $0.title = "A Quiet Sea" }.name, replacing(temp, "Film", with: "AQuietSea"))
        XCTAssertEqual(use(temp) { $0.versionNumber = 2 }.name,
                       replacing(temp, "FTR-Temp-3D", with: "FTR-2-Temp-3D"))
        XCTAssertEqual(use(temp) { $0.territory = "BE"; $0.rating = "12" }.name,
                       replacing(temp, "INT", with: "BE-12"))
        XCTAssertEqual(use(temp) { $0.audioConfig = "71-ATMOS" }.name,
                       replacing(temp, "51-Atmos", with: "71-Atmos"), "the tail as written")
        XCTAssertEqual(use(temp) { $0.packageType = "VF" }.name, replacing(temp, "OV", with: "VF"))
    }

    // MARK: 1. Studio and facility found by what stands there

    func testEmptyingTheStudioTakesItOutWithItsSeparator() {
        XCTAssertEqual(use(plain) { $0.studio = "" }.name,
                       "Film_FTR_F_EN-XX_INT_51_2K_20240102_XYZ_SMPTE_OV")
        XCTAssertEqual(use(plain) { $0.facility = "" }.name,
                       "Film_FTR_F_EN-XX_INT_51_2K_ABC_20240102_SMPTE_OV")
    }

    func testANameWithNoStudioOpensWithNoneAndAStudioIsInserted() {
        let title = "Film_FTR_F_EN-XX_INT_51_2K_20240102_XYZ_SMPTE_OV"
        let naming = ISDCFNameModel()
        naming.seed(from: title, compositionRate: 24)
        XCTAssertEqual(naming.studio, "", "2K is the resolution, not a studio")
        XCTAssertEqual(naming.resolution, "2K")
        XCTAssertEqual(use(title) { $0.studio = "STU" }.name,
                       "Film_FTR_F_EN-XX_INT_51_2K_STU_20240102_XYZ_SMPTE_OV")
        // No studio and no resolution: the audio configuration is no studio.
        let bare = "Film_FTR_F_EN-XX_INT_51_20240102_XYZ_SMPTE_OV"
        XCTAssertEqual(use(bare) { $0.studio = "STU" }.name,
                       "Film_FTR_F_EN-XX_INT_51_STU_20240102_XYZ_SMPTE_OV")
    }

    func testAFacilityFillsAnEmptySlotOrIsInserted() {
        XCTAssertEqual(use("Film_FTR_F_EN-XX_INT_51_2K_ABC_20240102__SMPTE_OV") { $0.facility = "FAC" }.name,
                       "Film_FTR_F_EN-XX_INT_51_2K_ABC_20240102_FAC_SMPTE_OV")
        XCTAssertEqual(use("Film_FTR_F_EN-XX_INT_51_2K_ABC_20240102_SMPTE_OV") { $0.facility = "FAC" }.name,
                       "Film_FTR_F_EN-XX_INT_51_2K_ABC_20240102_FAC_SMPTE_OV")
    }

    // MARK: 2. Compound tokens, part by part

    func testALanguageChangeTouchesOnlyItsPart() {
        for (field, audio, subtitles) in [("EN-XX", "DE-XX", "EN-NL"), ("EN-FR", "DE-FR", "EN-NL"),
                                          ("EN-fr", "DE-fr", "EN-NL"), ("EN-FR-DE", "DE-FR-DE", "EN-NL")] {
            let title = plain.replacingOccurrences(of: "_EN-XX_", with: "_\(field)_")
            XCTAssertEqual(use(title) { $0.audioLanguage = "DE" }.name,
                           replacing(title, field, with: audio), field)
            XCTAssertEqual(use(title) { $0.subtitleLanguage = "NL"; $0.preservesSubtitleCase = false }.name,
                           replacing(title, field, with: subtitles), field)
        }
        XCTAssertEqual(use(plain) { $0.captions = "CCAP" }.name, replacing(plain, "EN-XX", with: "EN-XX-CCAP"))
    }

    func testARatingChangeKeepsTheTerritoryAsWritten() {
        let title = plain.replacingOccurrences(of: "_INT_", with: "_GB-12_")
        XCTAssertEqual(use(title) { $0.rating = "15" }.name, replacing(title, "GB-12", with: "GB-15"))
        XCTAssertEqual(use(title) { $0.rating = "" }.name, replacing(title, "GB-12", with: "GB"))
    }

    // MARK: 3. The dimension, wherever it stands

    func testTheDimensionAfterACustomModifierIsReplacedWhereItStands() {
        let title = "Film_FTR-AltCut-3D_F_EN-XX_INT_51_2K_ABC_20240102_XYZ_SMPTE_OV"
        XCTAssertEqual(use(title) { $0.dimension = "2D" }.name,
                       replacing(title, "FTR-AltCut-3D", with: "FTR-AltCut-2D"))
        XCTAssertEqual(use(title) { $0.dimension = "" }.name,
                       replacing(title, "FTR-AltCut-3D", with: "FTR-AltCut"))
        XCTAssertEqual(use(title) { $0.customModifiers = "Extended" }.name,
                       replacing(title, "FTR-AltCut-3D", with: "FTR-Extended-3D"))
    }

    // MARK: Every field emptied, every field inserted

    func testEveryFieldEmptiedIsTakenOut() {
        let full = "Film_FTR-2-3D-AltCut_F_EN-XX-CCAP_BE-12_51_2K_ABC_20240102_XYZ_SMPTE_OV"
        XCTAssertEqual(use(full) { $0.customModifiers = "" }.name, replacing(full, "FTR-2-3D-AltCut", with: "FTR-2-3D"))
        XCTAssertEqual(use(full) { $0.dimension = "" }.name, replacing(full, "FTR-2-3D-AltCut", with: "FTR-2-AltCut"))
        XCTAssertEqual(use(full) { $0.versionNumber = 1 }.name, replacing(full, "FTR-2-3D-AltCut", with: "FTR-3D-AltCut"))
        XCTAssertEqual(use(full) { $0.captions = "" }.name, replacing(full, "EN-XX-CCAP", with: "EN-XX"))
        XCTAssertEqual(use(full) { $0.rating = "" }.name, replacing(full, "BE-12", with: "BE"))
        XCTAssertEqual(use(full) { $0.studio = "" }.name, replacing(full, "ABC", with: nil))
        XCTAssertEqual(use(full) { $0.facility = "" }.name, replacing(full, "XYZ", with: nil))
        XCTAssertEqual(use(full) { $0.resolution = "" }.name, replacing(full, "2K", with: nil))
    }

    func testEveryFieldAbsentIsInsertedAtItsPlace() {
        XCTAssertEqual(use(plain) { $0.versionNumber = 2 }.name, replacing(plain, "FTR", with: "FTR-2"))
        XCTAssertEqual(use(plain) { $0.dimension = "3D" }.name, replacing(plain, "FTR", with: "FTR-3D"))
        XCTAssertEqual(use(plain) { $0.customModifiers = "AltCut" }.name, replacing(plain, "FTR", with: "FTR-AltCut"))
        XCTAssertEqual(use(plain) { $0.rating = "12" }.name, replacing(plain, "INT", with: "INT-12"))
        let noResolution = "Film_FTR_F_EN-XX_INT_51_ABC_20240102_XYZ_SMPTE_OV"
        XCTAssertEqual(use(noResolution) { $0.resolution = "4K" }.name, plain.replacingOccurrences(of: "_2K_", with: "_4K_"))
        // Not in the name, and written when asked.
        let noTerritory = "Film_FTR_F_EN-XX_51_2K_ABC_20240102_XYZ_SMPTE_OV"
        XCTAssertEqual(disagreements(noTerritory) { $0.territory = "INT" }[.territory], .init(said: nil))
        XCTAssertEqual(use(noTerritory, written: [.territory], opening: { $0.territory = "INT" }).name, plain)
        let noAspect = "Film_FTR_EN-XX_INT_51_2K_ABC_20240102_XYZ_SMPTE_OV"
        XCTAssertEqual(use(noAspect, written: [.aspect], opening: { $0.aspectRatio = "F" }).name, plain)
        let noAudio = "Film_FTR_F_EN-XX_INT_2K_ABC_20240102_XYZ_SMPTE_OV"
        XCTAssertEqual(use(noAudio, written: [.audio], opening: { $0.audioConfig = "51" }).name, plain)
    }

    // MARK: 4. A row is the Export window's notice, opened the real way

    func testARowIsTheExportWindowsNoticeAndWritesItsCorrectionOnlyWhenAsked() {
        // The CPL carries French subtitles; the title says none.
        let french = opened(plain, language: "FR")
        XCTAssertEqual(rows(french)[.subtitles]?.said, "XX")
        XCTAssertEqual(outcome(french.model, french.request), .edited(plain), "nothing written unasked")
        XCTAssertEqual(outcome(french.model, french.request, written: [.subtitles]).name,
                       replacing(plain, "EN-XX", with: "EN-FR"))
        french.model.cancelNaming(french.request)

        // The Metadata tab holds version 3; the title says 2. The helper
        // opens on the title's 2, which said nothing when it was compared.
        let two = plain.replacingOccurrences(of: "_FTR_", with: "_FTR-2_")
        let three = opened(two) { $0.versionNumber = 3 }
        XCTAssertEqual(three.request.fieldsOpened.versionNumber, 2)
        XCTAssertEqual(rows(three)[.version], .init(said: "2", notice: .version, offer: "FTR-3"))
        XCTAssertEqual(outcome(three.model, three.request), .edited(two))
        XCTAssertEqual(outcome(three.model, three.request, written: [.version]).name,
                       replacing(two, "FTR-2", with: "FTR-3"))
        three.model.cancelNaming(three.request)

        // The Metadata tab holds BE; the title says INT.
        let belgium = opened(plain) { $0.releaseTerritory = "BE" }
        XCTAssertEqual(belgium.request.fieldsOpened.territory, "INT")
        XCTAssertEqual(rows(belgium)[.territory], .init(said: "INT", notice: .territory, offer: "BE"))
        XCTAssertEqual(outcome(belgium.model, belgium.request), .edited(plain))
        XCTAssertEqual(outcome(belgium.model, belgium.request, written: [.territory]).name,
                       replacing(plain, "INT", with: "BE"))
        belgium.model.cancelNaming(belgium.request)

        // A VF title where only an OV can be made.
        let vf = "Film_FTR_F_EN-XX_INT_51_2K_ABC_20240102_XYZ_SMPTE_VF"
        let ov = opened(vf)
        XCTAssertEqual(rows(ov)[.packageType], .init(said: "VF", notice: .packageType, offer: "OV"))
        XCTAssertEqual(outcome(ov.model, ov.request), .edited(vf))
        XCTAssertEqual(outcome(ov.model, ov.request, written: [.packageType]).name,
                       replacing(vf, "VF", with: "OV"))
        ov.model.cancelNaming(ov.request)

        // What agrees is not marked.
        let agrees = opened(plain)
        XCTAssertTrue(rows(agrees).isEmpty, "\(rows(agrees))")
        agrees.model.cancelNaming(agrees.request)
    }

    /// The rows read the Metadata tab as it is now: changed from another
    /// window while the helper is open, the row and its "Write …" follow.
    func testARowFollowsTheMetadataTabWhileTheHelperIsOpen() {
        let open = opened(plain) { $0.releaseTerritory = "BE" }
        XCTAssertEqual(rows(open)[.territory]?.offer, "BE")
        open.model.store!.updateCPLMetadata { $0.releaseTerritory = "FR" }
        XCTAssertEqual(rows(open)[.territory], .init(said: "INT", notice: .territory, offer: "FR"))
        XCTAssertEqual(outcome(open.model, open.request, written: [.territory]).name,
                       replacing(plain, "INT", with: "FR"))
        open.model.store!.updateCPLMetadata { $0.releaseTerritory = nil }
        XCTAssertNil(rows(open)[.territory], "nothing stored: nothing to say")
        open.model.cancelNaming(open.request)
    }

    func testNoSubtitleTrackOffersBurnedInNeverXX() {
        let title = plain.replacingOccurrences(of: "_EN-XX_", with: "_EN-FR_")
        let none = opened(title)
        XCTAssertEqual(none.request.fieldsOpened.subtitleLanguage, "XX", "the field says what the CPL carries")
        XCTAssertEqual(rows(none)[.subtitles], .init(said: "FR", notice: .subtitleLanguage, offer: "EN-fr"))
        // The Export window's correction for the same notice.
        let check = ExportNameCheck.check(title, against: none.model.nameFacts(for: none.request)!)
        XCTAssertEqual(check?.notices.first { $0.field == .subtitleLanguage }?.offer, "EN-fr")
        XCTAssertEqual(outcome(none.model, none.request, written: [.subtitles]).name,
                       replacing(title, "EN-FR", with: "EN-fr"))
        none.model.cancelNaming(none.request)
    }

    // MARK: 5. A change that cannot be written names its field

    func testAnUncertainLanguageOrTerritoryIsNamed() {
        let language = plain.replacingOccurrences(of: "_EN-XX_", with: "_EN-ZZZ_")
        guard case .cannotEdit(_, let failure) = use(language, { $0.audioLanguage = "DE" }) else {
            return XCTFail("written into an uncertain language field")
        }
        XCTAssertEqual(failure, .init(field: .audioLanguage, reason: .uncertain))
        XCTAssertTrue(failure.explanation.hasPrefix(NamingUse.Field.audioLanguage.label))

        let territory = plain.replacingOccurrences(of: "_INT_", with: "_QQ_")
        guard case .cannotEdit(_, let other) = use(territory, { $0.territory = "BE" }) else {
            return XCTFail("written into an uncertain territory field")
        }
        XCTAssertEqual(other, .init(field: .territory, reason: .uncertain))
    }

    func testAStudioCodeReadAsAResolutionOrASoundIsRefusedAndSaysWhy() {
        for code in ["4K", "MOS", "51", "71-ATMOS"] {
            let outcome = use(plain) { $0.studio = code }
            guard case .cannotEdit(_, let failure) = outcome else { return XCTFail("\(code): \(outcome)") }
            XCTAssertEqual(failure, .init(field: .studio, reason: .readsAsAnotherField(code)))
            XCTAssertTrue(failure.explanation.contains("“\(code)”"), failure.explanation)
            XCTAssertTrue(failure.explanation.contains("resolution or a sound configuration"), failure.explanation)
        }
    }

    func testAStudioWithNoDateHasNoPlace() {
        let outcome = use("Film_FTR_F_EN-XX_INT_51_2K_SMPTE_OV") { $0.studio = "STU" }
        guard case .cannotEdit(_, let failure) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(failure, .init(field: .studio, reason: .noPlace))
        XCTAssertNil(outcome.name)
    }

    // MARK: Names that deviate from the convention

    func testANameWithAnExtraFieldOrAMissingSlotChangesOnlyTheToken() {
        let extra = "Film_FTR_F_EN-XX_INT_EXTRA_51_2K_ABC_20240102_XYZ_SMPTE_OV"
        XCTAssertEqual(use(extra) { $0.facility = "FAC" }.name, replacing(extra, "XYZ", with: "FAC"))
        let missing = "Film_FTR_F_EN-XX_INT_51_ABC_20240102_XYZ_SMPTE_OV"
        XCTAssertEqual(use(missing) { $0.facility = "FAC" }.name, replacing(missing, "XYZ", with: "FAC"))
        XCTAssertEqual(use(missing) { $0.studio = "STU" }.name, replacing(missing, "ABC", with: "STU"))
    }

    // MARK: Whole names

    func testAnUnnamedCPLOrFreeTextIsBuiltWhole() {
        let naming = ISDCFNameModel()
        naming.title = "Film"
        let builder = naming.builder(standard: .smpte, packageType: "OV", fallbackTitle: "Film")
        for original in [nil, "", "CPL 2"] as [String?] {
            XCTAssertEqual(NamingUse.outcome(original: original, opened: naming.fields, current: naming.fields,
                                             builder: builder, datedToday: false, rebuild: false),
                           .built(builder.builtName(), .unnamed))
        }
        XCTAssertEqual(NamingUse.outcome(original: "Our finished film, final", opened: naming.fields,
                                         current: naming.fields, builder: builder, datedToday: false,
                                         rebuild: false),
                       .built(builder.builtName(), .notAConventionName))
    }

    func testARebuiltNameDropsAnEmptySlotWithItsUnderscore() {
        let noFacility = "Film_FTR_F_EN-XX_INT_51_2K_ABC_20240102_SMPTE_OV"
        guard case .built(let name, .rebuildAsked) = use(noFacility, rebuild: true) else {
            return XCTFail("not rebuilt")
        }
        XCTAssertFalse(name.contains("__"), name)
        XCTAssertTrue(name.hasPrefix("Film_FTR_F_EN-XX_INT_51_2K_ABC_"), name)
        XCTAssertTrue(name.hasSuffix("_SMPTE_OV"), name)
        XCTAssertEqual(name.components(separatedBy: "_").count, 11, name)
    }

    func testRebuildIsAskedAndKeepsAModifierThatLooksLikeTheRate() {
        guard case .built(let name, .rebuildAsked) = use(temp, rebuild: true) else {
            return XCTFail("not rebuilt")
        }
        XCTAssertTrue(name.hasPrefix("Film_FTR-3D-Temp_"), name)
        // At 24 fps a trailing 24 is the title's, not the rate the builder leaves out.
        let cut = "Film_FTR-Cut-24_F_EN-XX_INT_51_2K_ABC_20240102_XYZ_SMPTE_OV"
        guard case .built(let rebuilt, _) = use(cut, rebuild: true) else { return XCTFail() }
        XCTAssertTrue(rebuilt.hasPrefix("Film_FTR-Cut-24_"), rebuilt)
    }

    // MARK: Through the model

    func testUseOnACPLChangesOnlyTheFacility() {
        let model = AlphaDCPModel()
        model.createProject(title: "Film", profile: .smpteBv21, fps: 24)
        model.document!.dcpCompositions = [DCPComposition(standard: .smpte, title: temp)]
        let id = model.store!.project.compositions[0].uuid
        model.openNamingHelper(for: .composition(id))
        let request = model.namingRequest!
        XCTAssertEqual(request.titleOpened, temp)
        model.naming.facility = "FAC"
        let outcome = outcome(model, request)
        model.useNamingResult(outcome.name!, for: request)
        XCTAssertEqual(model.store!.project.compositions[0].title, replacing(temp, "XYZ", with: "FAC"))
        model.undo()
        XCTAssertEqual(model.store!.project.compositions[0].title, temp)
    }

    func testTheExplicitPackageNameIsEditedTokenByToken() {
        let model = AlphaDCPModel()
        model.createProject(title: "Film", profile: .smpteBv21, fps: 24)
        model.document!.dcpCompositions = [DCPComposition(standard: .smpte, title: plain)]
        let explicit = "Film_FTR-Temp_F_EN-XX_INT_51-Atmos_2K_ABC_20240102_XYZ_SMPTE_OV"
        model.setPackageName(explicit)
        model.openNamingHelper(for: .package)
        let request = model.namingRequest!
        XCTAssertEqual(request.titleOpened, explicit)
        model.naming.facility = "FAC"
        XCTAssertEqual(outcome(model, request).name, replacing(explicit, "XYZ", with: "FAC"))
        model.cancelNaming(request)
    }

    private func outcome(_ model: AlphaDCPModel, _ request: NamingRequest,
                         written: Set<NamingUse.Field> = []) -> NamingUse.Outcome {
        let builder = model.naming.builder(standard: .smpte, packageType: model.naming.packageType,
                                           fallbackTitle: "Film")
        return NamingUse.outcome(original: request.titleOpened, opened: request.fieldsOpened,
                                 current: model.naming.fields, builder: builder, written: written,
                                 facts: model.nameFacts(for: request), datedToday: false, rebuild: false)
    }

    // MARK: Built names and seeds

    /// Two CPLs and no package name: the package is named after the helper's
    /// fields, read from the first CPL's title.
    private func combinedName(firstTitle: String, staleFacility: String = "OLD") -> String {
        let model = AlphaDCPModel()
        model.createProject(title: "Film", profile: .smpteBv21, fps: 24)
        model.naming.facility = staleFacility
        model.naming.studio = "OLDSTU"
        model.document!.dcpCompositions = [DCPComposition(standard: .smpte, title: firstTitle),
                                           DCPComposition(standard: .smpte, title: "Film_TLR_F_EN-XX_INT_51_2K_ABC_20240102_XYZ_SMPTE_OV")]
        let project = model.store!.project
        ExportNaming.prepare(model.naming, project: project)
        return ExportNaming.packageName(project: project, naming: model.naming, tracks: [])!.name
    }

    /// The combined name with `stored` in the Metadata tab and no other CPL
    /// read before.
    private func combinedName(firstTitle: String, storedTerritory: String?) -> String {
        let model = AlphaDCPModel()
        model.createProject(title: "Film", profile: .smpteBv21, fps: 24)
        model.store!.updateCPLMetadata { $0.releaseTerritory = storedTerritory }
        model.document!.dcpCompositions = [DCPComposition(standard: .smpte, title: firstTitle),
                                           DCPComposition(standard: .smpte, title: "Film_TLR_F_EN-XX_DE_51_2K_ABC_20240102_XYZ_SMPTE_OV")]
        let project = model.store!.project
        ExportNaming.prepare(model.naming, project: project)
        return ExportNaming.packageName(project: project, naming: model.naming, tracks: [])!.name
    }

    func testATitlesOwnTerritoryIsKeptAndOnlyAMissingOneIsTheStoredOne() {
        let date = ExportNameCheck.today(Date())
        XCTAssertEqual(combinedName(firstTitle: "Film_FTR_F_EN-XX_USA_51_2K_ABC_20240102_XYZ_SMPTE_OV",
                                    storedTerritory: "BE"),
                       "Film_FTR_F_EN-XX_USA_51_2K_ABC_\(date)_XYZ_SMPTE_OV", "the title's own token, certain or not")
        XCTAssertEqual(combinedName(firstTitle: "Film_FTR_F_EN-XX_51_2K_ABC_20240102_XYZ_SMPTE_OV",
                                    storedTerritory: "BE"),
                       "Film_FTR_F_EN-XX_BE_51_2K_ABC_\(date)_XYZ_SMPTE_OV", "no token: the stored one")
        XCTAssertEqual(combinedName(firstTitle: "Film_FTR_F_EN-XX_INT_51_2K_ABC_20240102_XYZ_SMPTE_OV",
                                    storedTerritory: nil),
                       "Film_FTR_F_EN-XX_INT_51_2K_ABC_\(date)_XYZ_SMPTE_OV")
        XCTAssertEqual(combinedName(firstTitle: "Film_FTR_F_EN-XX_51_2K_ABC_20240102_XYZ_SMPTE_OV",
                                    storedTerritory: nil),
                       "Film_FTR_F_EN-XX_51_2K_ABC_\(date)_XYZ_SMPTE_OV", "no token, nothing stored: none")
    }

    /// The helper opened on CPL 2, whose title says DE, then the package's
    /// name: with nothing stored, CPL 2's territory is not the package's.
    func testAnotherCPLsTerritoryDoesNotStayInThePackagesFields() {
        let model = AlphaDCPModel()
        model.createProject(title: "Film", profile: .smpteBv21, fps: 24)
        model.store!.updateCPLMetadata { $0.releaseTerritory = nil }
        let first = "Film_FTR_F_EN-XX_51_2K_ABC_20240102_XYZ_SMPTE_OV"
        let second = "Film_TLR_F_EN-XX_DE_51_2K_ABC_20240102_XYZ_SMPTE_OV"
        model.document!.dcpCompositions = [DCPComposition(standard: .smpte, title: first),
                                           DCPComposition(standard: .smpte, title: second)]
        let ids = model.store!.project.compositions.map(\.uuid)
        model.openNamingHelper(for: .composition(ids[1]))
        XCTAssertEqual(model.naming.territory, "DE")
        model.cancelNaming(model.namingRequest!)
        model.openNamingHelper(for: .composition(ids[0]))
        XCTAssertEqual(model.naming.territory, "", "neither CPL 2's DE nor a default")
        model.cancelNaming(model.namingRequest!)
        model.naming.seededFrom = nil
        ExportNaming.prepare(model.naming, project: model.store!.project)
        XCTAssertEqual(model.naming.territory, "")
        XCTAssertFalse(model.packageName!.name.contains("_DE_"), model.packageName!.name)
    }

    func testACombinedNameDropsAFacilityTheFirstTitleDoesNotHave() {
        let date = ExportNameCheck.today(Date())
        XCTAssertEqual(combinedName(firstTitle: "Film_FTR_F_EN-XX_INT_51_2K_ABC_20261214_SMPTE_OV"),
                       "Film_FTR_F_EN-XX_INT_51_2K_ABC_\(date)_SMPTE_OV",
                       "neither the previous facility nor an empty slot")
        XCTAssertEqual(combinedName(firstTitle: "Film_FTR_F_EN-XX_INT_51_2K_ABC_20261214_XYZ_SMPTE_OV"),
                       "Film_FTR_F_EN-XX_INT_51_2K_ABC_\(date)_XYZ_SMPTE_OV",
                       "with a facility, as before")
        XCTAssertEqual(combinedName(firstTitle: "Film_FTR_F_EN-XX_INT_51_2K_20261214_XYZ_SMPTE_OV"),
                       "Film_FTR_F_EN-XX_INT_51_2K_\(date)_XYZ_SMPTE_OV", "no studio")
    }

    /// Read after any other name, a name opens the helper on exactly what a
    /// fresh helper reads from it: nothing of the other name, CPL or
    /// project stays. The territory (the project's stored one), OV/VF (the
    /// export's) and the frame rate (the composition's, set by each caller)
    /// are not the name's to reset.
    func testASeedCarriesNothingFromTheNameReadBefore() {
        let full = "AnotherFilm_TLR-2-3D-AltCut-25_S-239_DE-fr-CCAP_BE-12_71-ATMOS_4K_OTH_20230101_ER_IOP_VF-2"
        for sparse in ["Film_FTR_F_EN-XX_INT_51_20240102_SMPTE_OV",
                       "Film_FTR_F_EN-XX_INT_20240102_XYZ_SMPTE_OV",
                       "Film_FTR_F_EN-XX_INT_2K_20240102_SMPTE_OV",
                       "Film_FTR_F_EN_INT_51_2K_ABC_20240102_XYZ_SMPTE_OV",
                       "Film_FTR_F_EN-XX_51_2K_ABC_20240102_XYZ_SMPTE_OV",
                       "Film_FTR"] {
            let fresh = ISDCFNameModel()
            fresh.seed(from: sparse, compositionRate: 24)
            let reused = ISDCFNameModel()
            reused.seed(from: full, compositionRate: 25)
            reused.seed(from: sparse, compositionRate: 24)
            var expected = fresh.fields, got = reused.fields
            expected.territory = ""; got.territory = ""
            expected.packageType = ""; got.packageType = ""
            expected.frameRate = nil; got.frameRate = nil
            XCTAssertEqual(got, expected, sparse)
        }
    }
}
