import XCTest
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPNaming
import AlphaDCPKit
@testable import AlphaDCPApp

/// Where the package's name and the CPLs' names are seen and set (#7, #8,
/// #10, cobaltfilms/AlphaSub#16, #39): one rule for the folder's name, read by the main window
/// and the Export window alike; the naming helper writing back to the name it
/// was opened on; a CPL that is not named yet said to be so.
@MainActor
final class PackageNameTests: XCTestCase {

    private var model: AlphaDCPModel!
    private var document: AlphaDCPDocument!

    private let isdcfCPL = "AQuietSea_FTR_F-185_EN-FR_FR_51_2K_ALS_20261201_ALS_SMPTE_OV"

    override func setUp() {
        super.setUp()
        model = AlphaDCPModel()
        model.createProject(title: "A Quiet Sea", profile: .smpteBv21, fps: 25)
        document = model.document!
    }

    override func tearDown() {
        document = nil
        model = nil
        super.tearDown()
    }

    private var store: DCPProjectStore { model.store! }
    private var project: DCPProject { store.project }

    /// The outline's Delete.
    private func deleteComposition(_ id: UUID) {
        store.snapshotForUndo()
        store.removeComposition(id)
        model.markDirty()
    }

    private func setCPLs(_ titles: [String]) {
        document.dcpCompositions = titles.map { DCPComposition(standard: .smpte, title: $0) }
    }

    // What existing projects write is pinned, against `main`'s strings, in
    // `ExportWindowRequestsTests`.

    /// No saved project has a stored name: nothing ever wrote the field.
    func testANewProjectStoresNoName() {
        XCTAssertNil(project.naming.manualOverride)
    }

    // MARK: One CPL: the package follows it

    func testOneCPLIsFollowedWhenItIsRenamed() {
        setCPLs([isdcfCPL])
        model.prepareNamingForExport()
        XCTAssertEqual(model.packageName?.origin, .followsCPL)
        let id = project.compositions[0].uuid
        model.openNamingHelper(for: .composition(id))
        model.naming.territory = "BE"
        let request = model.namingRequest!
        let built = ExportNaming.helperName(for: project.compositions[0], naming: model.naming,
                                         standard: .smpte, packageType: "OV", tracks: [])
        model.useNamingResult(built, for: request)
        XCTAssertEqual(project.compositions[0].title, built)
        XCTAssertEqual(model.packageName, .init(name: built, origin: .followsCPL))
        XCTAssertNil(project.naming.manualOverride)
    }

    func testATypedNameIsThePackagesOwnAndUseTheCPLsNameGoesBack() {
        setCPLs([isdcfCPL])
        let following = model.packageName!.name
        model.setPackageName("ExampleFilm_Package")
        XCTAssertEqual(model.packageName, .init(name: "ExampleFilm_Package", origin: .explicit))
        XCTAssertEqual(project.naming.manualOverride, "ExampleFilm_Package")

        model.undo()
        XCTAssertEqual(model.packageName, .init(name: following, origin: .followsCPL), "one undo step")
        model.redo()
        model.followCPLName()
        XCTAssertEqual(model.packageName, .init(name: following, origin: .followsCPL))
    }

    /// Typing the name it already follows changes nothing — it still follows.
    func testTypingTheFollowedNameKeepsFollowing() {
        setCPLs([isdcfCPL])
        let canUndo = store.canUndo
        model.setPackageName(model.packageName!.name)
        XCTAssertNil(project.naming.manualOverride)
        XCTAssertEqual(store.canUndo, canUndo, "no edit at all")
    }

    func testATypedNameIsMadeAFolderName() {
        setCPLs([isdcfCPL])
        model.setPackageName("ExampleFilm/Package")
        XCTAssertEqual(project.naming.manualOverride, "ExampleFilm-Package")
    }

    // MARK: Several CPLs: the computed name, nothing stored for the operator

    /// A second CPL: the package stops following and takes the computed name;
    /// nothing is stored, and deleting it again follows again.
    func testASecondCPLStopsFollowingAndStoresNothing() {
        setCPLs([isdcfCPL])
        document.dcpCompositions[0].language = "FR"
        model.prepareNamingForExport()
        let shown = model.packageName!
        XCTAssertEqual(shown.origin, .followsCPL)
        model.addComposition()
        XCTAssertEqual(project.compositions.count, 2)
        XCTAssertNil(project.naming.manualOverride, "no name nobody typed")
        let after = model.packageName!
        XCTAssertEqual(after.origin, .combined)
        XCTAssertEqual(DCPPackageName.nameBeforeSecondCPL(was: shown, now: after), shown.name,
                       "the Package row says what it was")

        deleteComposition(project.compositions[1].uuid)
        XCTAssertEqual(model.packageName, shown, "one CPL again: it follows again")
        XCTAssertNil(project.naming.manualOverride)
    }

    func testDuplicatingAndTheReelEditorStoreNothing() {
        setCPLs([isdcfCPL])
        model.duplicateComposition(project.compositions[0].uuid)
        XCTAssertNil(project.naming.manualOverride)
        let editor = ReelEditorModel(initial: document.dcpCompositions, document: document)
        editor.addEmptyCPL()
        XCTAssertEqual(project.compositions.count, 3)
        XCTAssertNil(project.naming.manualOverride, "two CPLs to three")
        XCTAssertEqual(model.packageName?.origin, .combined)
    }

    /// Correcting CPL 1 with the helper renames the package of several CPLs
    /// computed from it; nothing pins the old name.
    func testNamingTheFirstOfSeveralCPLsStoresNothing() {
        setCPLs([isdcfCPL, "AQuietSea_FTR_F-185_EN-NL_BE_51_2K_ALS_20261201_ALS_SMPTE_OV"])
        model.prepareNamingForExport()
        model.openNamingHelper(for: .composition(project.compositions[0].uuid))
        model.useNamingResult("AQuietSea_FTR_S-239_EN-FR_FR_51_2K_ALS_20261214_ALS_SMPTE_OV",
                              for: model.namingRequest!)
        XCTAssertNil(project.naming.manualOverride)
        XCTAssertEqual(model.packageName?.origin, .combined)
        XCTAssertTrue(model.packageName!.name.hasPrefix("AQuietSea_FTR_S-239_"),
                      "computed from the corrected CPL 1: \(model.packageName!.name)")
    }

    /// Naming CPL 2 with the helper leaves the helper — and the package's
    /// computed name — as they were, but for what the operator changed in it
    /// (`testWhatTheOperatorSetInTheHelperStaysSet`): what it only read from
    /// CPL 2's name (BE, NL) is put back.
    func testNamingTheSecondOfSeveralCPLsLeavesThePackagesName() {
        setCPLs([isdcfCPL, "AQuietSea_FTR_F-185_EN-NL_BE_51_2K_ALS_20261201_ALS_SMPTE_OV"])
        model.prepareNamingForExport()
        let shown = model.packageName!
        let fields = model.naming.fields
        model.openNamingHelper(for: .composition(project.compositions[1].uuid))
        XCTAssertEqual(model.naming.territory, "BE")
        model.useNamingResult("AQuietSea_FTR_F-185_EN-NL_BE_51_2K_ALS_20261214_ALS_SMPTE_OV",
                              for: model.namingRequest!)
        XCTAssertEqual(model.packageName, shown)
        XCTAssertEqual(model.naming.fields, fields)
        XCTAssertNil(project.naming.manualOverride)
        model.undo()
        XCTAssertEqual(project.compositions[1].title,
                       "AQuietSea_FTR_F-185_EN-NL_BE_51_2K_ALS_20261201_ALS_SMPTE_OV")
    }

    /// OV/VF chosen in the helper and accepted stays chosen — it is the
    /// export's, and a name chosen as `_VF` was exported as an OV. Everything
    /// else set while naming CPL 2 is CPL 2's name and nothing more: the
    /// helper goes back to the first CPL's, so the folder of several CPLs
    /// and the names proposed for "CPL n" do not take CPL 2's modifiers.
    func testWhatTheOperatorSetInTheHelperStaysSet() {
        setCPLs([isdcfCPL, "AQuietSea_FTR_F-185_EN-NL_BE_51_2K_ALS_20261201_ALS_SMPTE_OV"])
        model.prepareNamingForExport()
        XCTAssertEqual(model.naming.packageType, "OV")
        let shown = model.packageName!.name
        model.openNamingHelper(for: .composition(project.compositions[1].uuid))
        model.naming.packageType = "VF"
        model.naming.customModifiers = "RedBand"
        model.naming.resolution = "4K"
        model.useNamingResult("AQuietSea_FTR-RedBand_F-185_EN-NL_BE_51_4K_ALS_20261214_ALS_SMPTE_VF",
                              for: model.namingRequest!)
        XCTAssertEqual(model.naming.packageType, "VF")
        XCTAssertEqual(model.naming.customModifiers, "", "CPL 2's choice, not the package's")
        XCTAssertEqual(model.naming.resolution, "2K")
        XCTAssertEqual(model.naming.territory, "FR")
        XCTAssertEqual(model.packageName!.name, shown, "the folder of several CPLs is the first CPL's")
        let unnamed = DCPComposition(standard: .smpte, title: "CPL 3")
        XCTAssertFalse(model.proposedName(for: unnamed).contains("RedBand"))
    }

    /// Reopened on CPL 1 after CPL 2 was named, the helper holds CPL 1's
    /// name again: it remembered which name it had last read and skipped it.
    func testTheHelperReopenedOnTheFirstCPLReadsItsNameAgain() {
        let second = "AQuietSea_TLR-2-RedBand_S-239_EN-nl-CCAP_BE-AL_71_4K_ST_20261201_FAC_SMPTE_OV"
        setCPLs([isdcfCPL, second])
        model.prepareNamingForExport()
        let first = model.naming.fields
        model.openNamingHelper(for: .composition(project.compositions[1].uuid))
        XCTAssertEqual(model.naming.contentType, "TLR")
        XCTAssertEqual(model.naming.captions, "CCAP")
        XCTAssertEqual(model.naming.subtitleLanguage, "nl", "as the name wrote it")
        model.useNamingResult(second, for: model.namingRequest!)

        model.openNamingHelper(for: .composition(project.compositions[0].uuid))
        var opened = model.naming.fields
        // (All of it but the subtitle language, which is what the CPL
        // carries: this one has no reel, so none.)
        XCTAssertEqual(opened.subtitleLanguage, "XX")
        opened.subtitleLanguage = first.subtitleLanguage
        opened.preservesSubtitleCase = first.preservesSubtitleCase
        opened.seededFrom = first.seededFrom
        XCTAssertEqual(opened, first)
        XCTAssertEqual(model.naming.contentType, "FTR")
        XCTAssertEqual(model.naming.aspectRatio, "F-185")
        XCTAssertEqual(model.naming.territory, "FR")
        XCTAssertEqual(model.naming.rating, "")
        XCTAssertEqual(model.naming.captions, "")
        XCTAssertEqual(model.naming.customModifiers, "")
        model.cancelNaming(model.namingRequest!)
    }

    /// A caption suffix and the lower-case rule are one name's. Read after
    /// an `EN-fr-CCAP` name, a plain `EN-FR` one kept `-CCAP`, and nothing
    /// in the helper clears it.
    func testACaptionSuffixDoesNotOutliveTheNameItWasReadFrom() {
        let naming = ISDCFNameModel()
        naming.seed(from: "AQuietSea_FTR_F-185_EN-fr-CCAP_BE_51_2K_ALS_20261201_ALS_SMPTE_OV")
        XCTAssertEqual(naming.captions, "CCAP")
        XCTAssertEqual(naming.subtitleLanguage, "fr")
        XCTAssertTrue(naming.preservesSubtitleCase)
        naming.seed(from: "AQuietSea_FTR_F-185_EN-FR_BE_51_2K_ALS_20261201_ALS_SMPTE_OV")
        XCTAssertEqual(naming.captions, "")
        XCTAssertEqual(naming.subtitleLanguage, "FR")
        let built = naming.builder(standard: .smpte, packageType: "OV", fallbackTitle: "").build()
        XCTAssertTrue(built.hasPrefix("AQuietSea_FTR_F-185_EN-FR_BE_51_2K_ALS_"), built)
        // The other way round: capitals read after a burned-in name stay capitals.
        naming.seed(from: "AQuietSea_FTR_F-185_EN-fr_BE_51_2K_ALS_20261201_ALS_SMPTE_OV")
        XCTAssertEqual(naming.subtitleLanguage, "fr")
        naming.seed(from: "AQuietSea_FTR_F-185_EN-NL-OCAP_BE_51_2K_ALS_20261201_ALS_SMPTE_OV")
        XCTAssertEqual(naming.subtitleLanguage, "NL")
        XCTAssertEqual(naming.captions, "OCAP")
    }

    /// The subtitle code typed in the helper keeps its case: the field's
    /// help says `fr` means burnt-in, and it built `EN-FR`.
    func testASubtitleCodeTypedInTheHelperKeepsItsCase() {
        let naming = ISDCFNameModel()
        naming.title = "AQuietSea"
        naming.typeSubtitleLanguage("fr")
        var built = naming.builder(standard: .smpte, packageType: "OV", fallbackTitle: "").build()
        XCTAssertTrue(built.hasPrefix("AQuietSea_FTR_F-185_EN-fr_INT_51_"), built)
        naming.typeSubtitleLanguage("FR")
        built = naming.builder(standard: .smpte, packageType: "OV", fallbackTitle: "").build()
        XCTAssertTrue(built.hasPrefix("AQuietSea_FTR_F-185_EN-FR_INT_51_"), built)
        // A language the app sets for a track is written in capitals.
        ExportNaming.setSubtitleLanguage("NL", on: naming)
        XCTAssertFalse(naming.preservesSubtitleCase)
    }

    /// The helper stores a territory as the name writes it, so what it shows
    /// is what is written: the shared builder writes a stored `GB` as `_UK_`.
    func testTheHelperHoldsATerritoryAsTheNameWritesIt() {
        let naming = ISDCFNameModel()
        for (written, shown) in [("GB", "UK"), ("UK", "UK"), ("INT", "INT"), ("BE", "BE")] {
            naming.seed(from: "AQuietSea_FTR_F-185_EN-XX_\(written)_51_2K_ALS_20261201_ALS_SMPTE_OV")
            XCTAssertEqual(naming.territory, shown, written)
            let built = naming.builder(standard: .smpte, packageType: "OV", fallbackTitle: "").build()
            XCTAssertTrue(built.hasPrefix("AQuietSea_FTR_F-185_EN-XX_\(shown)_51_"), built)
        }
    }

    // MARK: What the name states, stored with the CPL

    /// The helper's version reaches the CPL's VersionNumber in the same undo
    /// step, so the next export does not read version 1 back into the name.
    func testTheHelpersVersionIsTheCPLsVersion() {
        setCPLs(["CPL 1"])
        let id = project.compositions[0].uuid
        model.openNamingHelper(for: .composition(id))
        model.naming.versionNumber = 2
        let name = ExportNaming.helperName(for: project.compositions[0], naming: model.naming,
                                        standard: .smpte, packageType: "OV", tracks: [])
        XCTAssertTrue(name.contains("_FTR-2_"), name)
        model.useNamingResult(name, for: model.namingRequest!)
        XCTAssertEqual(project.cplMetadata.versionNumber, 2)
        model.prepareNamingForExport()
        XCTAssertEqual(model.packageName?.name, name, "still FTR-2 as the export opens")

        model.undo()
        XCTAssertEqual(project.compositions[0].title, "CPL 1")
        XCTAssertEqual(project.cplMetadata.versionNumber, 1, "one undo step for both")
    }

    /// A later CPL's kind, version and territory go into its own metadata;
    /// the first CPL's are untouched, and its version label is its own.
    func testASecondCPLsKindAndTerritoryAreItsOwn() {
        setCPLs([isdcfCPL, "CPL 2"])
        store.updateCPLMetadata(for: project.compositions[0].uuid) {
            $0.contentVersionLabel = "FirstLabel"
        }
        let first = project.cplMetadata
        let second = project.compositions[1].uuid
        model.openNamingHelper(for: .composition(second))
        model.useNamingResult("AQuietSea_TLR-3_S-239_EN-DE_DE_71_2K_ALS_20261214_ALS_SMPTE_OV",
                              for: model.namingRequest!)
        let own = project.compositionMetadata?[second]
        XCTAssertEqual(own?.contentKind, "trailer")
        XCTAssertEqual(own?.versionNumber, 3)
        XCTAssertEqual(own?.releaseTerritory, "DE")
        XCTAssertNil(own?.contentVersionLabel, "not the first CPL's label")
        XCTAssertEqual(project.cplMetadata, first)
    }

    // MARK: Only when the helper can be shown

    /// Under the Export sheet the helper cannot appear: neither the tag nor
    /// ⇧⌘N touches the fields the export is about to write from.
    func testTheHelperDoesNotOpenUnderTheExportSheet() {
        setCPLs([isdcfCPL])
        model.prepareNamingForExport()
        let fields = model.naming.fields
        model.showingExport = true
        XCTAssertFalse(model.canOpenNamingHelper)
        model.openNamingHelper(for: .composition(project.compositions[0].uuid))
        model.openNamingHelperForCommand()
        XCTAssertNil(model.namingRequest)
        XCTAssertEqual(model.naming.fields, fields)
        model.showingExport = false
        XCTAssertTrue(model.canOpenNamingHelper)
    }

    /// A CPL deleted while its title had the cursor is not named by ⇧⌘N.
    func testTheMenuCommandDoesNotNameADeletedCPL() {
        setCPLs([isdcfCPL, "CPL 2"])
        let second = project.compositions[1].uuid
        model.noteNamingFocus(.composition(second), focused: true)
        deleteComposition(second)
        model.selectedCompositionID = project.compositions[0].uuid
        model.openNamingHelperForCommand()
        XCTAssertEqual(model.namingRequest?.target, .composition(project.compositions[0].uuid))
        XCTAssertNil(model.focusedNamingTarget)
    }

    // MARK: Typing the package's name

    /// The field writes after a pause; a space typed before the next word
    /// stays, and the end of the typing trims, within the step that typed.
    func testASpaceTypedBeforeTheNextWordStays() {
        setCPLs([isdcfCPL])
        let draft = TitleDraft()
        draft.idleDelay = .seconds(60)
        draft.start(title: model.packageNameFieldText!, compositionID: NamingTarget.packageDraftID,
                    registry: model.pendingEdits) { [model] _, typed in
            model!.setPackageName(typed, final: false)
        }
        draft.text = "My Film "
        draft.edited()
        draft.flush()                       // the pause
        XCTAssertEqual(project.naming.manualOverride, "My Film ")
        draft.projectTitleChanged(to: model.packageNameFieldText!, for: NamingTarget.packageDraftID)
        XCTAssertEqual(draft.text, "My Film ", "the space is still there")
        XCTAssertEqual(model.packageName?.name, "My Film", "and is not in the folder's name")

        draft.text = "My Film Two"
        draft.edited()
        draft.flush()
        model.finishPackageName()           // the field loses the cursor
        XCTAssertEqual(project.naming.manualOverride, "My Film Two")

        draft.text = "My Film Two  "
        draft.edited()
        draft.flush()
        model.finishPackageName()
        XCTAssertEqual(project.naming.manualOverride, "My Film Two")
        model.undo()
        XCTAssertEqual(project.naming.manualOverride, "My Film Two",
                       "the trim is not a step of its own")
    }

    // MARK: The helper writes back to the name it was opened on

    func testTheHelperWritesTheCPLsTitleInOneUndoStep() {
        setCPLs(["CPL 1"])
        let id = project.compositions[0].uuid
        model.openNamingHelper(for: .composition(id))
        XCTAssertEqual(model.namingRequest?.target, .composition(id))
        model.useNamingResult("AQuietSea_FTR_F-185_EN-XX_INT_51_2K_ALS_20261214_ALS_SMPTE_OV",
                              for: model.namingRequest!)
        XCTAssertNil(model.namingRequest)
        XCTAssertEqual(project.compositions[0].title,
                       "AQuietSea_FTR_F-185_EN-XX_INT_51_2K_ALS_20261214_ALS_SMPTE_OV")
        XCTAssertTrue(model.isDirty)
        model.undo()
        XCTAssertEqual(project.compositions[0].title, "CPL 1")
    }

    /// A title being typed is written before the helper reads it, and the
    /// helper's result then replaces the draft rather than being written over.
    func testTheHelperReadsTheTypedTitleAndReplacesTheDraft() {
        setCPLs(["CPL 1"])
        let id = project.compositions[0].uuid
        let editor = ReelEditorModel(initial: document.dcpCompositions, document: document)
        let draft = TitleDraft()
        draft.idleDelay = .seconds(60)
        draft.start(title: "CPL 1", compositionID: id, registry: model.pendingEdits,
                    blankForUnnamed: true) { [editor] id, title in
            editor.setTitle(title, ofComposition: id)
        }
        draft.text = "ExampleFilm_FTR_S-239_EN-FR_FR_71_4K_ALS_20261214_ALS_SMPTE_OV"
        draft.edited()

        model.openNamingHelper(for: .composition(id))
        XCTAssertEqual(project.compositions[0].title, draft.text, "the draft is written first")
        XCTAssertEqual(model.naming.title, "ExampleFilm", "and read")
        XCTAssertEqual(model.naming.aspectRatio, "S-239")

        let result = "ExampleFilm_FTR_S-239_EN-FR_BE_71_4K_ALS_20261214_ALS_SMPTE_OV"
        model.useNamingResult(result, for: model.namingRequest!)
        draft.projectTitleChanged(to: project.compositions[0].title, for: id)
        XCTAssertEqual(draft.text, result)
        XCTAssertTrue(model.pendingEdits.isEmpty)
        model.commitPendingEdits()
        XCTAssertEqual(project.compositions[0].title, result)
    }

    func testTheHelperWritesThePackagesName() {
        setCPLs([isdcfCPL, "AQuietSea_FTR_F-185_EN-NL_BE_51_2K_ALS_20261201_ALS_SMPTE_OV"])
        model.openNamingHelper(for: .package)
        model.useNamingResult("AQuietSea_FTR_F-185_EN-FR_INT_51_2K_ALS_20261214_ALS_SMPTE_OV",
                              for: model.namingRequest!)
        XCTAssertEqual(model.packageName,
                       .init(name: "AQuietSea_FTR_F-185_EN-FR_INT_51_2K_ALS_20261214_ALS_SMPTE_OV",
                             origin: .explicit))
        XCTAssertEqual(project.compositions.map(\.title).first, isdcfCPL, "no CPL renamed")
        model.undo()
        XCTAssertNil(project.naming.manualOverride)
    }

    /// Cancel leaves the name the Export window would write as it was.
    func testCancelPutsTheHelperBack() {
        setCPLs([isdcfCPL])
        model.prepareNamingForExport()
        let before = model.naming.fields
        let shown = model.packageName
        model.openNamingHelper(for: .composition(project.compositions[0].uuid))
        model.naming.territory = "NL"
        model.cancelNaming(model.namingRequest!)
        XCTAssertNil(model.namingRequest)
        XCTAssertEqual(model.naming.fields, before)
        XCTAssertEqual(model.packageName, shown)
        XCTAssertEqual(project.compositions[0].title, isdcfCPL)
    }

    /// ⇧⌘N names the field the cursor is in, else the selected CPL.
    func testTheMenuCommandNamesTheFocusedNameElseTheSelectedCPL() {
        setCPLs([isdcfCPL, "CPL 2"])
        let second = project.compositions[1].uuid
        model.selectedCompositionID = second
        model.openNamingHelperForCommand()
        XCTAssertEqual(model.namingRequest?.target, .composition(second))
        model.cancelNaming(model.namingRequest!)

        model.noteNamingFocus(.package, focused: true)
        model.openNamingHelperForCommand()
        XCTAssertEqual(model.namingRequest?.target, .package)
        model.cancelNaming(model.namingRequest!)

        model.noteNamingFocus(.package, focused: false)
        XCTAssertNil(model.focusedNamingTarget)
    }

    // MARK: The film's title (#7)

    func testANewProjectsHelperHasTheProjectsNameAsItsTitle() {
        XCTAssertEqual(model.naming.title, "AQuietSea")
        let proposed = model.proposedName(for: project.compositions[0])
        XCTAssertTrue(proposed.hasPrefix("AQuietSea_"),
                      "a new project's CPL 1 no longer names the film Cpl1: \(proposed)")
        XCTAssertEqual(model.packageName, .init(name: "CPL 1", origin: .followsCPL),
                       "nothing named yet, nothing invented")
    }

    /// Read for another name, the helper does not keep the fields that name
    /// leaves out.
    func testTheHelperKeepsNothingFromThePreviousName() {
        let naming = ISDCFNameModel()
        naming.seed(from: "AQuietSea_FTR-3-3D_F-185_EN-XX_US-R_51_2K_ALS_20261201_ALS_SMPTE_OV")
        XCTAssertEqual(naming.dimension, "3D")
        XCTAssertEqual(naming.rating, "R")
        XCTAssertEqual(naming.versionNumber, 3)
        naming.customModifiers = "SHR"
        naming.seed(from: "AQuietSea_TLR_F-185_EN-XX_FR_51_2K_ALS_20261201_ALS_SMPTE_OV")
        XCTAssertEqual(naming.contentType, "TLR")
        XCTAssertEqual(naming.dimension, "")
        XCTAssertEqual(naming.rating, "")
        XCTAssertEqual(naming.customModifiers, "")
        XCTAssertEqual(naming.versionNumber, 1)
        XCTAssertEqual(naming.packageVersion, 0)
    }

    func testTheHelperOpenedOnAnUnnamedCPLTakesTheProjectsName() {
        model.naming.reset()
        model.openNamingHelper(for: .composition(project.compositions[0].uuid))
        XCTAssertEqual(model.naming.title, "AQuietSea")
    }

    func testATitleReadFromANameOrTypedIsKept() {
        model.naming.reset()
        setCPLs(["ExampleFilm_FTR_F-185_EN-XX_INT_51_2K_ALS_20261214_ALS_SMPTE_OV"])
        model.openNamingHelper(for: .composition(project.compositions[0].uuid))
        XCTAssertEqual(model.naming.title, "ExampleFilm")
        model.cancelNaming(model.namingRequest!)

        setCPLs(["CPL 1"])
        model.naming.title = "Typed"
        model.openNamingHelper(for: .composition(project.compositions[0].uuid))
        XCTAssertEqual(model.naming.title, "Typed")
    }

    /// "CPL 2" is not a film title — reading it as one is how the name said
    /// "Cpl2".
    func testTheHelperDoesNotReadCPLnAsATitle() {
        let naming = ISDCFNameModel()
        naming.title = "AQuietSea"
        naming.seed(from: "CPL 2")
        XCTAssertEqual(naming.title, "AQuietSea")
    }

    // MARK: Not named yet (#10)

    func testAnUnnamedCPLShowsAnEmptyFieldThatKeepsItsLabel() {
        setCPLs(["CPL 2"])
        let id = project.compositions[0].uuid
        let editor = ReelEditorModel(initial: document.dcpCompositions, document: document)
        let draft = TitleDraft()
        draft.idleDelay = .seconds(60)
        draft.start(title: "CPL 2", compositionID: id, registry: model.pendingEdits,
                    blankForUnnamed: true) { [editor] id, title in
            editor.setTitle(title, ofComposition: id)
        }
        XCTAssertEqual(draft.text, "")
        XCTAssertFalse(draft.hasPendingEdit, "an empty field left alone is no edit")
        draft.edited()
        draft.flush()
        XCTAssertEqual(project.compositions[0].title, "CPL 2", "the label stays")

        draft.text = "AQuietSea_FTR"
        draft.edited()
        draft.flush()
        XCTAssertEqual(project.compositions[0].title, "AQuietSea_FTR")

        document.dcpCompositions[0].title = "CPL 3"
        draft.projectTitleChanged(to: "CPL 3", for: id)
        XCTAssertEqual(draft.text, "", "shown empty again")
    }

    /// The package's name field does not hide a name that looks like a label.
    func testOnlyTheCPLFieldShowsTheLabelEmpty() {
        let draft = TitleDraft()
        draft.start(title: "CPL 2", compositionID: UUID(), registry: nil) { _, _ in }
        XCTAssertEqual(draft.text, "CPL 2")
    }

    /// The name proposed in the empty field: the film's title from the
    /// project, the CPL's own language — and nothing written.
    func testAnUnnamedCPLIsOfferedAnISDCFName() {
        model.naming.reset()
        setCPLs(["CPL 1"])
        var composition = project.compositions[0]
        composition.language = "NL"
        document.dcpCompositions = [composition]
        let proposed = model.proposedName(for: project.compositions[0])
        XCTAssertTrue(proposed.hasPrefix("AQuietSea_FTR_"), proposed)
        XCTAssertTrue(proposed.contains("-NL_"), proposed)
        XCTAssertTrue(proposed.hasSuffix("_SMPTE_OV"), proposed)
        XCTAssertEqual(project.compositions[0].title, "CPL 1")
        XCTAssertEqual(model.naming.title, "", "the helper is not touched")
    }
}
