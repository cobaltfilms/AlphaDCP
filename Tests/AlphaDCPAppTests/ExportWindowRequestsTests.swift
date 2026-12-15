import XCTest
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaSubDCPNaming
import AlphaDCPKit
@testable import AlphaDCPApp

/// What the Export window writes: the requests it queues, and the CPL each
/// one becomes — folder, ContentTitleText, AnnotationText, ContentKind and
/// ST 429-16 VersionNumber — for four projects:
///
/// (a) one CPL with a free-text title;
/// (b) one CPL named through the naming helper, saved, reopened and
///     exported on a later day;
/// (c) two CPLs named through the helper with different fields;
/// (d) an imported package of two CPLs, exported untouched.
///
/// The `main…` constants are what the export wrote before this change for the same
/// project, read off its export path (`DCPAuthoringPanel.exportDCP`: every
/// CPL is the helper's fields, seeded from the first CPL's title, with its
/// own subtitle language and today's date). They are written out, not
/// computed, so a change to what is written shows here. Now each CPL is
/// written under its own title, as the operator sees it.
@MainActor
final class ExportWindowRequestsTests: XCTestCase {

    // MARK: The Export window, as it opens

    private var today: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd"
        return formatter.string(from: Date())
    }

    /// The requests the Export window queues for this project as it opens,
    /// nothing changed in it: everything ticked, nothing typed over.
    private func exportRequests(_ model: AlphaDCPModel,
                                only exported: [Int]? = nil) -> [DCPPackageWriter.Request] {
        let project = model.store!.project
        // What the window does as it appears.
        ExportNaming.prepare(model.naming, project: project)
        let names = ExportWindowRequests(
            project: project, naming: model.naming, tracks: model.namingTracks,
            standard: project.compositions[0].standard,
            packageType: ExportNaming.packageType(model.naming, project: project),
            exportedCompositions: exported.map { $0.map { project.compositions[$0] } } ?? project.compositions,
            compositionDrivenSubtitles: ExportWindowRequests.hasReelEditorSubtitles(in: project))
        return names.build(mediaMode: .copy).requests
    }

    struct WrittenCPL: Equatable {
        var contentTitleText: String
        var annotationText: String
        var contentKind: String
        /// ST 429-16 VersionNumber; nil in an InterOp CPL, which has none.
        var versionNumber: Int?
    }

    /// One CPL as the writer builds it from a request and its version — the
    /// version's own kind, label, metadata and ratings over the request's,
    /// as `DCPPackageWriter.write` applies them.
    private func written(_ request: DCPPackageWriter.Request) -> [WrittenCPL] {
        request.versions.map { version in
            var versionRequest = request
            if let kind = version.contentKind { versionRequest.contentKind = kind }
            if let label = version.contentVersionLabel { versionRequest.contentVersionLabel = label }
            if let metadata = version.metadata { versionRequest.metadata = metadata }
            if let ratings = version.ratings { versionRequest.ratings = ratings }
            let xml = DCPPackageWriter.buildCPL(request: versionRequest, cplName: version.cplName,
                                                cplUUID: UUID(), subtitleRefs: [nil])
            return WrittenCPL(contentTitleText: element("ContentTitleText", in: xml)!,
                              annotationText: element("AnnotationText", in: xml)!,
                              contentKind: element("ContentKind", in: xml)!,
                              versionNumber: element("meta:VersionNumber", in: xml).flatMap(Int.init))
        }
    }

    private func element(_ name: String, in xml: String) -> String? {
        guard let open = xml.range(of: "<\(name)"),
              let close = xml.range(of: ">", range: open.upperBound..<xml.endIndex),
              let end = xml.range(of: "</\(name)>", range: close.upperBound..<xml.endIndex)
        else { return nil }
        return String(xml[close.upperBound..<end.lowerBound])
    }

    private func cpl(_ title: String, _ kind: String, _ version: Int?) -> WrittenCPL {
        WrittenCPL(contentTitleText: title, annotationText: title, contentKind: kind,
                   versionNumber: version)
    }

    // MARK: Projects

    private func newProject() -> AlphaDCPModel {
        let model = AlphaDCPModel()
        model.createProject(title: "A Quiet Sea", profile: .smpte422, fps: 24)
        return model
    }

    /// Saved and opened again: a fresh model, the helper as a new session
    /// has it (`load(from:)` without touching the recent-projects list).
    private func reopened(_ model: AlphaDCPModel) throws -> AlphaDCPModel {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExportWindowRequestsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("p.\(DCPProjectArchive.fileExtension)")
        try DCPProjectArchive.write(project: model.store!.project, embeddedTracks: [:], to: url)
        let loaded = try DCPProjectArchive.open(from: url)
        let next = AlphaDCPModel()
        next.store = DCPProjectStore(project: loaded.project, tracks: loaded.tracks)
        return next
    }

    /// The helper opened on a CPL, its fields set, and its name used.
    private func name(_ model: AlphaDCPModel, cpl index: Int, as title: String,
                      fields: (ISDCFNameModel) -> Void) {
        let id = model.store!.project.compositions[index].uuid
        model.openNamingHelper(for: .composition(id))
        fields(model.naming)
        model.useNamingResult(title, for: model.namingRequest!)
    }

    // MARK: (a) One CPL, a free-text title

    func testOneCPLWithAFreeTextTitle() throws {
        let model = newProject()
        model.document!.dcpCompositions[0].title = "A Quiet Sea festival copy"
        let requests = exportRequests(model)
        XCTAssertEqual(requests.count, 1)
        let main = "AQuietSeaFesti_FTR_F-185_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"
        XCTAssertNotEqual(requests[0].packageName, main)
        XCTAssertEqual(requests[0].packageName, "A Quiet Sea festival copy")
        XCTAssertEqual(written(requests[0]), [cpl("A Quiet Sea festival copy", "feature", 1)])
    }

    // MARK: (b) One CPL named through the helper, exported on a later day

    func testOneCPLNamedThroughTheHelperAndReopened() throws {
        let model = newProject()
        // Named on 1 December, version 2.
        name(model, cpl: 0, as: "AQuietSea_FTR-2_F-185_EN-XX_INT_51_2K_ALS_20261201_ALS_SMPTE_OV") {
            $0.versionNumber = 2
        }
        let requests = exportRequests(try reopened(model))
        // `main` dropped the version: the project's 1 was read back into the
        // name, so FTR-2 was written FTR, VersionNumber 1.
        let main = "AQuietSea_FTR_F-185_EN-XX_INT_51_2K_ALS_\(today)_ALS_SMPTE_OV"
        XCTAssertNotEqual(requests[0].packageName, main)
        // Its name, as named: the date it was named on, not the export's.
        let now = "AQuietSea_FTR-2_F-185_EN-XX_INT_51_2K_ALS_20261201_ALS_SMPTE_OV"
        XCTAssertEqual(requests[0].packageName, now)
        XCTAssertEqual(written(requests[0]), [cpl(now, "feature", 2)])
    }

    // MARK: (c) Two CPLs named through the helper

    private let featureFR = "AQuietSea_FTR_F-185_EN-FR_FR_51_2K_ALS_20261201_ALS_SMPTE_OV"
    private let trailerDE = "AQuietSea_TLR_S-239_EN-DE_DE_71_2K_ALS_20261201_ALS_SMPTE_OV"

    private func twoNamedCPLs() throws -> AlphaDCPModel {
        let model = newProject()
        model.addComposition()
        model.document!.dcpCompositions[0].language = "FR"
        model.document!.dcpCompositions[1].language = "DE"
        name(model, cpl: 0, as: featureFR) { $0.territory = "FR" }
        name(model, cpl: 1, as: trailerDE) {
            $0.contentType = "TLR"; $0.territory = "DE"; $0.audioConfig = "71"; $0.aspectRatio = "S-239"
        }
        return try reopened(model)
    }

    func testTwoCPLsNamedThroughTheHelper() throws {
        let requests = exportRequests(try twoNamedCPLs())
        XCTAssertEqual(requests.count, 1)
        // Every CPL is the first one's fields with its own subtitle language:
        // the trailer was written as a feature for France, 5.1, flat.
        let mainFolder = "AQuietSea_FTR_F-185_EN-XX_FR_51_2K_ALS_\(today)_ALS_SMPTE_OV"
        let mainFirst = "AQuietSea_FTR_F-185_EN-FR_FR_51_2K_ALS_\(today)_ALS_SMPTE_OV"
        let mainSecond = "AQuietSea_FTR_F-185_EN-DE_FR_51_2K_ALS_\(today)_ALS_SMPTE_OV"
        // `main` wrote the folder of several CPLs with the helper's untouched
        // `XX`. Since the shared parser reads the subtitle field as written,
        // the helper takes the first CPL's, and the
        // folder — shown in the Package row before any export — says it.
        XCTAssertNotEqual(requests[0].packageName, mainFolder)
        XCTAssertEqual(requests[0].packageName,
                       "AQuietSea_FTR_F-185_EN-FR_FR_51_2K_ALS_\(today)_ALS_SMPTE_OV")
        XCTAssertNotEqual(written(requests[0]).map(\.contentTitleText), [mainFirst, mainSecond])
        XCTAssertEqual(written(requests[0]), [cpl(featureFR, "feature", 1),
                                              cpl(trailerDE, "trailer", 1)])
        // Each CPL's active area is its own name's: flat, then scope.
        let areas = requests[0].versions.map { $0.metadata?.activePictureWidth }
        XCTAssertNotEqual(areas[0], areas[1])
    }

    /// Naming CPL 2 a trailer does not change one byte of CPL 1.
    func testNamingTheSecondCPLLeavesTheFirstAsItWas() throws {
        let model = newProject()
        model.addComposition()
        model.document!.dcpCompositions[0].language = "FR"
        model.document!.dcpCompositions[1].language = "DE"
        name(model, cpl: 0, as: featureFR) { $0.territory = "FR" }
        name(model, cpl: 1, as: "AQuietSea_FTR_F-185_EN-DE_DE_51_2K_ALS_20261201_ALS_SMPTE_OV") {
            $0.territory = "DE"
        }
        let id = UUID()
        let before = cplXML(exportRequests(model)[0], version: 0, id: id)
        name(model, cpl: 1, as: trailerDE) {
            $0.contentType = "TLR"; $0.territory = "DE"; $0.audioConfig = "71"; $0.aspectRatio = "S-239"
        }
        let after = exportRequests(model)[0]
        XCTAssertEqual(cplXML(after, version: 0, id: id), before)
        XCTAssertEqual(written(after)[1], cpl(trailerDE, "trailer", 1))
    }

    /// One CPL's XML as written, without its IssueDate (the clock's) and the
    /// ids drawn afresh for every write.
    private func cplXML(_ request: DCPPackageWriter.Request, version index: Int, id: UUID) -> String {
        let version = request.versions[index]
        var versionRequest = request
        if let kind = version.contentKind { versionRequest.contentKind = kind }
        if let label = version.contentVersionLabel { versionRequest.contentVersionLabel = label }
        if let metadata = version.metadata { versionRequest.metadata = metadata }
        if let ratings = version.ratings { versionRequest.ratings = ratings }
        let xml = DCPPackageWriter.buildCPL(request: versionRequest, cplName: version.cplName,
                                            cplUUID: id, subtitleRefs: [nil], reelUUIDs: [id])
        return xml.split(separator: "\n")
            .filter { !$0.contains("IssueDate") && !$0.contains("<Id>urn:uuid:") }
            .joined(separator: "\n")
    }

    // MARK: (d) An imported package of two CPLs, exported untouched

    private let importedFeature = "AQuietSea_FTR_F-185_FR-FR_FR_51_2K_ALS_20261201_ALS_IOP_OV"
    private let importedTrailer = "AQuietSea_TLR_S-239_FR-NL_BE_71_2K_ALS_20261201_ALS_IOP_OV"

    private func importedPackage(issuer: String = DCPIssuerName.placeholder) throws -> AlphaDCPModel {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExportWindowRequestsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        func track(_ language: String, _ text: String) -> Track {
            var track = Track(name: language.uppercased(), language: .init(language))
            track.frameRate = .fps24
            track.subtitles = [Subtitle(startTime: Timecode.fromSeconds(1, frameRate: .fps24),
                                        endTime: Timecode.fromSeconds(3, frameRate: .fps24),
                                        textBlocks: [TextBlock(plainText: text)])]
            return track
        }
        var feature = DCPPackageWriter.SubtitleVersion(
            cplName: importedFeature, reels: [DCPPackageWriter.ReelSubtitles(track: track("fr", "Bonjour"))])
        feature.contentKind = "feature"
        var trailer = DCPPackageWriter.SubtitleVersion(
            cplName: importedTrailer, reels: [DCPPackageWriter.ReelSubtitles(track: track("nl", "Hallo"))])
        trailer.contentKind = "trailer"
        let request = DCPPackageWriter.Request(packageName: "AQuietSea_IOP_OV", contentKind: "feature",
                                               issuer: issuer,
                                               versions: [feature, trailer], frameRate: .fps24)
        let url = try DCPPackageWriter.write(request, into: directory).packageURL
        let model = AlphaDCPModel()
        XCTAssertTrue(model.importDCP(at: url))
        XCTAssertEqual(model.store?.project.compositions.map(\.title), [importedFeature, importedTrailer])
        return model
    }

    func testAnImportedPackageOfTwoCPLsExportedUntouched() throws {
        let requests = exportRequests(try importedPackage())
        XCTAssertEqual(requests.count, 1)
        let mainFolder = "AQuietSea_FTR_F-185_FR-XX_FR_51_2K_ALS_\(today)_ALS_IOP_OV"
        let mainFirst = "AQuietSea_FTR_F-185_FR-FR_FR_51_2K_ALS_\(today)_ALS_IOP_OV"
        let mainSecond = "AQuietSea_FTR_F-185_FR-NL_FR_51_2K_ALS_\(today)_ALS_IOP_OV"
        // The folder takes the first CPL's subtitle field (see
        // `testTwoCPLsNamedThroughTheHelper`); `main` wrote `FR-XX`.
        XCTAssertNotEqual(requests[0].packageName, mainFolder)
        XCTAssertEqual(requests[0].packageName,
                       "AQuietSea_FTR_F-185_FR-FR_FR_51_2K_ALS_\(today)_ALS_IOP_OV")
        XCTAssertNotEqual(written(requests[0]).map(\.contentTitleText), [mainFirst, mainSecond])
        XCTAssertEqual(written(requests[0]), [cpl(importedFeature, "feature", nil),
                                              cpl(importedTrailer, "trailer", nil)])
    }

    // MARK: Who the package says it comes from

    /// An imported package keeps its Issuer; a new project's says the
    /// signer's organisation. Neither ever says "AlphaSub" (the writer's
    /// default, which the Export window used to leave in place).
    func testTheIssuerIsTheImportedOneOrTheSignersNeverThePlaceholder() throws {
        let imported = exportRequests(try importedPackage(issuer: "Another Lab"))
        XCTAssertEqual(imported.map(\.issuer), ["Another Lab"])

        let made = exportRequests(newProject())
        XCTAssertFalse(made.isEmpty)
        XCTAssertTrue(made.allSatisfy { $0.issuer == DCPIssuerName.resolve("") })
        XCTAssertFalse(made.contains { $0.issuer == DCPIssuerName.placeholder })
    }

    /// The Issuer is the first exported CPL's: exporting CPL 2 alone took
    /// CPL 1's.
    func testTheIssuerIsTheFirstExportedCPLs() throws {
        let model = try importedPackage(issuer: "Another Lab")
        let store = try XCTUnwrap(model.store)
        var compositions = store.project.compositions
        compositions[1].issuer = "Second Lab"
        store.replaceCompositions(compositions)
        XCTAssertEqual(exportRequests(model, only: [1]).map(\.issuer), ["Second Lab"])
        XCTAssertEqual(exportRequests(model).map(\.issuer), ["Another Lab"])
    }

    // MARK: A CPL not named yet

    /// Not exported under an invented name: the window refuses, and its one
    /// action stores the proposed name — which is then what is written.
    func testAnUnnamedCPLIsRefusedUntilItIsGivenTheProposedName() throws {
        let model = newProject()
        let names = { () -> ExportWindowRequests in
            let project = model.store!.project
            return ExportWindowRequests(
                project: project, naming: model.naming, tracks: [], standard: .smpte,
                packageType: "OV", exportedCompositions: project.compositions,
                compositionDrivenSubtitles: false)
        }
        XCTAssertEqual(names().nameIssues.filter(\.unnamed).map(\.current), ["CPL 1"])
        let id = model.store!.project.compositions[0].uuid
        let proposed = model.proposedName(for: model.store!.project.compositions[0])
        XCTAssertTrue(proposed.hasPrefix("AQuietSea_FTR_"), proposed)

        model.useProposedName(for: id)
        XCTAssertEqual(model.store!.project.compositions[0].title, proposed)
        XCTAssertFalse(names().nameIssues.contains(where: \.blocks))
        let requests = exportRequests(model)
        XCTAssertEqual(requests[0].packageName, proposed)
        XCTAssertEqual(written(requests[0]).map(\.contentTitleText), [proposed])

        model.undo()
        XCTAssertEqual(model.store!.project.compositions[0].title, "CPL 1")
    }

    /// A named CPL is never renamed by it.
    func testTheProposedNameIsNotWrittenOverAName() {
        let model = newProject()
        model.document!.dcpCompositions[0].title = "ExampleFilm_FTR"
        model.useProposedName(for: model.store!.project.compositions[0].uuid)
        XCTAssertEqual(model.store!.project.compositions[0].title, "ExampleFilm_FTR")
    }

    // MARK: Update DCP

    /// Update DCP rewrites each CPL under its stored title — pinned, since
    /// the Export window now does the same.
    func testUpdateDCPWritesTheStoredTitles() throws {
        let model = try importedPackage()
        let updates = try model.compositionCPLUpdates(project: model.store!.project)
        XCTAssertEqual(updates.map { element("ContentTitleText", in: String(decoding: $0.xml, as: UTF8.self)) },
                       [importedFeature, importedTrailer])
        XCTAssertEqual(updates.map { element("AnnotationText", in: String(decoding: $0.xml, as: UTF8.self)) },
                       [importedFeature, importedTrailer])
    }
}
