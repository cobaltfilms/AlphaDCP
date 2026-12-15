import XCTest
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaSubDCPNaming
import AlphaDCPKit
@testable import AlphaDCPApp

/// A title is never written where it contradicts the export it names
/// (`ExportNameCheck`): the Export window lists `current → corrected`, refuses
/// while anything contradicts, and one action writes every correction. Each
/// case ends on what the writer puts in the CPL and the folder.
@MainActor
final class ExportNameCheckTests: XCTestCase {

    private var today: String { ExportNameCheck.today() }

    private let ovName = "AQuietSea_FTR_F-185_EN-XX_INT_51_2K_ALS_20261201_ALS_SMPTE_OV"

    // MARK: Helpers

    private func newProject() -> AlphaDCPModel {
        let model = AlphaDCPModel()
        model.createProject(title: "A Quiet Sea", profile: .smpte422, fps: 24)
        return model
    }

    /// A reel whose picture lives in the package, as an imported OV's does.
    private func pictureReel(_ raster: String = "1998 1080") -> DCPReel {
        var picture = DCPAssetRef(kind: .picture, editRateNum: 24, intrinsicDuration: 48,
                                  duration: 48, packagePath: "picture.mxf")
        picture.aspectRaw = raster
        return DCPReel(picture: picture)
    }

    /// An OV as imported: one CPL with its picture, and the metadata the
    /// import stores for it (`AlphaDCPModel.cplMetadata(importedFrom:)`) —
    /// the CPL's own ReleaseTerritory, which for an international release is
    /// `001`, not the name's `INT`, and its VersionNumber only if it states
    /// one. Storing what the title says instead hid a refusal of every
    /// imported `_INT_` package.
    private func importedOV(_ title: String? = nil, releaseTerritory: String? = "001",
                            versionNumber: Int? = nil, standard: DCPStandard = .smpte,
                            raster: String = "1998 1080",
                            subtitle: String? = nil) -> AlphaDCPModel {
        let model = newProject()
        var reel = pictureReel(raster)
        if let subtitle {
            reel.subtitle = DCPAssetRef(kind: .subtitle, editRateNum: 24, intrinsicDuration: 48,
                                        duration: 48, language: subtitle, packagePath: "subtitle.mxf")
        }
        var composition = DCPComposition(standard: standard, title: title ?? ovName, reels: [reel])
        composition.metadata.releaseTerritory = releaseTerritory
        composition.metadata.versionNumber = versionNumber
        // The reader's rule: the language the title states, kept as a claim.
        if let stated = ISDCFNameParser.parse(composition.title).subtitleLanguage, !stated.isEmpty {
            composition.titleLanguage = stated
        }
        model.document!.dcpCompositions = [composition]
        let stored = AlphaDCPModel.cplMetadata(importedFrom: composition)
        model.store!.updateCPLMetadata(for: composition.uuid) { $0 = stored }
        return model
    }

    /// A project whose CPLs were typed, as an older build left them: titles
    /// only, the stored metadata untouched.
    private func typedProject(_ titles: [String], raster: String = "1998 1080") -> AlphaDCPModel {
        let model = newProject()
        model.document!.dcpCompositions = titles.map {
            DCPComposition(standard: .smpte, title: $0, reels: [pictureReel(raster)])
        }
        return model
    }

    private func names(_ model: AlphaDCPModel, packageType: String = "OV",
                       standard: DCPStandard = .smpte, tracks: [Track] = [],
                       selected: [Int] = [], overrides: [UUID: String] = [:],
                       subtitleFree: Bool = false, perTrackVF: Bool = false) -> ExportWindowRequests {
        let project = model.store!.project
        ExportNaming.prepare(model.naming, project: project)
        return ExportWindowRequests(
            project: project, naming: model.naming, tracks: tracks, standard: standard,
            packageType: packageType, exportedCompositions: project.compositions,
            selectedTracks: selected, cplNameOverrides: overrides,
            compositionDrivenSubtitles: false, includeSubtitleFreeCPL: subtitleFree,
            separateVFPerTrack: perTrackVF)
    }

    /// The CPL the writer builds for one version of a request.
    private func cplXML(_ request: DCPPackageWriter.Request, _ index: Int = 0) -> String {
        let version = request.versions[index]
        var versionRequest = request
        if let kind = version.contentKind { versionRequest.contentKind = kind }
        if let label = version.contentVersionLabel { versionRequest.contentVersionLabel = label }
        if let metadata = version.metadata { versionRequest.metadata = metadata }
        return DCPPackageWriter.buildCPL(request: versionRequest, cplName: version.cplName,
                                         cplUUID: UUID(), subtitleRefs: [nil])
    }

    private func element(_ name: String, in xml: String) -> String? {
        guard let open = xml.range(of: "<\(name)"),
              let close = xml.range(of: ">", range: open.upperBound..<xml.endIndex),
              let end = xml.range(of: "</\(name)>", range: close.upperBound..<xml.endIndex)
        else { return nil }
        return String(xml[close.upperBound..<end.lowerBound])
    }

    private func track(_ language: String) -> Track {
        var track = Track(name: language.uppercased(), language: .init(language))
        track.frameRate = .fps24
        return track
    }

    // MARK: An OV re-exported as a VF with new subtitles — the daily case

    func testAnOVReExportedAsAVFWithNewSubtitlesIsRefusedThenUpdated() throws {
        let model = importedOV()
        let id = model.store!.project.compositions[0].uuid
        model.document!.dcpCompositions[0].language = "FR"   // French subtitles added
        model.isDirty = false

        let issues = names(model, packageType: "VF").nameIssues
        XCTAssertEqual(issues.count, 1)
        XCTAssertEqual(issues[0].fields, [.subtitleLanguage, .packageType])
        XCTAssertTrue(issues[0].blocks)
        XCTAssertTrue(issues[0].dateIsNotToday)
        // The two disputed tokens, where they stand; the date is the name's.
        let corrected = "AQuietSea_FTR_F-185_EN-FR_INT_51_2K_ALS_20261201_ALS_SMPTE_VF"
        XCTAssertEqual(issues[0].corrected, corrected)
        // What `main` wrote for this export — the helper's fields, today —
        // is the same name once the operator ticks the date.
        let main = "AQuietSea_FTR_F-185_EN-FR_INT_51_2K_ALS_\(today)_ALS_SMPTE_VF"
        XCTAssertEqual(issues[0].correctedDatedToday, main)
        XCTAssertEqual(ExportWindowRequests.namesToWrite(issues).titles, [id: corrected])
        XCTAssertEqual(ExportWindowRequests.namesToWrite(issues, datedToday: [.composition(id)]).titles,
                       [id: main])

        model.useNames([id: corrected])
        XCTAssertTrue(model.isDirty)
        XCTAssertFalse(names(model, packageType: "VF").nameIssues.contains(where: \.blocks))
        let request = names(model, packageType: "VF").build(mediaMode: .copy).requests[0]
        XCTAssertEqual(request.packageName, corrected)
        let xml = cplXML(request)
        XCTAssertEqual(element("ContentTitleText", in: xml), corrected)
        XCTAssertEqual(element("AnnotationText", in: xml), corrected)
        XCTAssertEqual(element("meta:ReleaseTerritory", in: xml), "001")

        model.undo()
        XCTAssertEqual(model.store!.project.compositions[0].title, ovName, "one undo step")
    }

    /// The same, encrypted: the check is the name's, the request's keys
    /// change nothing in it.
    func testAnEncryptedRequestWritesTheCorrectedName() {
        let model = importedOV()
        model.document!.dcpCompositions[0].language = "FR"
        let issue = names(model, packageType: "VF").nameIssues[0]
        model.useNames([model.store!.project.compositions[0].uuid: issue.corrected])
        var request = names(model, packageType: "VF").build(mediaMode: .copy).requests[0]
        request.encrypt = true
        XCTAssertEqual(element("ContentTitleText", in: cplXML(request)),
                       "AQuietSea_FTR_F-185_EN-FR_INT_51_2K_ALS_20261201_ALS_SMPTE_VF")
    }

    /// VF chosen in the helper is kept, and a name that says VF in a VF
    /// export contradicts nothing.
    func testVFChosenInTheHelperIsWrittenAsVF() {
        let model = importedOV()
        let id = model.store!.project.compositions[0].uuid
        let vf = "AQuietSea_FTR_F-185_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_VF"
        model.openNamingHelper(for: .composition(id))
        model.naming.packageType = "VF"
        model.useNamingResult(vf, for: model.namingRequest!)
        let type = ExportNaming.packageType(model.naming, project: model.store!.project)
        XCTAssertEqual(type, "VF")
        let built = names(model, packageType: type)
        XCTAssertTrue(built.nameIssues.isEmpty)
        XCTAssertEqual(element("ContentTitleText", in: cplXML(built.build(mediaMode: .copy).requests[0])), vf)
    }

    func testAnotherStandardIsAContradiction() {
        let model = importedOV()
        let issue = names(model, standard: .interop).nameIssues[0]
        XCTAssertEqual(issue.fields, [.standard])
        XCTAssertEqual(issue.corrected, "AQuietSea_FTR_F-185_EN-XX_INT_51_2K_ALS_20261201_ALS_IOP_OV")
    }

    /// A date that is not today's is said, never refused, and never changed
    /// unasked: the correction offered is the name itself until it is ticked.
    func testADateNotTodayIsANoticeNotARefusal() {
        let model = importedOV()
        let id = model.store!.project.compositions[0].uuid
        let issues = names(model).nameIssues
        XCTAssertEqual(issues.count, 1)
        XCTAssertEqual(issues[0].fields, [])
        XCTAssertFalse(issues[0].blocks)
        XCTAssertEqual(issues[0].corrected, ovName)
        XCTAssertEqual(issues[0].correctedDatedToday,
                       "AQuietSea_FTR_F-185_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV")
        XCTAssertTrue(ExportWindowRequests.namesToWrite(issues).titles.isEmpty, "not ticked: not written")
        XCTAssertEqual(ExportWindowRequests.namesToWrite(issues, datedToday: [.composition(id)]).titles,
                       [id: "AQuietSea_FTR_F-185_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"])
        // Exported as it is, under the name it has.
        let request = names(model).build(mediaMode: .copy).requests[0]
        XCTAssertEqual(request.packageName, ovName)
        XCTAssertEqual(element("ContentTitleText", in: cplXML(request)), ovName)
    }

    func testAFreeTextTitleIsNotSecondGuessed() {
        let model = importedOV("A Quiet Sea festival copy")
        XCTAssertTrue(names(model, packageType: "VF", standard: .interop).nameIssues.isEmpty)
    }

    /// Frame rate (when stated), aspect and sound against the files are
    /// said, never refused: the files are as delivered, and nothing done in
    /// this app made the name stale. Each has its one-click correction.
    func testFrameRateAspectAndSoundAreNotices() {
        let title = "AQuietSea_FTR-48_S-239_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"
        let model = importedOV(title)
        let id = model.store!.project.compositions[0].uuid
        let issues = names(model).nameIssues
        XCTAssertEqual(issues.map(\.fields), [[]])
        XCTAssertEqual(issues.map(\.blocks), [false])
        guard let issue = issues.first else { return }
        XCTAssertEqual(issue.corrected, title)
        XCTAssertEqual(issue.notices.map(\.field), [.frameRate, .aspect])
        XCTAssertEqual(issue.notices.map(\.kind), [.essence, .essence])
        XCTAssertEqual(issue.notices.map(\.said), ["48", "S"])
        XCTAssertEqual(issue.notices.map(\.stored), ["24", "F"])
        XCTAssertEqual(issue.notices.map(\.offer), ["FTR", "F-239"])
        XCTAssertEqual(issue.notices[1].note, "aspect: the name says S, the files say F. The name is written as it is.")
        // Unticked: exported under the name it has.
        XCTAssertTrue(ExportWindowRequests.namesToWrite(issues).titles.isEmpty)
        let request = names(model).build(mediaMode: .copy).requests[0]
        XCTAssertEqual(request.packageName, title)
        XCTAssertEqual(element("ContentTitleText", in: cplXML(request)), title)
        // Ticked: 24 fps is not stated; the container is flat, the image
        // still 2.39.
        XCTAssertEqual(ExportWindowRequests.namesToWrite(
            issues, applying: [.composition(id): [.frameRate, .aspect]]).titles,
                       [id: "AQuietSea_FTR_F-239_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"])
        XCTAssertEqual(ExportWindowRequests.namesToWrite(
            issues, applying: [.composition(id): [.aspect]]).titles,
                       [id: "AQuietSea_FTR-48_F-239_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"])

        // Sound only when the file has fewer channels than the name needs.
        let name = "AQuietSea_FTR_F-185_EN-XX_INT_71-HI-VI_2K_ALS_\(today)_ALS_SMPTE_OV"
        let six = ExportNameCheck.check(name, against: ExportNameFacts(audioChannels: 6))
        XCTAssertEqual(six?.fields, [])
        XCTAssertEqual(six?.corrected, name)
        XCTAssertEqual(six?.notices.map(\.field), [.audio])
        XCTAssertEqual(six?.notices.first?.note, "sound: the name says 71, the files say 51. The name is written as it is.")
        XCTAssertEqual(six?.proposed(applying: [.audio]),
                       "AQuietSea_FTR_F-185_EN-XX_INT_51-HI-VI_2K_ALS_\(today)_ALS_SMPTE_OV")
        let rate = ExportNameCheck.check("AQuietSea_FTR-2-48_F-185_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV",
                                         against: ExportNameFacts(frameRate: 25))
        XCTAssertEqual(rate?.fields, [])
        XCTAssertEqual(rate?.proposed(applying: [.frameRate]),
                       "AQuietSea_FTR-2-25_F-185_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV")
    }

    /// "CPL n" is refused, and the refusal says why.
    func testADefaultLookingTitleIsRefusedAsNotNamed() {
        let model = newProject()
        let issue = names(model).nameIssues[0]
        XCTAssertTrue(issue.unnamed)
        XCTAssertEqual(issue.current, "CPL 1")
        XCTAssertTrue(issue.note.contains("CPL n"), issue.note)
        XCTAssertTrue(issue.corrected.hasPrefix("AQuietSea_FTR_"), issue.corrected)
    }

    // MARK: 1 — a territory is compared as a territory

    /// `INT` in the name and `001` in the CPL are one territory, and so are
    /// `UK` and `GB`: an imported package exports without a refusal, under
    /// its own name, and neither CPL code ever enters a name.
    func testAnImportedInternationalOrUKPackageIsNotRefused() {
        let uk = "AQuietSea_FTR_F-185_EN-XX_UK-15_51_2K_ALS_20261201_ALS_SMPTE_OV"
        for (title, stored) in [(ovName, "001"), (uk, "GB")] {
            let model = importedOV(title, releaseTerritory: stored)
            XCTAssertEqual(model.store!.project.cplMetadata.releaseTerritory, stored, "as the import stores it")
            let issues = names(model).nameIssues
            XCTAssertEqual(issues.map(\.fields), [[]], title)
            XCTAssertEqual(issues[0].correctedDatedToday.replacingOccurrences(of: today, with: "20261201"),
                           title, "only the date would change")
            let request = names(model).build(mediaMode: .copy).requests[0]
            XCTAssertEqual(request.packageName, title)
            let xml = cplXML(request)
            XCTAssertEqual(element("ContentTitleText", in: xml), title)
            XCTAssertEqual(element("meta:ReleaseTerritory", in: xml), stored)
            // Typing the same title again stores nothing new.
            model.useNames([model.store!.project.compositions[0].uuid: title + " "])
            XCTAssertEqual(model.store!.project.cplMetadata.releaseTerritory, stored)
        }
    }

    /// A stored territory that IS another one is metadata against the name:
    /// said, never refused. Both are written as they are; the correction
    /// offered changes the name, to the Metadata tab's territory in the
    /// name's code — `UK` for a stored `GB`, `INT` for `001`.
    func testAnotherTerritoryIsANoticeAndItsCorrectionChangesTheName() {
        let france = importedOV(releaseTerritory: "FR")   // the name says INT, the CPL says FR
        let id = france.store!.project.compositions[0].uuid
        var issue = names(france).nameIssues[0]
        XCTAssertEqual(issue.fields, [])
        XCTAssertFalse(issue.blocks)
        XCTAssertEqual(issue.notices.map(\.field), [.territory])
        XCTAssertEqual(issue.notices[0].kind, .metadata)
        XCTAssertEqual(issue.notices[0].said, "INT")
        XCTAssertEqual(issue.notices[0].stored, "FR")
        XCTAssertEqual(issue.notices[0].offer, "FR")
        XCTAssertEqual(issue.corrected, ovName)
        // Exported as it is: the name unchanged, the CPL's territory unchanged.
        let request = names(france).build(mediaMode: .copy).requests[0]
        XCTAssertEqual(request.packageName, ovName)
        XCTAssertEqual(element("ContentTitleText", in: cplXML(request)), ovName)
        XCTAssertEqual(element("meta:ReleaseTerritory", in: cplXML(request)), "FR")
        // Written only when ticked, and then it is the name that changes.
        XCTAssertTrue(ExportWindowRequests.namesToWrite([issue]).titles.isEmpty)
        XCTAssertEqual(ExportWindowRequests.namesToWrite([issue], applying: [.composition(id): [.territory]]).titles,
                       [id: "AQuietSea_FTR_F-185_EN-XX_FR_51_2K_ALS_20261201_ALS_SMPTE_OV"])

        let rated = "AQuietSea_FTR_F-185_EN-XX_BE-AL_51_2K_ALS_20261201_ALS_SMPTE_OV"
        issue = names(importedOV(rated, releaseTerritory: "GB")).nameIssues[0]
        XCTAssertEqual(issue.fields, [])
        XCTAssertEqual(issue.notices.map(\.offer), ["UK-AL"])
        XCTAssertEqual(issue.proposed(datedToday: false, applying: [.territory]),
                       "AQuietSea_FTR_F-185_EN-XX_UK-AL_51_2K_ALS_20261201_ALS_SMPTE_OV")
        issue = names(importedOV(rated, releaseTerritory: "001")).nameIssues[0]
        XCTAssertEqual(issue.proposed(datedToday: false, applying: [.territory]),
                       "AQuietSea_FTR_F-185_EN-XX_INT-AL_51_2K_ALS_20261201_ALS_SMPTE_OV")
        // Free text in the Metadata tab is not a code a name can carry.
        XCTAssertEqual(names(importedOV(releaseTerritory: "Worldwide")).nameIssues.map(\.notices), [[]])
    }

    /// A custom field before the language is not a territory. Read as one,
    /// `HFR` was "corrected" to the stored territory: the custom field
    /// destroyed and the territory written twice. Nothing is judged unless
    /// the token is a territory code in the field after the language, and a
    /// refused token elsewhere is still replaced without touching it.
    func testACustomFieldBeforeTheLanguageIsNeverReadAsATerritory() {
        for custom in ["HFR", "DCI", "IMAX"] {
            let name = "AQuietSea_FTR_F_\(custom)_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"
            XCTAssertNil(ExportNameCheck.check(name, against: ExportNameFacts(territory: "BE")), name)
            XCTAssertNil(ExportNameCheck.check(name, against: ExportNameFacts(subtitleLanguage: "XX", territory: "001")), name)
            XCTAssertNil(ExportNameCheck.certainTerritory(of: name), name)
            let check = ExportNameCheck.check(name, against: ExportNameFacts(packageType: "VF", territory: "BE"))
            XCTAssertEqual(check?.fields, [.packageType], name)
            XCTAssertEqual(check?.proposed(applying: [.territory, .version]),
                           "AQuietSea_FTR_F_\(custom)_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_VF")
            // Typed as a title, it stores no territory either.
            var stored = DCPCPLMetadata()
            stored.releaseTerritory = "BE"
            XCTAssertEqual(AlphaDCPModel.metadata(stored, statedBy: name, startsOwnEntry: false).releaseTerritory, "BE")
        }
        XCTAssertEqual(ExportNameCheck.certainTerritory(of: ovName), "INT")
    }

    // MARK: 2 — only the disputed tokens are replaced

    /// Everything the check does not dispute stays where it is, as written:
    /// a long title, the order of the type's modifiers, a burned-in code, the
    /// rating, the sound's suffixes, 4K, the studio, the date, the facility.
    func testACorrectionKeepsEveryOtherTokenAsWritten() {
        let name = "AQuietSeaAtDaybreak_FTR-2-Temp-3D_S-239_EN-fr_BE-AL_71-HI-VI_4K_ST_20261201_FAC_SMPTE_OV"
        let model = importedOV(name, releaseTerritory: "BE", versionNumber: 2, raster: "2048 858")
        let issue = names(model, packageType: "VF").nameIssues[0]
        XCTAssertEqual(issue.fields, [.packageType])
        XCTAssertEqual(issue.corrected,
                       "AQuietSeaAtDaybreak_FTR-2-Temp-3D_S-239_EN-fr_BE-AL_71-HI-VI_4K_ST_20261201_FAC_SMPTE_VF")
        XCTAssertEqual(issue.correctedDatedToday,
                       "AQuietSeaAtDaybreak_FTR-2-Temp-3D_S-239_EN-fr_BE-AL_71-HI-VI_4K_ST_\(today)_FAC_SMPTE_VF")
    }

    /// Every field at once. Refused and replaced in place: what was changed
    /// or chosen here — the subtitle track's language, OV/VF, the standard.
    /// Said, and replaced only when ticked: what the files say (frame rate,
    /// sound, aspect) and what the Metadata tab says (version, territory).
    /// The caption suffix, the rating, the sound's suffixes and the rest are
    /// kept.
    func testEveryDisputedTokenIsReplacedWhereItStands() {
        let name = "AQuietSeaAtDaybreak_FTR-2-Temp-3D-48_S-239_EN-FR-OCAP_BE-AL_71-HI-VI_4K_ST_20261201_FAC_SMPTE_OV"
        let facts = ExportNameFacts(subtitleLanguage: "NL", packageType: "VF", standard: .interop,
                                    frameRate: 25, audioChannels: 6, aspectLetter: "F",
                                    versionNumber: 3, territory: "001")
        let check = ExportNameCheck.check(name, against: facts)
        XCTAssertEqual(check?.fields, [.subtitleLanguage, .packageType, .standard])
        XCTAssertEqual(check?.notices.map(\.field), [.frameRate, .audio, .aspect, .version, .territory])
        XCTAssertEqual(check?.notices.map(\.kind), [.essence, .essence, .essence, .metadata, .metadata])
        XCTAssertEqual(check?.notices.map(\.offer),
                       ["FTR-2-Temp-3D-25", "51-HI-VI", "F-239", "FTR-3-Temp-3D-48", "INT-AL"])
        XCTAssertEqual(check?.corrected,
                       "AQuietSeaAtDaybreak_FTR-2-Temp-3D-48_S-239_EN-NL-OCAP_BE-AL_71-HI-VI_4K_ST_20261201_FAC_IOP_VF")
        XCTAssertEqual(check?.proposed(applying: [.frameRate, .audio, .aspect]),
                       "AQuietSeaAtDaybreak_FTR-2-Temp-3D-25_F-239_EN-NL-OCAP_BE-AL_51-HI-VI_4K_ST_20261201_FAC_IOP_VF")
        XCTAssertEqual(check?.proposed(applying: [.frameRate, .audio, .aspect, .version, .territory]),
                       "AQuietSeaAtDaybreak_FTR-3-Temp-3D-25_F-239_EN-NL-OCAP_INT-AL_51-HI-VI_4K_ST_20261201_FAC_IOP_VF")

        // Update DCP changes no essence and keeps the package's type and
        // standard: it refuses the subtitle language alone.
        let update = ExportNameCheck.check(name, against: facts, refusing: ExportNameCheck.refusedAtUpdate)
        XCTAssertEqual(update?.fields, [.subtitleLanguage])
        XCTAssertEqual(update?.notices.map(\.field),
                       [.packageType, .standard, .frameRate, .audio, .aspect, .version, .territory])
        XCTAssertEqual(update?.corrected,
                       "AQuietSeaAtDaybreak_FTR-2-Temp-3D-48_S-239_EN-NL-OCAP_BE-AL_71-HI-VI_4K_ST_20261201_FAC_SMPTE_OV")
    }

    func testFieldsTheParserDoesNotModelSurviveACorrection() {
        // No facility: none is invented.
        var check = ExportNameCheck.check("AQuietSea_FTR_F-185_EN-XX_INT_51_2K_ALS_20261201_SMPTE_OV",
                                          against: ExportNameFacts(packageType: "VF"))
        XCTAssertEqual(check?.corrected, "AQuietSea_FTR_F-185_EN-XX_INT_51_2K_ALS_20261201_SMPTE_VF")
        // The older `SMPTE-3D` spelling of the standard field.
        check = ExportNameCheck.check("AQuietSea_FTR-3D_F-185_EN-XX_INT_51_2K_ALS_20261201_ALS_SMPTE-3D_OV",
                                      against: ExportNameFacts(packageType: "VF", standard: .smpte))
        XCTAssertEqual(check?.fields, [.packageType])
        XCTAssertEqual(check?.corrected, "AQuietSea_FTR-3D_F-185_EN-XX_INT_51_2K_ALS_20261201_ALS_SMPTE-3D_VF")
        // No resolution, lower-case studio, `VF-2` made an OV.
        check = ExportNameCheck.check("AQuietSea_TLR-B_F_FR-XX_BE_20_als_20261201_ALS_IOP_VF-2",
                                      against: ExportNameFacts(packageType: "OV"))
        XCTAssertEqual(check?.corrected, "AQuietSea_TLR-B_F_FR-XX_BE_20_als_20261201_ALS_IOP_OV")
        // A version the name does not state yet goes after the type.
        check = ExportNameCheck.check("AQuietSea_FTR-3D_F-185_EN-XX_INT_51_2K_ALS_20261201_ALS_SMPTE_OV",
                                      against: ExportNameFacts(versionNumber: 2))
        XCTAssertEqual(check?.proposed(applying: [.version]),
                       "AQuietSea_FTR-2-3D_F-185_EN-XX_INT_51_2K_ALS_20261201_ALS_SMPTE_OV")
    }

    /// Subtitles: a caption suffix and the audio code stay, two languages are
    /// both the name's, and only a language the name does not have disputes.
    func testTheSubtitleTokenAloneIsReplaced() {
        var check = ExportNameCheck.check("AQuietSea_FTR_F-185_FR-FR-OCAP_BE_51_2K_ALS_20261201_ALS_SMPTE_OV",
                                          against: ExportNameFacts(subtitleLanguage: "NL"))
        XCTAssertEqual(check?.fields, [.subtitleLanguage])
        XCTAssertEqual(check?.corrected, "AQuietSea_FTR_F-185_FR-NL-OCAP_BE_51_2K_ALS_20261201_ALS_SMPTE_OV")
        check = ExportNameCheck.check("AQuietSea_FTR_F-185_EN-FR-NL_BE_51_2K_ALS_20261201_ALS_SMPTE_OV",
                                      against: ExportNameFacts(subtitleLanguage: "DE"))
        XCTAssertEqual(check?.corrected, "AQuietSea_FTR_F-185_EN-DE_BE_51_2K_ALS_20261201_ALS_SMPTE_OV")
        // No subtitle track proves nothing: never `XX`. Said, and the
        // correction offered is the burned-in form.
        for (written, burned) in [("EN-FR", "EN-fr"), ("EN-FR-NL", "EN-fr-nl"), ("FR-NL+DE", "FR-nl+de")] {
            let name = "AQuietSea_FTR_F-185_\(written)_BE_51_2K_ALS_20261201_ALS_SMPTE_OV"
            check = ExportNameCheck.check(name, against: ExportNameFacts(subtitleLanguage: "XX"))
            XCTAssertEqual(check?.fields, [], written)
            XCTAssertEqual(check?.corrected, name)
            XCTAssertEqual(check?.notices.map(\.kind), [.noSubtitleTrack])
            XCTAssertEqual(check?.notices.map(\.offer), [burned])
            XCTAssertEqual(check?.proposed(applying: [.subtitleLanguage]),
                           "AQuietSea_FTR_F-185_\(burned)_BE_51_2K_ALS_20261201_ALS_SMPTE_OV")
        }
        // A language field that is not made of language codes is not corrected.
        check = ExportNameCheck.check("AQuietSea_FTR_F-185_EN-QQQ_BE_51_2K_ALS_20261201_ALS_SMPTE_OV",
                                      against: ExportNameFacts(subtitleLanguage: "FR"))
        XCTAssertEqual(check?.fields, [])
        XCTAssertEqual(check?.notices.map(\.kind), [.unread])
        XCTAssertEqual(check?.corrected, "AQuietSea_FTR_F-185_EN-QQQ_BE_51_2K_ALS_20261201_ALS_SMPTE_OV")
    }

    // MARK: 3 — a stored default is not a fact

    /// `FTR-2` over a stored version of 1 — what every CPL has until somebody
    /// says otherwise — is not refused: the name wins, and the CPL is written
    /// with the name's version. InterOp, and a SMPTE CPL that says 1.
    func testAVersionInTheNameWinsOverTheStoredDefault() {
        let smpte = "AQuietSea_FTR-2_F-185_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"
        var model = importedOV(smpte, versionNumber: 1)
        XCTAssertEqual(model.store!.project.cplMetadata.versionNumber, 1)
        XCTAssertTrue(names(model).nameIssues.isEmpty)
        var xml = cplXML(names(model).build(mediaMode: .copy).requests[0])
        XCTAssertEqual(element("ContentTitleText", in: xml), smpte)
        XCTAssertEqual(element("meta:VersionNumber", in: xml), "2")

        let interop = "AQuietSea_FTR-2_F-185_EN-XX_INT_51_2K_ALS_\(today)_ALS_IOP_OV"
        model = importedOV(interop, releaseTerritory: nil, standard: .interop)
        XCTAssertEqual(model.store!.project.cplMetadata.versionNumber, 2,
                       "a CPL that states no version is imported with its name's")
        XCTAssertTrue(names(model, standard: .interop).nameIssues.isEmpty)
        xml = cplXML(names(model, standard: .interop).build(mediaMode: .copy).requests[0])
        XCTAssertEqual(element("ContentTitleText", in: xml), interop)

        // A project typed in an older build: title `FTR-2`, stored 1.
        model = typedProject([smpte])
        XCTAssertTrue(names(model).nameIssues.isEmpty)
        XCTAssertEqual(element("meta:VersionNumber",
                               in: cplXML(names(model).build(mediaMode: .copy).requests[0])), "2")
    }

    /// A stored version somebody set (it is not 1) against a name that says
    /// otherwise, or says nothing — an SMPTE package from another tool named
    /// `FTR` with VersionNumber 2: metadata, so a notice. The name is
    /// written as it is and so is the stored version; the correction
    /// offered writes the stored version in the name.
    func testAVersionSomebodySetIsANoticeAndBothAreWrittenAsTheyAre() {
        let plain = "AQuietSea_FTR_F-185_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"
        var model = importedOV(plain, versionNumber: 2)
        var issue = names(model).nameIssues[0]
        XCTAssertEqual(issue.fields, [])
        XCTAssertFalse(issue.blocks)
        XCTAssertEqual(issue.notices.map(\.field), [.version])
        XCTAssertEqual(issue.notices[0].said, "1")
        XCTAssertEqual(issue.notices[0].stored, "2")
        XCTAssertEqual(issue.notices[0].offer, "FTR-2")
        XCTAssertEqual(issue.proposed(datedToday: false, applying: [.version]),
                       "AQuietSea_FTR-2_F-185_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV")
        var xml = cplXML(names(model).build(mediaMode: .copy).requests[0])
        XCTAssertEqual(element("ContentTitleText", in: xml), plain)
        XCTAssertEqual(element("meta:VersionNumber", in: xml), "2")

        let stated = "AQuietSea_FTR-2-3D_F-185_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"
        model = importedOV(stated, versionNumber: 3)
        issue = names(model).nameIssues[0]
        XCTAssertEqual(issue.fields, [])
        XCTAssertEqual(issue.proposed(datedToday: false, applying: [.version]),
                       "AQuietSea_FTR-3-3D_F-185_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV")
        xml = cplXML(names(model).build(mediaMode: .copy).requests[0])
        XCTAssertEqual(element("ContentTitleText", in: xml), stated)
        XCTAssertEqual(element("meta:VersionNumber", in: xml), "3", "the Metadata tab's, not silently the name's")
    }

    /// A title that states no version leaves the stored one alone: retyped
    /// without `-3`, it reset VersionNumber 3 to 1 and nothing said so.
    func testATitleWithNoVersionLeavesTheStoredVersion() {
        let model = importedOV("AQuietSea_FTR-3_F-185_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV", versionNumber: 3)
        let id = model.store!.project.compositions[0].uuid
        let editor = ReelEditorModel(initial: model.document!.dcpCompositions, document: model.document!)
        editor.setTitle("AQuietSea_FTR_F-185_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV", ofComposition: id)
        XCTAssertEqual(model.store!.project.cplMetadata(for: id).versionNumber, 3)
        XCTAssertEqual(names(model).nameIssues.map(\.notices).first?.map(\.field), [.version])
        editor.setTitle("AQuietSea_FTR-4_F-185_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV", ofComposition: id)
        XCTAssertEqual(model.store!.project.cplMetadata(for: id).versionNumber, 4, "a version typed is stored")
        var metadata = DCPCPLMetadata()
        metadata.versionNumber = 3
        XCTAssertEqual(AlphaDCPModel.metadata(metadata, statedBy: "A Quiet Sea festival copy",
                                              startsOwnEntry: false).versionNumber, 3)
    }

    /// An older project with a typed `_TLR_` and the default kind "feature":
    /// `main` wrote the name with TLR and ContentKind trailer, and so does
    /// this — the content kind is the name's, never a refusal.
    func testAContentTypeInTheNameDecidesTheKindAsOnMain() {
        let trailer = "AQuietSea_TLR_F-185_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"
        let model = typedProject([trailer])
        XCTAssertEqual(model.store!.project.cplMetadata.contentKind, "feature")
        XCTAssertTrue(names(model).nameIssues.isEmpty)
        let request = names(model).build(mediaMode: .copy).requests[0]
        XCTAssertEqual(request.packageName, trailer)
        let xml = cplXML(request)
        XCTAssertEqual(element("ContentTitleText", in: xml), trailer)
        XCTAssertEqual(element("ContentKind", in: xml), "trailer")
        // A teaser a lab's tool stored as "trailer" is not held against `TSR`.
        let teaser = "AQuietSea_TSR_F-185_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"
        let imported = importedOV(teaser)
        imported.store!.updateCPLMetadata(for: imported.store!.project.compositions[0].uuid) {
            $0.contentKind = "trailer"
        }
        XCTAssertTrue(names(imported).nameIssues.isEmpty)
    }

    // MARK: 4 — Update Names writes what is refused, and what was ticked

    /// Correcting CPL 1 never touches CPL 2, which is only dated another day.
    func testUpdateNamesLeavesANameThatIsOnlyDatedAnotherDay() {
        let second = "AQuietSea_TLR_F-185_EN-XX_INT_51_2K_ALS_20261130_ALS_SMPTE_OV"
        let model = typedProject([ovName, second])
        let first = model.store!.project.compositions[0].uuid
        let other = model.store!.project.compositions[1].uuid
        let issues = names(model, standard: .interop).nameIssues
        XCTAssertEqual(issues.map(\.blocks), [true, true])
        // Only CPL 1 contradicts in a SMPTE export of an OV made a VF.
        model.document!.dcpCompositions[0].language = "FR"
        let listed = names(model).nameIssues
        XCTAssertEqual(listed.map(\.blocks), [true, false])
        var written = ExportWindowRequests.namesToWrite(listed)
        XCTAssertEqual(written.titles, [first: "AQuietSea_FTR_F-185_EN-FR_INT_51_2K_ALS_20261201_ALS_SMPTE_OV"])
        // Ticked, CPL 2 is dated today — and nothing else in it moves.
        written = ExportWindowRequests.namesToWrite(listed, datedToday: [.composition(other)])
        XCTAssertEqual(written.titles[other], "AQuietSea_TLR_F-185_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV")
        // A correction typed over the proposed one is what is written.
        written = ExportWindowRequests.namesToWrite(listed, edits: [.composition(first): " Typed  "])
        XCTAssertEqual(written.titles, [first: "Typed"])

        model.useNames(ExportWindowRequests.namesToWrite(listed).titles)
        XCTAssertEqual(model.store!.project.compositions[1].title, second)
        let request = names(model).build(mediaMode: .copy).requests[0]
        XCTAssertEqual(element("ContentTitleText", in: cplXML(request, 1)), second)
    }

    /// A correction typed with a contradiction in it is refused again.
    func testATypedCorrectionIsCheckedAgain() {
        let model = importedOV()
        let id = model.store!.project.compositions[0].uuid
        model.document!.dcpCompositions[0].language = "FR"
        model.useNames([id: "AQuietSea_FTR_F-185_EN-DE_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"])
        XCTAssertEqual(names(model).nameIssues.map(\.fields), [[.subtitleLanguage]])
    }

    // MARK: Track-based, per-track VF, the "XX" CPL

    func testATrackNameTypedOverContradictsItsTrack() {
        let model = importedOV()
        let fr = track("fr")
        let typed = "AQuietSea_FTR_F-185_EN-DE_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"
        let issues = names(model, tracks: [fr], selected: [0], overrides: [fr.id: typed]).nameIssues
        XCTAssertEqual(issues.map(\.target), [.track(fr.id)])
        XCTAssertEqual(issues[0].fields, [.subtitleLanguage])
        let corrected = "AQuietSea_FTR_F-185_EN-FR_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"
        XCTAssertEqual(issues[0].corrected, corrected)
        XCTAssertEqual(ExportWindowRequests.namesToWrite(issues).overrides, [fr.id: corrected])
        // What Update Names does for a track: the correction over the name.
        let fixed = names(model, tracks: [fr], selected: [0], overrides: [fr.id: corrected])
        XCTAssertTrue(fixed.nameIssues.isEmpty)
        let request = fixed.build(mediaMode: .copy).requests[0]
        XCTAssertEqual(request.packageName, corrected)
        XCTAssertEqual(element("ContentTitleText", in: cplXML(request)), corrected)
    }

    /// The names the helper makes for an imported `_INT_` package are not
    /// held against the `001` its CPL stores.
    func testTrackNamesOfAnImportedInternationalPackageAreNotRefused() {
        let model = importedOV()
        let fr = track("fr"), de = track("de")
        let built = names(model, tracks: [fr, de], selected: [0, 1], subtitleFree: true)
        XCTAssertTrue(built.nameIssues.isEmpty)
        XCTAssertEqual(built.plannedCPLNames, [
            "AQuietSea_FTR_F-185_EN-FR_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV",
            "AQuietSea_FTR_F-185_EN-DE_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV",
            "AQuietSea_FTR_F-185_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV",
        ])
    }

    func testPerTrackVFChecksEachTracksName() {
        let model = importedOV()
        let fr = track("fr"), de = track("de")
        let typed = "AQuietSea_FTR_F-185_EN-DE_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"
        let built = names(model, packageType: "VF", tracks: [fr, de], selected: [0, 1],
                          overrides: [de.id: typed], perTrackVF: true)
        XCTAssertTrue(built.perTrackVF)
        XCTAssertEqual(built.nameIssues.map(\.target), [.track(de.id)])
        XCTAssertEqual(built.nameIssues[0].fields, [.packageType])
        let corrected = built.nameIssues[0].corrected
        XCTAssertEqual(corrected, "AQuietSea_FTR_F-185_EN-DE_INT_51_2K_ALS_\(today)_ALS_SMPTE_VF")
        let fixed = names(model, packageType: "VF", tracks: [fr, de], selected: [0, 1],
                          overrides: [de.id: corrected], perTrackVF: true)
        XCTAssertTrue(fixed.nameIssues.isEmpty)
        let requests = fixed.build(mediaMode: .copy).requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(element("ContentTitleText", in: cplXML(requests[1])), corrected)
    }

    /// The subtitle-free CPL's name typed with a subtitle language: no track
    /// proves nothing here either, so it is said and written as typed.
    func testTheSubtitleFreeCPLsNameIsSaidNotRefused() {
        let model = importedOV("AQuietSea_FTR_F-185_EN-FR_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV")
        model.document!.dcpCompositions[0].language = "FR"
        let typed = "AQuietSea_FTR_F-185_EN-FR_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"
        let key = ExportWindowRequests.subtitleFreeKey
        let built = names(model, overrides: [key: typed], subtitleFree: true)
        let issues = built.nameIssues
        XCTAssertEqual(issues.map(\.target), [.subtitleFree])
        XCTAssertEqual(issues[0].fields, [])
        XCTAssertFalse(issues[0].blocks)
        XCTAssertEqual(issues[0].notices.map(\.kind), [.noSubtitleTrack])
        XCTAssertEqual(issues[0].notices.map(\.offer), ["EN-fr"])
        let request = built.build(mediaMode: .copy).requests[0]
        XCTAssertEqual(request.versions.map(\.cplName).last, typed)
        XCTAssertEqual(element("ContentTitleText", in: cplXML(request, 1)), typed)
        // Ticked, the override is the burned-in form.
        XCTAssertEqual(ExportWindowRequests.namesToWrite(issues, applying: [.subtitleFree: [.subtitleLanguage]]).overrides,
                       [key: "AQuietSea_FTR_F-185_EN-fr_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"])
    }

    /// A caption suffix is one name's: the subtitle-free CPL and the CPLs
    /// made for other tracks of a captioned package do not inherit it.
    func testACaptionSuffixIsNotCarriedIntoNamesMadeForOtherLanguages() {
        let model = importedOV("AQuietSea_FTR_F-185_EN-EN-OCAP_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV",
                               subtitle: "en")
        let fr = track("fr")
        let built = names(model, tracks: [fr], selected: [0], subtitleFree: true)
        XCTAssertEqual(built.plannedCPLNames, [
            "AQuietSea_FTR_F-185_EN-FR_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV",
            "AQuietSea_FTR_F-185_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV",
        ])
    }

    // MARK: The title and the stored values

    func testATypedTitleSetsTheStoredKindVersionAndTerritoryInOneStep() {
        let model = importedOV()
        let document = model.document!
        let id = model.store!.project.compositions[0].uuid
        model.store!.updateCPLMetadata(for: id) { $0.versionNumber = 2 }
        let editor = ReelEditorModel(initial: document.dcpCompositions, document: document)
        editor.setTitle("AQuietSea_TLR-3_F-185_EN-XX_DE_51_2K_ALS_\(today)_ALS_SMPTE_OV",
                        ofComposition: id)
        var stored = model.store!.project.cplMetadata(for: id)
        XCTAssertEqual(stored.versionNumber, 3)
        XCTAssertEqual(stored.contentKind, "trailer")
        XCTAssertEqual(stored.releaseTerritory, "DE")
        XCTAssertTrue(names(model).nameIssues.isEmpty)
        let xml = cplXML(names(model).build(mediaMode: .copy).requests[0])
        XCTAssertEqual(element("ContentKind", in: xml), "trailer")
        XCTAssertEqual(element("meta:VersionNumber", in: xml), "3")
        XCTAssertEqual(element("meta:ReleaseTerritory", in: xml), "DE")

        // The Metadata pane then says version 4: the title is not rewritten
        // and the export is not refused — it is said.
        model.store!.updateCPLMetadata(for: id) { $0.versionNumber = 4 }
        let issue = names(model).nameIssues[0]
        XCTAssertEqual(issue.fields, [])
        XCTAssertEqual(issue.notices.map(\.field), [.version])
        XCTAssertEqual(issue.proposed(datedToday: false, applying: [.version]),
                       "AQuietSea_TLR-4_F-185_EN-XX_DE_51_2K_ALS_\(today)_ALS_SMPTE_OV")

        model.store!.updateCPLMetadata(for: id) { $0.versionNumber = 3 }
        model.undo()
        stored = model.store!.project.cplMetadata(for: id)
        XCTAssertEqual(model.store!.project.compositions[0].title, ovName)
        XCTAssertEqual(stored.versionNumber, 2, "the title and what it states: one undo step")
        XCTAssertEqual(stored.contentKind, "feature")
    }

    /// 6: what a title stores is what it certainly states. A caption suffix
    /// or a second subtitle language is not a territory, the naming helper's
    /// territory is not the name's, and a territory already stored in the
    /// CPL's spelling is left as it is.
    func testATitleNeverStoresAMisreadTerritory() {
        func stored(_ title: String, over territory: String?) -> String? {
            var metadata = DCPCPLMetadata()
            metadata.releaseTerritory = territory
            return AlphaDCPModel.metadata(metadata, statedBy: title, startsOwnEntry: false).releaseTerritory
        }
        let tail = "51_2K_ALS_20261201_ALS_SMPTE_OV"
        XCTAssertEqual(stored("AQuietSea_FTR_F-185_FR-FR-OCAP_BE_\(tail)", over: nil), "BE")
        XCTAssertEqual(stored("AQuietSea_FTR_F-185_EN-FR-NL_BE_\(tail)", over: "FR"), "BE")
        XCTAssertEqual(stored("AQuietSea_FTR_F-185_FR-FR-OCAP_\(tail)", over: "BE"), "BE",
                       "no territory in the name: nothing is stored")
        XCTAssertEqual(stored("AQuietSea_FTR_F-185_EN-FR-NL_\(tail)", over: nil), nil)
        XCTAssertEqual(stored("AQuietSea_FTR_F-185_EN-XX_INT_\(tail)", over: "001"), "001")
        XCTAssertEqual(stored("AQuietSea_FTR_F-185_EN-XX_UK_\(tail)", over: "GB"), "GB")
        XCTAssertEqual(stored("AQuietSea_FTR_F-185_EN-XX_INT_\(tail)", over: nil), "001",
                       "a new territory is stored as the CPL writes it")
        XCTAssertEqual(stored("AQuietSea_FTR_F-185_EN-XX_UK_\(tail)", over: "BE"), "GB")
        XCTAssertEqual(stored("AQuietSea_FTR_F-185_EN-XX_ZZ_\(tail)", over: "BE"), "BE",
                       "not a territory code")
        XCTAssertEqual(stored("A Quiet Sea festival copy", over: "BE"), "BE")
    }

    func testAPastedNewlineIsFlattenedAtCommit() {
        let model = importedOV()
        let id = model.store!.project.compositions[0].uuid
        let editor = ReelEditorModel(initial: model.document!.dcpCompositions, document: model.document!)
        editor.setTitle("A Quiet Sea\nfestival\tcopy", ofComposition: id)
        XCTAssertEqual(model.store!.project.compositions[0].title, "A Quiet Sea festival copy")
        model.useNames([id: "A Quiet Sea\r\nreel"])
        XCTAssertEqual(model.store!.project.compositions[0].title, "A Quiet Sea  reel")
    }

    /// The folder is the cleaned name, the CPL keeps its title, and the
    /// Package row says what is written.
    func testAFolderIsNeverTheRawTitle() {
        let model = importedOV("Film 16/9: what?")
        let request = names(model).build(mediaMode: .copy).requests[0]
        XCTAssertEqual(request.packageName, "Film 16-9- what-")
        XCTAssertEqual(element("ContentTitleText", in: cplXML(request)), "Film 16/9: what?")
        XCTAssertEqual(model.packageName?.name, "Film 16-9- what-")
    }

    /// With no reel-editor subtitle (a re-export of an imported package), the
    /// window lists the titles written, not the helper's name.
    func testTheWindowListsWrittenNamesWithoutReelEditorSubtitles() throws {
        let model = try importedPackage()
        let built = names(model)
        XCTAssertFalse(ExportWindowRequests.hasReelEditorSubtitles(in: model.store!.project))
        XCTAssertTrue(built.compositionDriven)
        XCTAssertEqual(built.plannedCPLNames, model.store!.project.compositions.map(\.title))
        XCTAssertEqual(built.build(mediaMode: .copy).requests[0].versions.map(\.cplName),
                       built.plannedCPLNames)
    }

    // MARK: The aspect of a CPL with a picture is its own

    func testAFreeTextCPLWithAFlatPictureIsNotGivenTheFirstCPLsScope() {
        let model = newProject()
        let scope = "AQuietSea_FTR_S-239_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"
        model.document!.dcpCompositions = [
            DCPComposition(standard: .smpte, title: scope, reels: [pictureReel("2048 858")]),
            DCPComposition(standard: .smpte, title: "A Quiet Sea flat", reels: [pictureReel("1998 1080")]),
            DCPComposition(standard: .smpte, title: "A Quiet Sea no picture"),
        ]
        let versions = names(model).build(mediaMode: .copy).requests[0].versions
        XCTAssertEqual(model.naming.aspectRatio, "S-239")
        XCTAssertEqual(versions[1].metadata?.activePictureWidth, 1998)
        XCTAssertEqual(versions[1].metadata?.activePictureHeight, 1080)
        // No picture at all: the helper's aspect, or no metadata asset.
        XCTAssertNotNil(versions[2].metadata?.activePictureWidth)
    }

    // MARK: No subtitle track is not "no subtitles"

    /// An imported package named `EN-FR` whose CPL has no subtitle track —
    /// the subtitles are burned into the picture, or were taken off its
    /// reels: the app cannot tell which. It exports and updates without a
    /// refusal, under the name it has (`main` wrote `EN-FR` too), and it is
    /// never offered `EN-XX`: the correction offered is `EN-fr`.
    func testAnImportedBurnedInPackageExportsAndUpdatesUnderItsName() {
        for field in ["EN-FR", "EN-FR-NL"] {
            for (standard, tag) in [(DCPStandard.smpte, "SMPTE"), (.interop, "IOP")] {
                for type in ["OV", "VF"] {
                    let title = "AQuietSea_FTR_F-185_\(field)_INT_51_2K_ALS_\(today)_ALS_\(tag)_\(type)"
                    let model = importedOV(title, releaseTerritory: standard == .smpte ? "001" : nil,
                                           standard: standard)
                    let composition = model.store!.project.compositions[0]
                    XCTAssertNil(composition.language)
                    XCTAssertEqual(composition.titleLanguage, "FR", "as the import leaves it")
                    let built = names(model, packageType: type, standard: standard)
                    let issues = built.nameIssues
                    XCTAssertFalse(issues.contains(where: \.blocks), title)
                    XCTAssertEqual(issues.map(\.fields), [[]], title)
                    XCTAssertEqual(issues.first?.corrected, title)
                    XCTAssertEqual(issues.first?.notices.map(\.kind), [.noSubtitleTrack])
                    XCTAssertEqual(issues.first?.notices.first?.offer?.uppercased(), field)
                    XCTAssertFalse(issues.first?.notices.first?.offer?.contains("XX") ?? true)
                    XCTAssertTrue(ExportWindowRequests.namesToWrite(issues).titles.isEmpty)
                    let request = built.build(mediaMode: .copy).requests[0]
                    XCTAssertEqual(request.packageName, title)
                    XCTAssertEqual(element("ContentTitleText", in: cplXML(request)), title)
                    XCTAssertEqual(model.packageUpdateNameIssues, [], title)
                }
            }
        }
        // A subtitle track that exists is a fact: another language is refused.
        let vf = "AQuietSea_FTR_F-185_EN-FR_INT_51_2K_ALS_\(today)_ALS_SMPTE_VF"
        XCTAssertTrue(names(importedOV(vf, subtitle: "fr-BE"), packageType: "VF").nameIssues.isEmpty)
        let issue = names(importedOV(vf, subtitle: "nl"), packageType: "VF").nameIssues[0]
        XCTAssertEqual(issue.fields, [.subtitleLanguage])
        XCTAssertEqual(issue.corrected, "AQuietSea_FTR_F-185_EN-NL_INT_51_2K_ALS_\(today)_ALS_SMPTE_VF")
    }

    // MARK: Names that are right are not refused

    /// A refusal blocks a delivery, so every name here — each right for the
    /// facts beside it — must pass without one.
    func testNamesThatAreRightAreNotRefused() {
        func name(type: String = "FTR", aspect: String = "F-185", language: String = "EN-XX",
                  territory: String = "INT", sound: String = "51", resolution: String = "2K",
                  standard: String = "SMPTE", package: String = "OV") -> String {
            "AQuietSea_\(type)_\(aspect)_\(language)_\(territory)_\(sound)_\(resolution)_ALS_\(today)_ALS_\(standard)_\(package)"
        }
        let cases: [(String, ExportNameFacts)] = [
            (name(), ExportNameFacts(audioChannels: 6)),
            (name(), ExportNameFacts(audioChannels: 8)),
            (name(), ExportNameFacts(audioChannels: 16)),
            (name(sound: "71"), ExportNameFacts(audioChannels: 8)),
            (name(sound: "71"), ExportNameFacts(audioChannels: 16)),
            (name(sound: "51-HI-VI"), ExportNameFacts(audioChannels: 6)),
            (name(sound: "51-HI-VI"), ExportNameFacts(audioChannels: 8)),
            (name(sound: "71-ATMOS"), ExportNameFacts(audioChannels: 16)),
            (name(sound: "20"), ExportNameFacts(audioChannels: 6)),
            (name(sound: "MOS"), ExportNameFacts(audioChannels: 2)),
            (name(aspect: "F-239"), ExportNameFacts(aspectLetter: "F")),
            (name(aspect: "S-239"), ExportNameFacts(aspectLetter: "S")),
            (name(aspect: "C-190"), ExportNameFacts(aspectLetter: "C")),
            (name(aspect: "F", resolution: "4K"), ExportNameFacts(aspectLetter: "F")),
            (name(type: "FTR-24"), ExportNameFacts(frameRate: 24)),
            (name(type: "FTR-25"), ExportNameFacts(frameRate: 25)),
            (name(type: "FTR-3D-48"), ExportNameFacts(frameRate: 48)),
            (name(), ExportNameFacts(frameRate: 25)),           // the name states no rate
            (name(type: "FTR-1"), ExportNameFacts(versionNumber: nil)),
            (name(type: "FTR-2"), ExportNameFacts(versionNumber: 2)),
            (name(), ExportNameFacts(subtitleLanguage: "XX")),
            (name(language: "EN-fr"), ExportNameFacts(subtitleLanguage: "XX")),      // burned in
            (name(language: "EN-fr"), ExportNameFacts(subtitleLanguage: "FR")),
            (name(language: "FR-FR-OCAP", territory: "BE"), ExportNameFacts(subtitleLanguage: "FR", territory: "BE")),
            (name(language: "EN-EN-CCAP", territory: "US-PG"), ExportNameFacts(subtitleLanguage: "EN", territory: "US")),
            (name(language: "FR-FR-OCAP", territory: "BE"), ExportNameFacts(subtitleLanguage: "XX")),  // in the picture
            (name(language: "EN-EN-CCAP"), ExportNameFacts(subtitleLanguage: "XX")),                  // a caption track
            (name(language: "EN-FR-NL", territory: "BE"), ExportNameFacts(subtitleLanguage: "FR", territory: "BE")),
            (name(language: "EN-FR-NL", territory: "BE"), ExportNameFacts(subtitleLanguage: "NL", territory: "BE")),
            (name(language: "EN-FR+NL", territory: "BE"), ExportNameFacts(subtitleLanguage: "NL", territory: "BE")),
            (name(language: "FR-NL", territory: "BE"), ExportNameFacts(subtitleLanguage: "NL")),
            (name(), ExportNameFacts(territory: "001")),
            (name(), ExportNameFacts(territory: "INT")),
            (name(territory: "UK"), ExportNameFacts(territory: "GB")),
            (name(territory: "UK-15"), ExportNameFacts(territory: "gb")),
            (name(territory: "BE"), ExportNameFacts(territory: nil)),
            (name(standard: "IOP"), ExportNameFacts(standard: .interop)),
            (name(package: "VF-2"), ExportNameFacts(packageType: "VF")),
            (name(type: "FTR-2", standard: "IOP"), ExportNameFacts(standard: .interop, versionNumber: nil)),
        ]
        for (title, facts) in cases {
            XCTAssertNil(ExportNameCheck.check(title, against: facts), title)
        }
        // Every content type, whatever kind the CPL stores: the name decides.
        for type in ["FTR", "TLR", "TSR", "SHR", "ADV", "PSA", "POL", "XSN", "EPS", "TST", "RTG", "PRO"] {
            let model = importedOV(name(type: type))
            XCTAssertTrue(names(model).nameIssues.isEmpty, type)
        }
        XCTAssertNil(ExportNameCheck.check("A Quiet Sea festival copy",
                                           against: ExportNameFacts(subtitleLanguage: "FR", packageType: "VF")))
    }

    // MARK: 7 — the copy of a CPL

    func testADuplicatedISDCFNameIsNotCalledACopy() {
        XCTAssertEqual(AlphaDCPModel.duplicateTitle(of: ovName, among: [ovName]), "CPL 2")
        XCTAssertEqual(AlphaDCPModel.duplicateTitle(of: ovName, among: [ovName, "CPL 2"]), "CPL 3")
        XCTAssertEqual(AlphaDCPModel.duplicateTitle(of: "A Quiet Sea", among: ["A Quiet Sea"]),
                       "A Quiet Sea copy")

        let model = importedOV()
        model.document!.dcpCompositions[0].language = "FR"
        model.duplicateComposition(model.store!.project.compositions[0].uuid)
        let copy = model.store!.project.compositions[1]
        XCTAssertEqual(copy.title, "CPL 2")
        // The copied CPL's own tokens, the copy's language, today.
        XCTAssertEqual(model.proposedName(for: copy),
                       "AQuietSea_FTR_F-185_EN-FR_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV")
    }

    /// The copy of the second CPL — a scope trailer in 7.1 for Belgium — is
    /// proposed that CPL's name, not the helper's, which is the feature's;
    /// and it follows the copy's own language, as `main` named CPLs.
    func testTheCopyOfACPLIsProposedThatCPLsOwnName() {
        let trailer = "AQuietSeaAtDaybreak_TLR-2-RedBand_S-239_EN-NL_BE-AL_71_4K_ST_20261201_FAC_SMPTE_OV"
        let model = typedProject([ovName, trailer])
        model.document!.dcpCompositions[1].language = "NL"
        model.prepareNamingForExport()
        model.duplicateComposition(model.store!.project.compositions[1].uuid)
        var copy = model.store!.project.compositions[2]
        XCTAssertEqual(copy.title, "CPL 3")
        XCTAssertEqual(model.proposedName(for: copy),
                       "AQuietSeaAtDaybreak_TLR-2-RedBand_S-239_EN-NL_BE-AL_71_4K_ST_\(today)_FAC_SMPTE_OV")
        // The window proposes the same name for it.
        var built = names(model)
        built.copiedTitles = model.copiedCPLTitles
        XCTAssertEqual(built.nameIssues.first(where: \.unnamed)?.corrected, model.proposedName(for: copy))

        model.document!.dcpCompositions[2].language = "DE"
        copy = model.store!.project.compositions[2]
        XCTAssertEqual(model.proposedName(for: copy),
                       "AQuietSeaAtDaybreak_TLR-2-RedBand_S-239_EN-DE_BE-AL_71_4K_ST_\(today)_FAC_SMPTE_OV")
        // The reel editor's own copy, which does not inherit the language.
        let editor = ReelEditorModel(initial: model.document!.dcpCompositions, document: model.document!)
        let before = Set(editor.compositions.map(\.uuid))
        editor.addCPL(at: 1)
        let added = editor.compositions.first { !before.contains($0.uuid) }!
        XCTAssertTrue(DCPPackageName.isUnnamedCPLTitle(added.title), added.title)
        XCTAssertEqual(model.proposedName(for: added),
                       "AQuietSeaAtDaybreak_TLR-2-RedBand_S-239_EN-NL_BE-AL_71_4K_ST_\(today)_FAC_SMPTE_OV",
                       "no subtitle track is not “no subtitles”: the field is the source's")
        // A new CPL, copied from nothing, is proposed the helper's name.
        let fresh = DCPComposition(standard: .smpte, title: "CPL 4")
        XCTAssertTrue(model.proposedName(for: fresh).hasPrefix("AQuietSea_FTR_F-185_"))
    }

    // MARK: Update DCP

    private func importedPackage() throws -> AlphaDCPModel {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExportNameCheckTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        func subtitles(_ language: String) -> DCPPackageWriter.ReelSubtitles {
            var track = track(language)
            track.subtitles = [Subtitle(startTime: Timecode.fromSeconds(1, frameRate: .fps24),
                                        endTime: Timecode.fromSeconds(3, frameRate: .fps24),
                                        textBlocks: [TextBlock(plainText: "Bonjour")])]
            return DCPPackageWriter.ReelSubtitles(track: track)
        }
        var feature = DCPPackageWriter.SubtitleVersion(
            cplName: "AQuietSea_FTR_F-185_FR-FR_FR_51_2K_ALS_20261201_ALS_IOP_OV", reels: [subtitles("fr")])
        feature.contentKind = "feature"
        var trailer = DCPPackageWriter.SubtitleVersion(
            cplName: "AQuietSea_TLR_S-239_FR-NL_BE_71_2K_ALS_20261201_ALS_IOP_OV", reels: [subtitles("nl")])
        trailer.contentKind = "trailer"
        let request = DCPPackageWriter.Request(packageName: "AQuietSea_IOP_OV", contentKind: "feature",
                                               versions: [feature, trailer], frameRate: .fps24)
        let url = try DCPPackageWriter.write(request, into: directory).packageURL
        let model = AlphaDCPModel()
        XCTAssertTrue(model.importDCP(at: url))
        return model
    }

    func testUpdateDCPIsUnderTheSameCheck() throws {
        let model = try importedPackage()
        // As imported: nothing contradicts, and another day's date is no
        // refusal here either.
        XCTAssertEqual(model.packageUpdateNameIssues, [])
        let trailer = model.store!.project.compositions[1]
        // Metadata against the name is not Update DCP's to refuse…
        model.store!.updateCPLMetadata(for: trailer.uuid) {
            $0.contentKind = "feature"
            $0.versionNumber = 3
            $0.releaseTerritory = "FR"
        }
        XCTAssertEqual(model.packageUpdateNameIssues, [])
        // …a title that names another language than its subtitle track is.
        _ = model.store!.setCompositionTitle(wrongTrailer, of: trailer.uuid)
        let issues = model.packageUpdateNameIssues
        XCTAssertEqual(issues.map(\.target), [.composition(trailer.uuid)])
        XCTAssertEqual(issues[0].fields, [.subtitleLanguage])
        // The disputed token only: a CPL corrected in place keeps its date.
        XCTAssertEqual(issues[0].corrected, trailerName)

        model.useNames([trailer.uuid: trailerName])
        XCTAssertEqual(model.packageUpdateNameIssues, [])
        let updates = try model.compositionCPLUpdates(project: model.store!.project)
        XCTAssertEqual(element("ContentTitleText", in: String(decoding: updates[1].xml, as: UTF8.self)),
                       trailerName)
    }

    private let trailerName = "AQuietSea_TLR_S-239_FR-NL_BE_71_2K_ALS_20261201_ALS_IOP_OV"
    /// The trailer, titled with a language its Dutch subtitle track is not.
    private let wrongTrailer = "AQuietSea_TLR_S-239_FR-DE_BE_71_2K_ALS_20261201_ALS_IOP_OV"

    /// The correction is asked for first and the update confirmed after: an
    /// update cancelled at the confirmation has renamed nothing.
    func testAnUpdateCancelledAtTheConfirmationRenamesNothing() throws {
        let model = try importedPackage()
        let trailer = model.store!.project.compositions[1]
        _ = model.store!.setCompositionTitle(wrongTrailer, of: trailer.uuid)
        let before = model.store!.project.compositions.map(\.title)
        // (The eligibility rule wants a picture in the package; this one is
        // subtitles only, so the update is entered past it.)
        let package = URL(fileURLWithPath: model.store!.project.sourcePackagePath!)
        var asked: [[ExportWindowRequests.NameIssue]] = []
        var confirmation = ""
        model.packageUpdatePrompts = PackageUpdatePrompts(
            names: { issues in
                asked.append(issues)
                return [trailer.uuid: issues[0].corrected]
            },
            confirm: { _, text in
                confirmation = text
                return false
            })
        model.updatePackage(at: package)
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(model.store!.project.compositions.map(\.title), before)
        // The confirmation said what it was about to rename…
        XCTAssertTrue(confirmation.contains(wrongTrailer + "\n→ " + trailerName), confirmation)
        // …and that the folder keeps a name the main window does not show:
        // no name was typed there, and it is said all the same.
        XCTAssertNil(model.store!.project.naming.manualOverride)
        XCTAssertNotEqual(model.packageName?.name, "AQuietSea_IOP_OV")
        XCTAssertTrue(confirmation.contains("“AQuietSea_IOP_OV”"), confirmation)

        // Cancelled at the names: not even asked to confirm.
        confirmation = ""
        model.packageUpdatePrompts.names = { _ in nil }
        model.updatePackage(at: package)
        XCTAssertEqual(confirmation, "")
        XCTAssertEqual(model.store!.project.compositions.map(\.title), before)
    }

    /// The correction can be typed over, what is typed is read again, and a
    /// confirmed update writes it — in the project and in the package.
    func testATypedUpdateCorrectionIsCheckedAgainThenWritten() throws {
        let model = try importedPackage()
        let trailer = model.store!.project.compositions[1]
        let feature = model.store!.project.compositions[0].title
        _ = model.store!.setCompositionTitle(wrongTrailer, of: trailer.uuid)
        let package = URL(fileURLWithPath: model.store!.project.sourcePackagePath!)
        let stillWrong = "AQuietSea_TLR_S-239_FR-IT_BE_71_2K_ALS_20261201_ALS_IOP_OV"
        let typed = "AQuietSea_TLR-4_S-239_FR-NL_BE_71_2K_ALS_20261201_ALS_IOP_OV"
        var asked: [[ExportWindowRequests.NameIssue]] = []
        model.packageUpdatePrompts = PackageUpdatePrompts(
            names: { issues in
                asked.append(issues)
                return [trailer.uuid: asked.count == 1 ? stillWrong : typed]
            },
            confirm: { _, _ in true })
        model.updatePackage(at: package)
        XCTAssertEqual(asked.count, 2)
        guard asked.count == 2 else { return }
        XCTAssertEqual(asked[1].map(\.current), [stillWrong])
        XCTAssertEqual(asked[1].map(\.fields), [[.subtitleLanguage]])
        // A version typed in the name is the name's: it is stored with it.
        XCTAssertEqual(model.store!.project.compositions.map(\.title), [feature, typed])
        XCTAssertEqual(model.store!.project.cplMetadata(for: trailer.uuid).versionNumber, 4)
        let written = try FileManager.default.contentsOfDirectory(atPath: package.path)
            .filter { $0.lowercased().hasSuffix(".xml") }
            .compactMap { try? String(contentsOf: package.appendingPathComponent($0), encoding: .utf8) }
            .compactMap { element("ContentTitleText", in: $0) }
        XCTAssertEqual(Set(written), [feature, typed])
    }

    /// The project is renamed only once the package holds the names: an
    /// update that fails to write leaves every title as it was, with nothing
    /// to undo.
    func testAnUpdateThatFailsToWriteRenamesNothing() throws {
        let model = try importedPackage()
        let trailer = model.store!.project.compositions[1]
        _ = model.store!.setCompositionTitle(wrongTrailer, of: trailer.uuid)
        let before = model.store!.project
        let package = URL(fileURLWithPath: model.store!.project.sourcePackagePath!)
        model.packageUpdatePrompts = PackageUpdatePrompts(
            names: { issues in [trailer.uuid: issues[0].corrected] },
            confirm: { _, _ in
                // The package goes away between the confirmation and the write.
                try? FileManager.default.removeItem(at: package)
                return true
            })
        model.updatePackage(at: package)
        XCTAssertFalse(FileManager.default.fileExists(atPath: package.path))
        XCTAssertEqual(model.store!.project.compositions.map(\.title), before.compositions.map(\.title))
        XCTAssertEqual(model.store!.project.cplMetadata(for: trailer.uuid), before.cplMetadata(for: trailer.uuid))
    }

    // MARK: A stored territory is where a name starts

    /// Settings ▸ Metadata gives new projects a house territory (BE here)
    /// while the helper's own default is INT: the helper's name said INT,
    /// was held against the stored BE, and accepting a proposed name wrote
    /// 001 over it. The helper and the proposal start from what is stored,
    /// and Use changes no stored field the operator left alone.
    func testAHouseTerritoryIsWhereTheHelperAndTheProposalStart() {
        let model = newProject()
        let id = model.store!.project.compositions[0].uuid
        model.store!.updateCPLMetadata(for: id) {
            $0.releaseTerritory = "BE"
            $0.versionNumber = 3
            $0.contentKind = "trailer"
        }
        // What `createProject` and opening a project do after `reset()`.
        model.naming.reset()
        model.naming.title = "AQuietSea"
        model.naming.start(from: model.store!.project.cplMetadata)
        XCTAssertEqual(model.naming.territory, "BE")

        let proposed = model.proposedName(for: model.store!.project.compositions[0])
        XCTAssertEqual(proposed, "AQuietSea_FTR-3_F-185_EN-XX_BE_51_2K_ALS_\(today)_ALS_SMPTE_OV")

        // The helper, opened on the CPL not named yet: the stored values.
        model.openNamingHelper(for: .composition(id))
        XCTAssertEqual(model.naming.territory, "BE")
        XCTAssertEqual(model.naming.versionNumber, 3)
        let built = model.naming.builder(standard: .smpte, packageType: "OV", fallbackTitle: "").build()
        XCTAssertEqual(built, proposed)
        model.useNamingResult(built, for: model.namingRequest!)
        var stored = model.store!.project.cplMetadata(for: id)
        XCTAssertEqual(model.store!.project.compositions[0].title, proposed)
        XCTAssertEqual(stored.releaseTerritory, "BE", "not rewritten as 001, nor as anything")
        XCTAssertEqual(stored.versionNumber, 3)
        XCTAssertEqual(stored.contentKind, "trailer", "the operator did not touch the type in the helper")
        XCTAssertTrue(names(model).nameIssues.isEmpty)
        let xml = cplXML(names(model).build(mediaMode: .copy).requests[0])
        XCTAssertEqual(element("ContentTitleText", in: xml), proposed)
        XCTAssertEqual(element("meta:ReleaseTerritory", in: xml), "BE")

        // Changed in the helper, a field is stored with the name.
        model.openNamingHelper(for: .composition(id))
        model.naming.territory = "FR"
        let french = model.naming.builder(standard: .smpte, packageType: "OV", fallbackTitle: "").build()
        model.useNamingResult(french, for: model.namingRequest!)
        stored = model.store!.project.cplMetadata(for: id)
        XCTAssertEqual(stored.releaseTerritory, "FR")
        XCTAssertEqual(stored.versionNumber, 3)

        // A proposed name accepted from the Export window stores nothing new.
        let fresh = newProject()
        let other = fresh.store!.project.compositions[0].uuid
        fresh.store!.updateCPLMetadata(for: other) { $0.releaseTerritory = "BE" }
        fresh.naming.start(from: fresh.store!.project.cplMetadata)
        fresh.useProposedName(for: other)
        XCTAssertTrue(fresh.store!.project.compositions[0].title.contains("_EN-XX_BE_51_"),
                      fresh.store!.project.compositions[0].title)
        XCTAssertEqual(fresh.store!.project.cplMetadata(for: other).releaseTerritory, "BE")
        XCTAssertTrue(names(fresh).nameIssues.isEmpty)
    }

    // MARK: A correction stores only what it corrects

    /// An imported `FTR-2 … EN-XX_INT`, whose Metadata tab holds territory FR
    /// and version 3, gets a German subtitle track. Update Names corrects
    /// the language — and stored the name's version 2 and `001` over the 3
    /// and the FR, which the CPL was then written with. A correction stores
    /// what its changed tokens state, and nothing else.
    func testACorrectionStoresOnlyWhatItChanged() {
        let title = "AQuietSea_FTR-2_F_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"
        let corrected = "AQuietSea_FTR-2_F_EN-DE_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"
        func written(applying: Set<ExportNameCheck.Field> = [], typed: String? = nil,
                     expecting name: String, version: String, territory: String,
                     file: StaticString = #filePath, line: UInt = #line) {
            let model = importedOV(title, releaseTerritory: "FR", versionNumber: 3, subtitle: "de")
            let id = model.store!.project.compositions[0].uuid
            let issues = names(model).nameIssues
            XCTAssertEqual(issues.map(\.fields), [[.subtitleLanguage]], file: file, line: line)
            XCTAssertEqual(issues.first?.notices.map(\.field), [.version, .territory], file: file, line: line)
            let names = ExportWindowRequests.namesToWrite(
                issues, edits: typed.map { [.composition(id): $0] } ?? [:],
                applying: applying.isEmpty ? [:] : [.composition(id): applying])
            XCTAssertEqual(names.titles, [id: name], file: file, line: line)
            model.useNames(names.titles)
            let xml = cplXML(self.names(model).build(mediaMode: .copy).requests[0])
            XCTAssertEqual(element("ContentTitleText", in: xml), name, file: file, line: line)
            XCTAssertEqual(element("LabelText", in: xml), name, file: file, line: line)
            XCTAssertEqual(element("meta:VersionNumber", in: xml), version, file: file, line: line)
            XCTAssertEqual(element("meta:ReleaseTerritory", in: xml), territory, file: file, line: line)
            let stored = model.store!.project.cplMetadata(for: id)
            XCTAssertEqual("\(stored.versionNumber)", version, file: file, line: line)
            XCTAssertEqual(stored.releaseTerritory, territory, file: file, line: line)
            XCTAssertEqual(stored.contentKind, "feature", file: file, line: line)
        }
        // Nothing ticked: the language, and the Metadata tab as it was.
        written(expecting: corrected, version: "3", territory: "FR")
        // A notice ticked moves the name to the Metadata tab's value: its
        // own side, and the stored value is the one it already was.
        written(applying: [.version],
                expecting: "AQuietSea_FTR-3_F_EN-DE_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV",
                version: "3", territory: "FR")
        written(applying: [.territory],
                expecting: "AQuietSea_FTR-2_F_EN-DE_FR_51_2K_ALS_\(today)_ALS_SMPTE_OV",
                version: "3", territory: "FR")
        // A version typed into the correction is a statement: it is stored,
        // and the territory the operator left alone is not.
        written(typed: "AQuietSea_FTR-4_F_EN-DE_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV",
                expecting: "AQuietSea_FTR-4_F_EN-DE_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV",
                version: "4", territory: "FR")

        XCTAssertEqual(AlphaDCPModel.statedFields(changedFrom: title, to: corrected), [])
        XCTAssertEqual(AlphaDCPModel.statedFields(
            changedFrom: title, to: "AQuietSea_TLR-2_F_EN-DE_BE_51_2K_ALS_\(today)_ALS_SMPTE_OV"),
                       [.kind, .territory])
        XCTAssertEqual(AlphaDCPModel.statedFields(changedFrom: "CPL 2", to: corrected),
                       [.kind, .version, .territory], "a first name states everything it says")
        XCTAssertEqual(AlphaDCPModel.statedFields(changedFrom: title, to: "A Quiet Sea, German"), [])
    }

    /// The same door, in the reel editor's title field: the language typed
    /// over in the title is not a statement about the version or the
    /// territory, and the Metadata tab keeps both. A version typed is one.
    func testATitleRetypedStoresOnlyWhatWasTyped() {
        let title = "AQuietSea_FTR-2_F_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"
        let model = importedOV(title, releaseTerritory: "FR", versionNumber: 3, subtitle: "de")
        let document = model.document!
        let id = model.store!.project.compositions[0].uuid
        var editor = ReelEditorModel(initial: document.dcpCompositions, document: document)
        let german = "AQuietSea_FTR-2_F_EN-DE_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"
        editor.setTitle(german, ofComposition: id)
        var stored = model.store!.project.cplMetadata(for: id)
        XCTAssertEqual(model.store!.project.compositions[0].title, german)
        XCTAssertEqual(stored.versionNumber, 3)
        XCTAssertEqual(stored.releaseTerritory, "FR")
        var xml = cplXML(names(model).build(mediaMode: .copy).requests[0])
        XCTAssertEqual(element("ContentTitleText", in: xml), german)
        XCTAssertEqual(element("meta:VersionNumber", in: xml), "3")
        XCTAssertEqual(element("meta:ReleaseTerritory", in: xml), "FR")

        editor = ReelEditorModel(initial: document.dcpCompositions, document: document)
        let fourth = "AQuietSea_FTR-4_F_EN-DE_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"
        editor.setTitle(fourth, ofComposition: id)
        stored = model.store!.project.cplMetadata(for: id)
        XCTAssertEqual(stored.versionNumber, 4)
        XCTAssertEqual(stored.releaseTerritory, "FR")
        xml = cplXML(names(model).build(mediaMode: .copy).requests[0])
        XCTAssertEqual(element("ContentTitleText", in: xml), fourth)
        XCTAssertEqual(element("meta:VersionNumber", in: xml), "4")
        XCTAssertEqual(element("meta:ReleaseTerritory", in: xml), "FR")
    }

    /// A SMPTE package of one CPL, German subtitles, delivered under `title`.
    private func importedSMPTEPackage(_ title: String) throws -> (model: AlphaDCPModel, package: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExportNameCheckTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        var german = track("de")
        german.subtitles = [Subtitle(startTime: Timecode.fromSeconds(1, frameRate: .fps24),
                                     endTime: Timecode.fromSeconds(3, frameRate: .fps24),
                                     textBlocks: [TextBlock(plainText: "Guten Tag")])]
        var version = DCPPackageWriter.SubtitleVersion(
            cplName: title, reels: [DCPPackageWriter.ReelSubtitles(track: german)])
        version.contentKind = "feature"
        let request = DCPPackageWriter.Request(packageName: "AQuietSea_SMPTE_OV", contentKind: "feature",
                                               standard: .smpte, versions: [version], frameRate: .fps24)
        let url = try DCPPackageWriter.write(request, into: directory).packageURL
        let model = AlphaDCPModel()
        XCTAssertTrue(model.importDCP(at: url))
        return (model, url)
    }

    /// The CPLs a package holds on disk.
    private func cplsOnDisk(_ package: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: package.path)
            .filter { $0.lowercased().hasSuffix(".xml") }
            .compactMap { try? String(contentsOf: package.appendingPathComponent($0), encoding: .utf8) }
            .filter { $0.contains("<CompositionPlaylist") }
    }

    /// The same through Update DCP, which writes the package from the
    /// project as it will be named: the bytes on disk carry the corrected
    /// name, and the Metadata tab's territory and version.
    func testAnUpdateCorrectionStoresOnlyWhatItChanged() throws {
        let title = "AQuietSea_FTR-2_F_EN-XX_INT_51_2K_ALS_20261201_ALS_SMPTE_OV"
        let corrected = "AQuietSea_FTR-2_F_EN-DE_INT_51_2K_ALS_20261201_ALS_SMPTE_OV"
        let (model, package) = try importedSMPTEPackage(title)
        let id = model.store!.project.compositions[0].uuid
        model.store!.updateCPLMetadata(for: id) {
            $0.releaseTerritory = "FR"
            $0.versionNumber = 3
        }
        var asked: [[ExportWindowRequests.NameIssue]] = []
        model.packageUpdatePrompts = PackageUpdatePrompts(
            names: { issues in
                asked.append(issues)
                return [id: issues[0].corrected]
            },
            confirm: { _, _ in true })
        model.updatePackage(at: package)
        XCTAssertEqual(asked.map { $0.map(\.fields) }, [[[.subtitleLanguage]]])
        XCTAssertEqual(asked.first?.first?.corrected, corrected)
        XCTAssertEqual(model.store!.project.compositions[0].title, corrected)
        let stored = model.store!.project.cplMetadata(for: id)
        XCTAssertEqual(stored.releaseTerritory, "FR")
        XCTAssertEqual(stored.versionNumber, 3)
        let cpls = try cplsOnDisk(package)
        XCTAssertEqual(cpls.count, 1)
        guard let xml = cpls.first else { return }
        XCTAssertEqual(element("ContentTitleText", in: xml), corrected)
        XCTAssertEqual(element("meta:ReleaseTerritory", in: xml), "FR")
        XCTAssertEqual(element("meta:VersionNumber", in: xml), "3")
    }

    // MARK: A package exported again unchanged is never refused

    /// A delivered package named `S` on a 1998×1080 raster, or `F` on
    /// 2048×1080: named by whoever made it, and nothing was changed here.
    /// Export and Update DCP both go on under the name it has, with one
    /// notice and its one-click correction.
    func testADeliveredRasterTheNameDoesNotMatchIsNeverRefused() throws {
        let cases = [(aspect: "S", raster: "1998 1080", files: "F", offered: "F"),
                     (aspect: "F", raster: "2048 1080", files: "C", offered: "C"),
                     (aspect: "S-239", raster: "1998 1080", files: "F", offered: "F-239")]
        for (aspect, raster, files, offered) in cases {
            let title = "AQuietSea_FTR_\(aspect)_EN-DE_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"
            let ticked = "AQuietSea_FTR_\(offered)_EN-DE_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"
            let said = String(aspect.prefix(1))
            let note = "aspect: the name says \(said), the files say \(files). The name is written as it is."

            // Export.
            let model = importedOV(title, raster: raster, subtitle: "de")
            let id = model.store!.project.compositions[0].uuid
            let built = names(model)
            let issues = built.nameIssues
            XCTAssertEqual(issues.map(\.blocks), [false], title)
            XCTAssertEqual(issues.map(\.fields), [[]], title)
            XCTAssertEqual(issues.first?.notices.map(\.field), [.aspect], title)
            XCTAssertEqual(issues.first?.notices.map(\.note), [note])
            XCTAssertEqual(issues.first?.notices.map(\.offer), [offered])
            XCTAssertEqual(issues.first?.corrected, title)
            XCTAssertTrue(ExportWindowRequests.namesToWrite(issues).titles.isEmpty, title)
            let request = built.build(mediaMode: .copy).requests[0]
            XCTAssertEqual(request.packageName, title)
            XCTAssertEqual(element("ContentTitleText", in: cplXML(request)), title)
            XCTAssertEqual(ExportWindowRequests.namesToWrite(issues, applying: [.composition(id): [.aspect]]).titles,
                           [id: ticked])

            // Update DCP: the package on disk, its picture on that raster.
            let (imported, package) = try importedSMPTEPackage(title)
            imported.document!.dcpCompositions[0].reels[0].picture = pictureReel(raster).picture
            XCTAssertEqual(imported.packageUpdateNameIssues, [], title)
            XCTAssertEqual(imported.packageUpdateNameNotices().map { $0.notices.map(\.field) }, [[.aspect]], title)
            var asked = 0
            var confirmation = ""
            imported.packageUpdatePrompts = PackageUpdatePrompts(
                names: { _ in
                    asked += 1
                    return nil
                },
                confirm: { _, text in
                    confirmation = text
                    return true
                })
            imported.updatePackage(at: package)
            XCTAssertEqual(asked, 0, "nothing is refused, so no name is asked for")
            XCTAssertTrue(confirmation.contains(title + "\n• " + note), confirmation)
            XCTAssertEqual(imported.store!.project.compositions[0].title, title)
            XCTAssertEqual(try cplsOnDisk(package).map { element("ContentTitleText", in: $0) }, [title])
        }
    }

    /// The same for what the name says of the sound, the rate and — at
    /// Update DCP — the standard: delivered that way, written that way.
    func testADeliveredSoundRateOrStandardTheNameDoesNotMatchIsNeverRefused() {
        let seven = "AQuietSea_FTR_F-185_EN-XX_INT_71_2K_ALS_\(today)_ALS_SMPTE_OV"
        let fast = "AQuietSea_FTR-48_F-185_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"
        let interop = "AQuietSea_FTR_F-185_EN-XX_INT_51_2K_ALS_\(today)_ALS_IOP_OV"
        for refusing in [ExportNameCheck.refusedAtExport, ExportNameCheck.refusedAtUpdate] {
            let sound = ExportNameCheck.check(seven, against: ExportNameFacts(audioChannels: 6),
                                              refusing: refusing)
            XCTAssertEqual(sound?.fields, [])
            XCTAssertEqual(sound?.corrected, seven)
            XCTAssertEqual(sound?.notices.map(\.offer), ["51"])
            let rate = ExportNameCheck.check(fast, against: ExportNameFacts(frameRate: 24),
                                             refusing: refusing)
            XCTAssertEqual(rate?.fields, [])
            XCTAssertEqual(rate?.corrected, fast)
            XCTAssertEqual(rate?.notices.map(\.offer), ["FTR"])
        }
        // The standard is this export's choice, and refused; an update
        // writes the standard the package has, whatever its name says.
        XCTAssertEqual(ExportNameCheck.check(interop, against: ExportNameFacts(standard: .smpte))?.fields,
                       [.standard])
        let update = ExportNameCheck.check(interop, against: ExportNameFacts(standard: .smpte),
                                           refusing: ExportNameCheck.refusedAtUpdate)
        XCTAssertEqual(update?.fields, [])
        XCTAssertEqual(update?.corrected, interop)
        XCTAssertEqual(update?.notices.map(\.note),
                       ["standard: the name says IOP, the files say SMPTE. The name is written as it is."])
        XCTAssertEqual(update?.notices.map(\.offer), ["SMPTE"])
    }
}
