import XCTest
import AlphaSubDCPRead
@testable import AlphaDCPKit

/// The package's name, decided once (#10, #39): its own name when it has one,
/// else the one CPL's, else the name the caller gives a package of several.
final class DCPPackageNameTests: XCTestCase {

    // MARK: The rule

    func testOneCPLIsFollowed() {
        let resolved = DCPPackageName.resolve(explicit: nil, cplNames: ["AQuietSea_FTR"],
                                              combined: "Helper")
        XCTAssertEqual(resolved, .init(name: "AQuietSea_FTR", origin: .followsCPL))
    }

    func testAStoredNameWins() {
        XCTAssertEqual(DCPPackageName.resolve(explicit: " ExampleFilm_Package ",
                                              cplNames: ["AQuietSea_FTR"], combined: "Helper"),
                       .init(name: "ExampleFilm_Package", origin: .explicit))
        XCTAssertEqual(DCPPackageName.resolve(explicit: "ExampleFilm_Package",
                                              cplNames: ["A", "B"], combined: "Helper"),
                       .init(name: "ExampleFilm_Package", origin: .explicit))
    }

    /// An empty override is no override — how a project that never had one
    /// reads.
    func testAnEmptyStoredNameIsNoName() {
        XCTAssertEqual(DCPPackageName.resolve(explicit: "  ", cplNames: ["A"], combined: "Helper").origin,
                       .followsCPL)
    }

    func testSeveralCPLsTakeTheCombinedName() {
        XCTAssertEqual(DCPPackageName.resolve(explicit: nil, cplNames: ["A", "B"], combined: "Helper"),
                       .init(name: "Helper", origin: .combined))
    }

    func testAFolderNameHoldsNoSlash() {
        XCTAssertEqual(DCPPackageName.cleanedFolderName(" A/B:C "), "A-B-C")
        XCTAssertNil(DCPPackageName.cleanedFolderName("   "))
    }

    /// A name still being typed keeps its spaces; only the end of the typing
    /// trims them.
    func testANameBeingTypedKeepsItsSpaces() {
        XCTAssertEqual(DCPPackageName.folderNameBeingTyped("My Film "), "My Film ")
        XCTAssertEqual(DCPPackageName.folderNameBeingTyped("A/B "), "A-B ")
        XCTAssertNil(DCPPackageName.folderNameBeingTyped("  "))
        XCTAssertEqual(DCPPackageName.cleanedFolderName("My Film "), "My Film")
    }

    // MARK: A second CPL

    /// Nothing is kept for the operator: the Package row says what the name
    /// was while it followed the one CPL.
    func testTheNameBeforeASecondCPLIsSaidNotStored() {
        let follows = DCPPackageName.Resolution(name: "AQuietSea_FTR", origin: .followsCPL)
        let combined = DCPPackageName.Resolution(name: "AQuietSea_FTR_XX", origin: .combined)
        XCTAssertEqual(DCPPackageName.nameBeforeSecondCPL(was: follows, now: combined), "AQuietSea_FTR")
        XCTAssertNil(DCPPackageName.nameBeforeSecondCPL(
            was: follows, now: .init(name: "AQuietSea_FTR", origin: .combined)), "nothing changed")
        XCTAssertNil(DCPPackageName.nameBeforeSecondCPL(was: combined, now: combined),
                     "two CPLs to three: it did not follow anything")
        XCTAssertNil(DCPPackageName.nameBeforeSecondCPL(
            was: .init(name: "Own", origin: .explicit), now: .init(name: "Own", origin: .explicit)))
        XCTAssertNil(DCPPackageName.nameBeforeSecondCPL(was: nil, now: combined))
    }

    // MARK: Not named yet

    func testTheLabelANewCPLIsGivenIsNotAName() {
        for title in ["CPL 1", "CPL 2", "CPL 12", "CPL 999", "", "   "] {
            XCTAssertTrue(DCPPackageName.isUnnamedCPLTitle(title), title)
        }
        for title in ["CPL", "CPL1", "CPL 1 copy", "CPL 2a", "AQuietSea_FTR_F_EN-XX_INT_51_2K_ALS_20261214_ALS_SMPTE_OV", "Version 2"] {
            XCTAssertFalse(DCPPackageName.isUnnamedCPLTitle(title), title)
        }
    }

    /// Exactly the label the app writes, and nothing wider: a title that
    /// only looks like it is a name somebody typed, and an export must not
    /// wait for it to be "named".
    func testATitleThatOnlyLooksLikeTheLabelIsAName() {
        for title in ["CPL 2023", "CPL 1000", "CPL 0", "CPL 02", "CPL 007", "CPL  2", "CPL\t2", " CPL 2",
                      "CPL 2 ", "cpl 2", "Cpl 2", "CPL 2 (festival)", "CPL -2", "CPL +2", "CPL 2.0",
                      "CPL ２", "CPL ٢", "CPL two", "CPL 2\n"] {
            XCTAssertFalse(DCPPackageName.isUnnamedCPLTitle(title), "“\(title)”")
        }
        // What the app writes is what the test recognises, whatever the
        // CPL's place in the project has since become.
        XCTAssertEqual(DCPPackageName.unnamedCPLTitle(1), "CPL 1")
        XCTAssertEqual(DCPPackageName.unnamedCPLTitle(12), "CPL 12")
        for ordinal in 1...999 {
            XCTAssertTrue(DCPPackageName.isUnnamedCPLTitle(DCPPackageName.unnamedCPLTitle(ordinal)), "\(ordinal)")
        }
    }

    // MARK: The film's title

    func testAProjectNameBecomesADCNCTitle() {
        XCTAssertEqual(DCPPackageName.filmTitle(fromProjectName: "A Quiet Sea"), "AQuietSea")
        XCTAssertEqual(DCPPackageName.filmTitle(fromProjectName: "a quiet sea"), "AQuietSea")
        XCTAssertEqual(DCPPackageName.filmTitle(fromProjectName: "AQuietSea"), "AQuietSea")
        XCTAssertEqual(DCPPackageName.filmTitle(fromProjectName: "ExampleFilm (2026)!"), "ExampleFilm2026")
        XCTAssertEqual(DCPPackageName.filmTitle(fromProjectName: "l'été d'une mer calme"), "LEteDUneMerCalme")
        XCTAssertEqual(DCPPackageName.filmTitle(fromProjectName: "Œuvre, Straße"), "OEuvreStrasse")
    }

    /// No title is better than one that says "Untitled".
    func testAProjectWithNoNameGivesNoTitle() {
        XCTAssertEqual(DCPPackageName.filmTitle(fromProjectName: ""), "")
        XCTAssertEqual(DCPPackageName.filmTitle(fromProjectName: "Untitled"), "")
        XCTAssertEqual(DCPPackageName.filmTitle(fromProjectName: " — "), "")
    }

    // MARK: The planner reads the same rule

    func testThePlannersNameFollowsItsOneCPL() {
        var project = DCPProject(title: "A Quiet Sea", profile: .smpteBv21)
        project.compositions = [DCPComposition(uuid: UUID(), standard: .smpte, title: "AQuietSea_FTR")]
        XCTAssertEqual(DCPExportPlanner.packageName(of: project), "AQuietSea_FTR")

        project.cplNameOverrides = [project.compositions[0].uuid: "Custom_CPL"]
        XCTAssertEqual(DCPExportPlanner.packageName(of: project), "Custom_CPL")

        project.naming.manualOverride = "ExampleFilm_Package"
        XCTAssertEqual(DCPExportPlanner.packageName(of: project), "ExampleFilm_Package")
    }

    func testThePlannersNameForSeveralCPLsIsTheContentTitle() {
        var project = DCPProject(title: "A Quiet Sea", profile: .smpteBv21)
        project.compositions = [DCPComposition(uuid: UUID(), standard: .smpte, title: "A"),
                                DCPComposition(uuid: UUID(), standard: .smpte, title: "B")]
        XCTAssertEqual(DCPExportPlanner.packageName(of: project), "A Quiet Sea")
        project.cplMetadata.contentTitleText = "AQuietSea"
        XCTAssertEqual(DCPExportPlanner.packageName(of: project), "AQuietSea")
    }

    /// Stored in the field that was always there: no format change, and a
    /// save keeps it.
    func testTheStoredNameIsSaved() throws {
        var project = DCPProject(title: "A Quiet Sea", profile: .smpteBv21)
        project.compositions = [DCPComposition(uuid: UUID(), standard: .smpte, title: "AQuietSea_FTR")]
        let store = DCPProjectStore(project: project)
        store.setPackageName("ExampleFilm_Package")
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("DCPPackageNameTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("p.\(DCPProjectArchive.fileExtension)")
        try DCPProjectArchive.write(project: store.project, embeddedTracks: [:], to: url)
        XCTAssertEqual(try DCPProjectArchive.read(from: url).project.naming.manualOverride,
                       "ExampleFilm_Package")
    }

    // MARK: The folder is a folder name (B2)

    private func folder(_ cplName: String) -> String {
        DCPPackageName.resolve(explicit: nil, cplNames: [cplName], combined: "").name
    }

    func testAPathSeparatorOrAColonIsNotWrittenIntoTheFolder() {
        XCTAssertEqual(folder("Film 16/9"), "Film 16-9")
        XCTAssertEqual(folder("Film 16\\9"), "Film 16-9")
        XCTAssertEqual(folder("Film: Part One"), "Film- Part One")
    }

    /// A package travels on exFAT drives and SMB shares, which refuse
    /// `? * " < > |` and a name that ends in a dot or a space.
    func testCharactersOtherVolumesRefuseAreNotWrittenIntoTheFolder() {
        XCTAssertEqual(folder("What? A *Quiet* \"Sea\" <1|2>"), "What- A -Quiet- -Sea- -1-2-")
        XCTAssertEqual(folder("A Quiet Sea."), "A Quiet Sea")
        XCTAssertEqual(folder("A Quiet Sea vol. 2 ..."), "A Quiet Sea vol. 2")
        XCTAssertEqual(folder("A Quiet Sea. ."), "A Quiet Sea")
        XCTAssertEqual(folder("..."), DCPPackageName.resolve(explicit: nil, cplNames: [""], combined: "").name)
        XCTAssertEqual(DCPPackageName.cleanedFolderName("AQuietSea_FTR_F_EN-XX_51_2K_SMPTE_OV?"),
                       "AQuietSea_FTR_F_EN-XX_51_2K_SMPTE_OV-")
        // Typed in the main window: replaced as it is typed, trimmed at the end.
        XCTAssertEqual(DCPPackageName.folderNameBeingTyped("A Quiet Sea?"), "A Quiet Sea-")
        XCTAssertEqual(DCPPackageName.folderNameBeingTyped("A Quiet Sea."), "A Quiet Sea.")
        // An ISDCF name has none of these: it is written as it is.
        let isdcf = "AQuietSea_FTR-2_F-185_EN-fr_INT-AL_51-HI-VI_2K_ALS_20261201_ALS_SMPTE_VF-1"
        XCTAssertEqual(folder(isdcf), isdcf)
    }

    func testControlCharactersAreRemoved() {
        XCTAssertEqual(folder("A Quiet\nSea"), "A QuietSea")
        XCTAssertEqual(folder("A Quiet\tSea\u{7F}"), "A QuietSea")
    }

    func testNoLeadingDotAndNoEdgeSpaces() {
        XCTAssertEqual(folder(".hidden"), "hidden")
        XCTAssertEqual(folder(" .. A Quiet Sea  "), "A Quiet Sea")
    }

    func testAtMost255BytesCutOnACharacterBoundary() {
        let long = String(repeating: "é", count: 200)   // 400 bytes
        let name = folder(long)
        XCTAssertLessThanOrEqual(name.utf8.count, 255)
        XCTAssertEqual(name, String(repeating: "é", count: 127))
    }

    func testNeverEmpty() {
        XCTAssertEqual(folder("..."), "Untitled")
        XCTAssertEqual(DCPPackageName.resolve(explicit: nil, cplNames: ["a", "b"], combined: "/").name, "-")
        XCTAssertEqual(DCPPackageName.resolve(explicit: nil, cplNames: ["a", "b"], combined: "\n").name,
                       "Untitled")
    }

    func testAStoredNameIsCleanedToo() {
        XCTAssertEqual(DCPPackageName.resolve(explicit: "Festival 16/9 ", cplNames: ["x"], combined: "").name,
                       "Festival 16-9")
    }

    func testATitleIsFlattenedToOneLine() {
        XCTAssertEqual(DCPPackageName.flattenedTitle("A Quiet\nSea\t2 "), "A Quiet Sea 2")
    }
}
