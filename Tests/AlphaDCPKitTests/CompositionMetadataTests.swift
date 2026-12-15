import XCTest
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaSubDCPNaming
@testable import AlphaDCPKit

/// What a CPL says about itself: the active picture area its name implies,
/// and the metadata that belongs to ONE composition playlist rather than to
/// the package (ST 429-7 §6, ST 429-16 §5.4).
final class CompositionMetadataTests: XCTestCase {

    // MARK: Fixtures

    private func makeComposition(title: String, aspect: String? = "1998 1080") -> DCPComposition {
        var reel = DCPReel(uuid: UUID())
        var picture = DCPAssetRef(kind: .picture, editRateNum: 24, editRateDen: 1,
                                  intrinsicDuration: 240, duration: 240)
        picture.aspectRaw = aspect
        reel.picture = picture
        return DCPComposition(uuid: UUID(), standard: .smpte, title: title,
                              editRateNum: 24, editRateDen: 1, reels: [reel])
    }

    private let academyName = "Film_FTR-1_F-137_FR-XX_BE_51_2K_CBF_20261110_CBF_SMPTE_OV"

    // MARK: The active area follows the name

    /// Paul, 2026-11-10: F-137 is a 1.37 image in the flat container, and the
    /// CPL has to say 1480×1080 — not repeat the 1998×1080 raster.
    func testTheNameDecidesTheActiveAreaWhenNobodyTypedOne() {
        let areas = DCPExportPlanner.resolvedPictureAreas(
            metadata: DCPCPLMetadata(), composition: makeComposition(title: academyName))
        XCTAssertEqual(areas.stored, .init(width: 1998, height: 1080))
        XCTAssertEqual(areas.active, .init(width: 1480, height: 1080))
        XCTAssertEqual(areas.activeOrigin, .name(aspectField: "F-137"))
    }

    /// An imported CPL that merely repeats its raster as the active area said
    /// nothing, so the name still decides — this is the package that came in
    /// declaring 1998×1080 under an F-137 name.
    func testAnActiveAreaThatRepeatsTheRasterGivesWayToTheName() {
        let metadata = DCPCPLMetadata(mainPictureStoredWidth: 1998, mainPictureStoredHeight: 1080,
                                      mainPictureActiveWidth: 1998, mainPictureActiveHeight: 1080)
        let areas = DCPExportPlanner.pictureAreas(metadata: metadata,
                                                  composition: makeComposition(title: academyName))
        XCTAssertEqual(areas.activeWidth, 1480)
        XCTAssertEqual(areas.activeHeight, 1080)
    }

    /// A CPL (or an operator) stating something other than the raster is kept.
    func testAStatedActiveAreaIsKept() {
        var metadata = DCPCPLMetadata(mainPictureStoredWidth: 1998, mainPictureStoredHeight: 1080,
                                      mainPictureActiveWidth: 1440, mainPictureActiveHeight: 1080)
        var areas = DCPExportPlanner.resolvedPictureAreas(
            metadata: metadata, composition: makeComposition(title: academyName))
        XCTAssertEqual(areas.active, .init(width: 1440, height: 1080))
        XCTAssertEqual(areas.activeOrigin, .stated)
        XCTAssertEqual(areas.activeFromName, .init(width: 1480, height: 1080),
                       "the name's answer is still offered back")

        // Typed on purpose as the full raster: the flag keeps it.
        metadata.mainPictureActiveWidth = 1998
        metadata.mainPictureActiveAreaIsManual = true
        areas = DCPExportPlanner.resolvedPictureAreas(
            metadata: metadata, composition: makeComposition(title: academyName))
        XCTAssertEqual(areas.active, .init(width: 1998, height: 1080))

        // And handing it back to the name.
        metadata.mainPictureActiveAreaIsManual = false
        areas = DCPExportPlanner.resolvedPictureAreas(
            metadata: metadata, composition: makeComposition(title: academyName))
        XCTAssertEqual(areas.active, .init(width: 1480, height: 1080))
    }

    /// The name the CPL is WRITTEN under decides, not the composition's old
    /// title — renaming and updating a package must move the area.
    func testTheNameBeingWrittenWinsOverTheCompositionsTitle() {
        let composition = makeComposition(title: "Film_FTR-1_F_FR-XX_BE_51_2K_CBF_20261110_CBF_SMPTE_OV")
        let unnamed = DCPExportPlanner.resolvedPictureAreas(metadata: DCPCPLMetadata(),
                                                            composition: composition)
        XCTAssertEqual(unnamed.active, .init(width: 1998, height: 1080))
        XCTAssertEqual(unnamed.activeOrigin, .storedRaster)

        let renamed = DCPExportPlanner.pictureAreas(metadata: DCPCPLMetadata(),
                                                    composition: composition, name: academyName)
        XCTAssertEqual(renamed.activeWidth, 1480)
    }

    /// F-166 is 5:3: 1800×1080, as a delivered feature declares. A
    /// project still holding the old arithmetic's 1792 gets the new value.
    func testF166IsFiveThirds() {
        let name = "SampleFilm_FTR_F-166_FR-XX_FR_51_2K_STU_20260828_CBT_SMPTE_OV"
        let fresh = DCPExportPlanner.resolvedPictureAreas(
            metadata: DCPCPLMetadata(), composition: makeComposition(title: name))
        XCTAssertEqual(fresh.active, .init(width: 1800, height: 1080))
        let old = DCPCPLMetadata(mainPictureStoredWidth: 1998, mainPictureStoredHeight: 1080,
                                 mainPictureActiveWidth: 1792, mainPictureActiveHeight: 1080)
        XCTAssertEqual(DCPExportPlanner.resolvedPictureAreas(
            metadata: old, composition: makeComposition(title: name)).active,
            .init(width: 1800, height: 1080))
    }

    /// A 4K raster named without its 4K field still gets a 4K active area.
    func testTheActiveAreaFitsTheRealRaster() {
        let areas = DCPExportPlanner.resolvedPictureAreas(
            metadata: DCPCPLMetadata(),
            composition: makeComposition(title: "Film_FTR_F-137_FR-XX", aspect: "3996 2160"))
        XCTAssertEqual(areas.active, .init(width: 2960, height: 2160))
    }

    /// No picture yet: the name's container is the raster.
    func testAProjectWithNoPictureReadsTheContainerFromTheName() {
        let areas = DCPExportPlanner.resolvedPictureAreas(
            metadata: DCPCPLMetadata(),
            composition: makeComposition(title: "Film_FTR_S-239_FR-XX_BE_51_4K", aspect: nil))
        XCTAssertEqual(areas.stored, .init(width: 4096, height: 1716))
        XCTAssertEqual(areas.active, .init(width: 4096, height: 1716))
    }

    /// The numbers the rule wrote before it rounded to the nearest even
    /// (1478 for F-137) were never typed by anyone and are not kept as such.
    func testTheOldRoundingIsNotMistakenForATypedValue() {
        let metadata = DCPCPLMetadata(mainPictureStoredWidth: 1998, mainPictureStoredHeight: 1080,
                                      mainPictureActiveWidth: 1478, mainPictureActiveHeight: 1080)
        let areas = DCPExportPlanner.resolvedPictureAreas(
            metadata: metadata, composition: makeComposition(title: academyName))
        XCTAssertEqual(areas.active, .init(width: 1480, height: 1080))
        XCTAssertEqual(areas.activeOrigin, .name(aspectField: "F-137"))
    }

    /// A new project's CPL is called "CPL 1" until it is exported under its
    /// DCNC name: the naming helper's aspect field stands in, so the Metadata
    /// tab, the player and the Export window give one answer.
    func testTheNamingHelpersAspectStandsInForATitleThatStatesNone() {
        let composition = makeComposition(title: "CPL 1")
        let areas = DCPExportPlanner.resolvedPictureAreas(
            metadata: DCPCPLMetadata(), composition: composition, fallbackAspectField: "F-137")
        XCTAssertEqual(areas.active, .init(width: 1480, height: 1080))
        // A title that states its own is not overruled.
        let named = DCPExportPlanner.resolvedPictureAreas(
            metadata: DCPCPLMetadata(), composition: makeComposition(title: academyName),
            fallbackAspectField: "F-178")
        XCTAssertEqual(named.active, .init(width: 1480, height: 1080))
        let project = DCPProject(title: "Film", compositions: [composition])
        XCTAssertEqual(project.pictureAreas(for: composition, fallbackAspectField: "F-137")?.active,
                       CGSize(width: 1480, height: 1080))
    }

    /// The package's old language list is not written back beside a subtitle
    /// that replaced it; only the languages the composition ADDS are.
    func testOnlyAddedSubtitleLanguagesReachTheCPL() {
        let composition = makeComposition(title: "Film")
        var project = DCPProject(title: "Film", compositions: [composition])
        project.cplMetadata.mainSubtitleLanguages = ["fr"]
        XCTAssertEqual(DCPExportPlanner.compositionMetadata(
            from: project, composition: composition, packageName: "Film").additionalSubtitleLanguages, [])
        project.cplMetadata.additionalSubtitleLanguages = ["nl"]
        XCTAssertEqual(DCPExportPlanner.compositionMetadata(
            from: project, composition: composition, packageName: "Film").additionalSubtitleLanguages, ["nl"])
    }

    // MARK: Update DCP writes what the project says

    func testAnUpdateWritesTheNamesActiveAreaTheRatingsAndTheSampleRate() {
        let composition = makeComposition(title: academyName)
        var project = DCPProject(title: "Film", compositions: [composition])
        project.cplMetadata.mainPictureStoredWidth = 1998
        project.cplMetadata.mainPictureStoredHeight = 1080
        project.cplMetadata.mainPictureActiveWidth = 1998
        project.cplMetadata.mainPictureActiveHeight = 1080
        project.cplMetadata.mainSoundSampleRateHz = 96000
        project.cplMetadata.luminanceFootLamberts = 6
        project.cplMetadata.ratings = [.init(agency: "https://www.cnc.fr", rating: "TP"),
                                       .init(agency: "", rating: "half-typed")]

        let request = DCPExportPlanner.updateRequest(project: project, composition: composition)
        let xml = DCPPackageWriter.buildCPL(request: request, cplName: composition.title,
                                            cplUUID: composition.uuid,
                                            subtitleRefs: [nil], firstReelDuration: 240,
                                            reelUUIDs: composition.reels.map(\.uuid))

        let active = xml.components(separatedBy: "<meta:MainPictureActiveArea>").last ?? ""
        XCTAssertTrue(active.contains("<meta:Width>1480</meta:Width>"), xml)
        XCTAssertTrue(xml.contains("<meta:MainSoundSampleRate>96000 1</meta:MainSoundSampleRate>"))
        XCTAssertTrue(xml.contains(">6</meta:Luminance>"))
        XCTAssertTrue(xml.contains("<Agency>https://www.cnc.fr</Agency>"))
        XCTAssertTrue(xml.contains("<Label>TP</Label>"))
        XCTAssertFalse(xml.contains("half-typed"), "a rating with no agency is not a rating")
        XCTAssertFalse(xml.contains("<RatingList/>"))
    }

    /// A feature from a grading suite — no ST 429-16 metadata, so no sound
    /// configuration — updated to add a distributor and a facility. Its sound
    /// track holds six channels; the CPL said "20/L,R".
    func testAnUpdateStatesTheSoundTheTrackFileHolds() {
        func soundConfiguration(channels: Int?, _ edit: (inout DCPProject) -> Void = { _ in }) -> String? {
            let composition = makeComposition(title: academyName)
            var project = DCPProject(title: "Film", compositions: [composition])
            edit(&project)
            let request = DCPExportPlanner.updateRequest(project: project, composition: composition,
                                                         soundChannels: channels)
            let xml = DCPPackageWriter.buildCPL(request: request, cplName: composition.title,
                                                cplUUID: composition.uuid, subtitleRefs: [nil],
                                                firstReelDuration: 240,
                                                reelUUIDs: composition.reels.map(\.uuid))
            return xml.components(separatedBy: "<meta:MainSoundConfiguration>").dropFirst().first?
                .components(separatedBy: "</meta:MainSoundConfiguration>").first
        }

        XCTAssertEqual(soundConfiguration(channels: 6), "51/L,R,C,LFE,Ls,Rs")
        XCTAssertEqual(soundConfiguration(channels: 8), "71/L,R,C,LFE,Lss,Rss,Lrs,Rrs")
        XCTAssertEqual(soundConfiguration(channels: 2), "20/L,R")
        // The essence over a value picked by hand, as in an export: a stale
        // picker is how a 7.1 package came to say 5.1.
        XCTAssertEqual(soundConfiguration(channels: 6) { $0.cplMetadata.mainSoundConfiguration = "20/L,R" },
                       "51/L,R,C,LFE,Ls,Rs")
        // Nothing measured: what the project states, as before.
        XCTAssertEqual(soundConfiguration(channels: nil) {
            $0.cplMetadata.mainSoundConfiguration = "71/L,R,C,LFE,Lss,Rss,Lrs,Rrs"
        }, "71/L,R,C,LFE,Lss,Rss,Lrs,Rrs")
        // A count with no conventional layout decides nothing.
        XCTAssertEqual(soundConfiguration(channels: 5) { $0.cplMetadata.mainSoundConfiguration = "51/L,R,C,LFE,Ls,Rs" },
                       "51/L,R,C,LFE,Ls,Rs")
    }

    /// The same version of the same content keeps its ContentVersion Id: the
    /// alert promises "the package keeps its identity", and ST 429-7 §6.9
    /// makes this Id part of it. A fresh composition still gets a new one.
    func testAnUpdateKeepsTheContentVersionId() {
        var composition = makeComposition(title: "Film")
        composition.metadata.contentVersionId = "urn:uuid:93778eef-0000-4000-8000-000000000001"
        let project = DCPProject(title: "Film", compositions: [composition])
        let request = DCPExportPlanner.updateRequest(project: project, composition: composition)
        let xml = DCPPackageWriter.buildCPL(request: request, cplName: "Film", cplUUID: composition.uuid,
                                            subtitleRefs: [nil], firstReelDuration: 240)
        XCTAssertTrue(xml.contains("<Id>urn:uuid:93778eef-0000-4000-8000-000000000001</Id>"), xml)

        let fresh = makeComposition(title: "Film")
        let freshXML = DCPPackageWriter.buildCPL(
            request: DCPExportPlanner.updateRequest(project: DCPProject(title: "Film", compositions: [fresh]),
                                                    composition: fresh),
            cplName: "Film", cplUUID: fresh.uuid, subtitleRefs: [nil], firstReelDuration: 240)
        XCTAssertFalse(freshXML.contains("93778eef"))
    }

    /// The CompositionMetadataAsset keeps its Id too (ST 429-16): read from
    /// the package, written back unchanged, however many updates follow. It
    /// was minted anew each time, so every Update DCP changed an Id nobody
    /// had touched. A composition that never had one still gets one.
    func testAnUpdateKeepsTheCompositionMetadataAssetId() throws {
        // The asset's own <Id>: its first child (AlphaShared's reader tests
        // cover reading it back through `DCPPackageReader`).
        func assetID(in xml: String) throws -> String? {
            let document = try XMLDocument(data: Data(xml.utf8), options: [])
            let asset = try document.nodes(forXPath: "//*[local-name()='CompositionMetadataAsset']")
                .first as? XMLElement
            return asset?.elements(forName: "Id").first?.stringValue
        }
        func updatedCPL(_ composition: DCPComposition) -> String {
            let project = DCPProject(title: "Film", compositions: [composition])
            return DCPPackageWriter.buildCPL(
                request: DCPExportPlanner.updateRequest(project: project, composition: composition),
                cplName: "Film", cplUUID: composition.uuid, subtitleRefs: [nil],
                firstReelDuration: 240, reelUUIDs: composition.reels.map(\.uuid))
        }

        // As imported: the package's own Id.
        let original = "urn:uuid:0c1a2b3c-0000-4000-8000-00000000cafe"
        var composition = makeComposition(title: "Film")
        composition.metadata.compositionMetadataAssetId = original
        let first = updatedCPL(composition)
        XCTAssertEqual(try assetID(in: first), original, first)

        // Update, re-import, update again: still that Id, and still distinct
        // from the ContentVersion's, which is kept by the same rule.
        composition.metadata.compositionMetadataAssetId = try assetID(in: first)
        composition.metadata.contentVersionId = "urn:uuid:93778eef-0000-4000-8000-000000000001"
        let second = updatedCPL(composition)
        XCTAssertEqual(try assetID(in: second), original)
        XCTAssertTrue(second.contains("<Id>urn:uuid:93778eef-0000-4000-8000-000000000001</Id>"))

        // Nothing to keep: one is minted, and not the same one twice.
        let fresh = makeComposition(title: "Film")
        let a = try XCTUnwrap(try assetID(in: updatedCPL(fresh)))
        let b = try XCTUnwrap(try assetID(in: updatedCPL(fresh)))
        XCTAssertNotEqual(a, b)
        XCTAssertNotEqual(a, original)
    }

    /// A new export is a new package: the Id an import carried is not handed
    /// to the writer by the export plan, only by an in-place update.
    func testOnlyAnUpdateCarriesTheImportedAssetId() {
        var composition = makeComposition(title: "Film")
        composition.metadata.compositionMetadataAssetId = "urn:uuid:0c1a2b3c-0000-4000-8000-00000000cafe"
        let project = DCPProject(title: "Film", compositions: [composition])
        XCTAssertEqual(DCPExportPlanner.updateRequest(project: project, composition: composition)
                        .compositionMetadataAssetID,
                       "urn:uuid:0c1a2b3c-0000-4000-8000-00000000cafe")
        guard case .success(let plan) = DCPExportPlanner.plan(project: project, tracks: [:],
                                                              packageName: "Film") else {
            return XCTFail("the project should plan")
        }
        XCTAssertNil(plan.request.compositionMetadataAssetID)
        XCTAssertNil(plan.request.contentVersionID)
    }

    func testACompositionWithNoRatingStillHasItsRatingList() {
        let composition = makeComposition(title: "Film")
        let project = DCPProject(title: "Film", compositions: [composition])
        let request = DCPExportPlanner.updateRequest(project: project, composition: composition)
        let xml = DCPPackageWriter.buildCPL(request: request, cplName: "Film", cplUUID: composition.uuid,
                                            subtitleRefs: [nil], firstReelDuration: 240)
        XCTAssertTrue(xml.contains("<RatingList/>"))
    }

    // MARK: Metadata is per composition playlist

    private func twoCPLProject() -> (DCPProject, DCPComposition, DCPComposition) {
        let first = makeComposition(title: "Film_FTR-1_F_FR-NL")
        let second = makeComposition(title: "Film_TLR-1_F_FR-EN")
        var project = DCPProject(title: "Film", compositions: [first, second])
        project.cplMetadata.contentKind = "feature"
        project.cplMetadata.contentVersionLabel = "VOSTNL"
        var own = DCPCPLMetadata(contentKind: "trailer")
        own.contentVersionLabel = "VOSTEN"
        own.releaseTerritory = "GB"
        project.compositionMetadata = [second.uuid: own]
        return (project, first, second)
    }

    /// Updating a package of two CPLs wrote the first one's kind and version
    /// label over the second's.
    func testEachCompositionIsUpdatedWithItsOwnMetadata() {
        let (project, first, second) = twoCPLProject()
        let a = DCPExportPlanner.updateRequest(project: project, composition: first)
        let b = DCPExportPlanner.updateRequest(project: project, composition: second)
        XCTAssertEqual(a.contentKind, "feature")
        XCTAssertEqual(a.contentVersionLabel, "VOSTNL")
        XCTAssertEqual(b.contentKind, "trailer")
        XCTAssertEqual(b.contentVersionLabel, "VOSTEN")
        XCTAssertEqual(b.metadata?.releaseTerritory,
                       DCPPackageWriter.CompositionMetadata.releaseTerritory(isdcf: "GB"))
    }

    func testAFullExportGivesTheSecondCPLItsOwnIdentity() throws {
        let (project, _, _) = twoCPLProject()
        guard case .success(let plan) = DCPExportPlanner.plan(project: project, tracks: [:],
                                                              packageName: "Film") else {
            return XCTFail("expected a plan")
        }
        XCTAssertEqual(plan.request.contentKind, "feature")
        XCTAssertEqual(plan.request.versions.count, 2)
        XCTAssertNil(plan.request.versions[0].contentKind)
        XCTAssertEqual(plan.request.versions[1].contentKind, "trailer")
        XCTAssertEqual(plan.request.versions[1].contentVersionLabel, "VOSTEN")
    }

    /// `cplMetadata` is the first composition's, so reordering must not hand
    /// each CPL the other's.
    func testReorderingCompositionsKeepsEachOnesMetadata() {
        let (project, first, second) = twoCPLProject()
        let store = DCPProjectStore(project: project)
        store.moveComposition(from: 1, to: 0)
        XCTAssertEqual(store.project.compositions.first?.uuid, second.uuid)
        XCTAssertEqual(store.project.cplMetadata(for: second.uuid).contentKind, "trailer")
        XCTAssertEqual(store.project.cplMetadata(for: first.uuid).contentKind, "feature")
        XCTAssertEqual(store.project.cplMetadata.contentKind, "trailer",
                       "the project's own metadata is the first composition's")

        store.removeComposition(second.uuid)
        XCTAssertEqual(store.project.cplMetadata.contentKind, "feature")
        XCTAssertNil(store.project.compositionMetadata)
    }

    /// A duplicated CPL starts as a copy of the one it was made from —
    /// metadata included — not as a second copy of the first CPL.
    func testADuplicatedCompositionKeepsItsSourcesMetadata() {
        let (project, first, second) = twoCPLProject()
        let store = DCPProjectStore(project: project)
        var copy = second
        copy.uuid = UUID()
        store.replaceCompositions([first, second, copy])
        XCTAssertEqual(store.project.cplMetadata(for: copy.uuid).contentKind, "feature",
                       "a new composition has nothing of its own yet")
        store.copyCPLMetadata(from: second.uuid, to: copy.uuid)
        XCTAssertEqual(store.project.cplMetadata(for: copy.uuid).contentKind, "trailer")
        XCTAssertEqual(store.project.cplMetadata(for: copy.uuid).contentVersionLabel, "VOSTEN")
    }

    /// A later CPL with metadata of its own and an empty version label writes
    /// its own name, not the first CPL's label; one with no metadata of its
    /// own keeps following the package's kind.
    func testAnEmptyVersionLabelIsTheCPLsOwnNameAndAnUnsetCPLFollowsThePackage() throws {
        var (project, _, second) = twoCPLProject()
        project.compositionMetadata?[second.uuid]?.contentVersionLabel = nil
        guard case .success(let plan) = DCPExportPlanner.plan(project: project, tracks: [:],
                                                              packageName: "Film") else {
            return XCTFail("expected a plan")
        }
        XCTAssertEqual(plan.request.versions[1].contentVersionLabel, plan.request.versions[1].cplName)

        project.compositionMetadata = nil
        guard case .success(let plain) = DCPExportPlanner.plan(project: project, tracks: [:],
                                                               packageName: "Film") else {
            return XCTFail("expected a plan")
        }
        XCTAssertNil(plain.request.versions[1].contentKind)
        XCTAssertNil(plain.request.versions[1].contentVersionLabel)
    }

    func testEditingTheSecondCompositionLeavesTheFirstAlone() {
        let (project, first, second) = twoCPLProject()
        let store = DCPProjectStore(project: project)
        store.updateCPLMetadata(for: second.uuid) { $0.distributor = "Second Films" }
        store.updateCPLMetadata(for: first.uuid) { $0.distributor = "First Films" }
        XCTAssertEqual(store.project.cplMetadata.distributor, "First Films")
        XCTAssertEqual(store.project.cplMetadata(for: second.uuid).distributor, "Second Films")
        XCTAssertEqual(store.project.cplMetadata(for: second.uuid).contentKind, "trailer",
                       "an edit changes one field, not the rest")
    }

    /// A project saved before per-composition metadata existed still opens,
    /// and every CPL reads the project's metadata as it always did.
    func testAProjectWithoutPerCompositionMetadataStillDecodes() throws {
        let (project, _, second) = twoCPLProject()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(project)) as? [String: Any])
        object.removeValue(forKey: "compositionMetadata")
        var metadata = try XCTUnwrap(object["cplMetadata"] as? [String: Any])
        metadata.removeValue(forKey: "mainPictureActiveAreaIsManual")
        object["cplMetadata"] = metadata
        let decoded = try JSONDecoder().decode(
            DCPProject.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(decoded.compositionMetadata)
        XCTAssertEqual(decoded.cplMetadata(for: second.uuid).contentKind, "feature")
    }

    // MARK: ContentKind vocabulary

    func testDCNCContentTypesMapToST429ContentKinds() {
        XCTAssertEqual(DCPExportPlanner.contentKind(forDCNCType: "FTR-2-3D"), "feature")
        XCTAssertEqual(DCPExportPlanner.contentKind(forDCNCType: "TSR"), "teaser")
        XCTAssertEqual(DCPExportPlanner.contentKind(forDCNCType: "PSA"), "psa")
        XCTAssertEqual(DCPExportPlanner.contentKind(forDCNCType: "POL"), "policy")
        XCTAssertNil(DCPExportPlanner.contentKind(forDCNCType: "ZZZ"),
                     "an unknown type keeps the project's kind instead of becoming a test")
    }

    // MARK: Defaults from Settings

    func testNewProjectMetadataComesFromTheDefaults() throws {
        let suite = "CompositionMetadataTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("Cobalt", forKey: DCPMetadataDefaults.Key.facility)
        defaults.set("  ", forKey: DCPMetadataDefaults.Key.distributor)
        defaults.set("11,5", forKey: DCPMetadataDefaults.Key.luminance)

        let loaded = DCPMetadataDefaults.load(from: defaults)
        XCTAssertEqual(loaded.facility, "Cobalt")
        XCTAssertNil(loaded.distributor, "a blank setting is no setting")
        XCTAssertEqual(loaded.luminanceFootLamberts, 11.5)

        let fresh = loaded.newProjectMetadata()
        XCTAssertEqual(fresh.facility, "Cobalt")
        XCTAssertNil(fresh.mainSoundSampleRateHz, "unstated, the rate follows the sound track file (#14)")
        XCTAssertEqual(fresh.contentKind, "feature")

        var existing = DCPCPLMetadata(facility: "Someone Else")
        existing = loaded.fillingEmptyFields(of: existing)
        XCTAssertEqual(existing.facility, "Someone Else", "a field that says something is never replaced")
        XCTAssertEqual(existing.luminanceFootLamberts, 11.5)
        XCTAssertNil(existing.mainSoundSampleRateHz, "filling defaults never pins the sample rate")
    }
}
