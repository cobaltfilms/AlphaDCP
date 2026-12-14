import XCTest
import AlphaSubCore
import AlphaSubDCPNaming
import AlphaSubDCPRead
import AlphaSubDCPWrite
@testable import AlphaDCPKit

/// How a reel's own subtitle — the file an imported package references —
/// reaches the package being written.
///
/// Re-exporting an imported InterOp DCP ended "QC passed" with its subtitles
/// gone: every referenced file was handed to the writer as an MXF, the writer
/// skips those in an InterOp package, and the only trace was a warning that
/// called an InterOp XML "a referenced subtitle MXF". These pin the rule both
/// Request builders now ask.
final class DCPReelSubtitleCarriageTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("carriage-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Fixtures

    private func track(_ text: String = "Bonjour", language: String = "fr") -> Track {
        var track = Track(name: "FR", language: LanguageCode(language))
        track.frameRate = .fps24
        track.subtitles = [Subtitle(startTime: Timecode.fromSeconds(1, frameRate: .fps24),
                                    endTime: Timecode.fromSeconds(3, frameRate: .fps24),
                                    textBlocks: [TextBlock(plainText: text)])]
        return track
    }

    /// A real subtitle-only package, written by the writer.
    private func writePackage(standard: DCPStandard, name: String = "Film_SHR_F_FR-FR_51_2K_OV") throws -> URL {
        // A font when the machine has one, so the InterOp asset is delivered
        // the way a real one is: an XML with its font beside it.
        let font = try? Data(contentsOf: URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf"))
        let request = DCPPackageWriter.Request(
            packageName: name, contentKind: "short", standard: standard,
            versions: [.init(cplName: name, reels: [DCPPackageWriter.ReelSubtitles(track: track())])],
            fontData: font,
            frameRate: .fps24)
        return try DCPPackageWriter.write(request, into: root.appendingPathComponent("in-\(standard.rawValue)")).packageURL
    }

    /// The project an import of `packageURL` makes — what
    /// `AlphaDCPModel.applyImported` does with the reader's result, reduced
    /// to what the export reads.
    private func importedProject(_ packageURL: URL) throws -> (DCPProject, [UUID: Track]) {
        let result = try DCPPackageReader.read(packageURL: packageURL)
        let compositions = result.compositions.isEmpty ? [result.composition] : result.compositions
        var tracks: [UUID: Track] = [:]
        let sources = result.tracks.map { track -> DCPSubtitleSource in
            tracks[track.id] = track
            return DCPSubtitleSource(
                id: track.id, name: track.name, language: track.language.rawValue,
                origin: .embedded(entry: DCPProjectArchive.embeddedEntry(for: track.id)),
                binding: .compositionTime,
                style: DCPSubtitleStyle.extract(from: track),
                cachedCueCount: track.subtitles.count,
                sourceFormat: track.formatOrigin,
                compositionID: compositions[0].uuid,
                sourceAssetPath: track.metadata[DCPPackageReader.sourceAssetMetadataKey])
        }
        let project = DCPProject(title: "Imported", standard: compositions[0].standard,
                                 compositions: compositions, subtitleSources: sources)
        return (project, tracks)
    }

    private func decision(_ project: DCPProject, _ tracks: [UUID: Track],
                          standard: DCPStandard) -> DCPReelSubtitleCarriage.Decision {
        let composition = project.compositions[0]
        return DCPReelSubtitleCarriage.decide(reel: composition.reels[0], of: composition,
                                              in: project, standard: standard,
                                              loadedTrackIDs: Set(tracks.keys))
    }

    private func plan(_ project: DCPProject, _ tracks: [UUID: Track]) throws -> DCPExportPlanner.Plan {
        switch DCPExportPlanner.plan(project: project, tracks: tracks, packageName: "Out") {
        case .success(let plan): return plan
        case .failure(let error): throw error
        }
    }

    // MARK: How an import represents the subtitle

    /// The premise of everything below: a single-reel import leaves the reel
    /// pointing at the package's FILE (no project track on the slot), and
    /// parses that file into a source that remembers where it was read.
    func testASingleReelImportKeepsTheFileOnTheReelAndParsesATrackBesideIt() throws {
        let (project, tracks) = try importedProject(try writePackage(standard: .interop))
        let slot = try XCTUnwrap(project.compositions[0].reels[0].subtitle)
        XCTAssertNil(slot.sourceTrackID)
        guard case .file(let path) = slot.subtitleSource else {
            return XCTFail("expected a referenced file, got \(slot.subtitleSource)")
        }
        XCTAssertEqual((path as NSString).pathExtension, "xml")
        XCTAssertFalse(DCPReelSubtitleCarriage.isMXF(atPath: path))
        XCTAssertEqual(tracks.count, 1)
        XCTAssertEqual(project.subtitleSources.first?.sourceAssetPath, path)
    }

    // MARK: The decision

    func testAnInterOpXMLIntoAnInterOpPackageIsWrittenFromItsParsedTrack() throws {
        let (project, tracks) = try importedProject(try writePackage(standard: .interop))
        guard case .importedTrack(let id, _, let converted) = decision(project, tracks, standard: .interop) else {
            return XCTFail("the imported subtitle must ship")
        }
        XCTAssertEqual(id, project.subtitleSources[0].id)
        XCTAssertFalse(converted, "InterOp to InterOp crosses no standard")
    }

    func testAnInterOpXMLIntoASMPTEPackageIsConvertedNotShippedAsAnMXF() throws {
        let (project, tracks) = try importedProject(try writePackage(standard: .interop))
        guard case .importedTrack(_, _, let converted) = decision(project, tracks, standard: .smpte) else {
            return XCTFail("an XML is never a passthrough MXF")
        }
        XCTAssertTrue(converted)
    }

    func testASMPTEMXFIntoASMPTEPackageShipsAsItIs() throws {
        let (project, tracks) = try importedProject(try writePackage(standard: .smpte))
        guard case .passthroughMXF(let path) = decision(project, tracks, standard: .smpte) else {
            return XCTFail("a SMPTE subtitle MXF ships verbatim in a SMPTE package")
        }
        XCTAssertTrue(DCPReelSubtitleCarriage.isMXF(atPath: path))
    }

    func testASMPTEMXFIntoAnInterOpPackageIsConverted() throws {
        let (project, tracks) = try importedProject(try writePackage(standard: .smpte))
        guard case .importedTrack(_, _, let converted) = decision(project, tracks, standard: .interop) else {
            return XCTFail("the parsed track is what an InterOp package can carry")
        }
        XCTAssertTrue(converted)
    }

    /// Nothing parsed (an unreadable or encrypted asset), and the file cannot
    /// travel as it is: a refusal that names the asset for what it is.
    func testWithNoParsedTrackTheExportSaysSoBeforehand() throws {
        var (project, _) = try importedProject(try writePackage(standard: .interop))
        project.subtitleSources = []
        XCTAssertEqual(decision(project, [:], standard: .interop),
                       .undeliverable(assetPath: try XCTUnwrap(project.compositions[0].reels[0].subtitle?.filePath),
                                      assetIsMXF: false))

        let plan = try plan(project, [:])
        XCTAssertEqual(plan.blockers.count, 1, "a blocker, not a warning after the fact")
        XCTAssertTrue(plan.blockers[0].contains("InterOp subtitle XML"), plan.blockers[0])
        XCTAssertFalse(plan.blockers[0].contains("MXF"), "the asset is an XML and is called one")
    }

    /// A source whose cues are not in memory cannot be written.
    func testAParsedSourceWithoutLoadedCuesIsNotEnough() throws {
        let (project, _) = try importedProject(try writePackage(standard: .interop))
        guard case .undeliverable = decision(project, [:], standard: .interop) else {
            return XCTFail("no cues, no subtitle")
        }
    }

    /// A project saved before `sourceAssetPath` existed: a single-reel
    /// composition still finds its one imported source; two candidates is a
    /// guess, and a guess is refused.
    func testAnOlderProjectFallsBackToTheCompositionsOnlySource() throws {
        var (project, tracks) = try importedProject(try writePackage(standard: .interop))
        project.subtitleSources[0].sourceAssetPath = nil
        guard case .importedTrack = decision(project, tracks, standard: .interop) else {
            return XCTFail("the composition's one imported source is the reel's")
        }
        var twin = project.subtitleSources[0]
        twin.id = UUID()
        project.subtitleSources.append(twin)
        tracks[twin.id] = track()
        guard case .undeliverable = decision(project, tracks, standard: .interop) else {
            return XCTFail("two candidates is a guess")
        }
    }

    /// Two CPLs of one package naming the same subtitle asset: the reader
    /// parses it once per CPL, so two sources record the one path. Each reel
    /// is written from its OWN CPL's source — the one the viewer draws there.
    ///
    /// The first match used to take both. That was invisible while the two
    /// were copies of each other; reformatting the first CPL's subtitle then
    /// wrote the second CPL from the reformatted cues too, with the tab and
    /// the viewer showing it untouched.
    func testTwoCPLsNamingOneFileAreEachWrittenFromTheirOwnSource() throws {
        func embedded(for composition: DCPComposition?, readFrom path: String) -> DCPSubtitleSource {
            let id = UUID()
            return DCPSubtitleSource(
                id: id, name: "FR", language: "fr",
                origin: .embedded(entry: DCPProjectArchive.embeddedEntry(for: id)),
                binding: .compositionTime, cachedCueCount: 1,
                compositionID: composition?.uuid, sourceAssetPath: path)
        }
        // No such file: an MXF is then told by its extension.
        for path in ["/pkg/sub.xml", "/pkg/sub.mxf"] {
            func cpl(_ title: String) -> DCPComposition {
                var reel = DCPReel(uuid: UUID())
                reel.subtitle = DCPAssetRef(kind: .subtitle, editRateNum: 24, intrinsicDuration: 240,
                                            duration: 240, filePath: path)
                return DCPComposition(uuid: UUID(), standard: .smpte, title: title,
                                      editRateNum: 24, editRateDen: 1, reels: [reel])
            }
            // A third CPL with no source of its own — a duplicate made in the
            // app — keeps the old answer: the first source read from the file.
            let ov = cpl("OV"), vf = cpl("VF"), copy = cpl("VF copy")
            let a = embedded(for: ov, readFrom: path)
            // The same file spelled another way is the same file.
            let b = embedded(for: vf, readFrom: "/pkg/../pkg/" + (path as NSString).lastPathComponent)
            let store = DCPProjectStore(
                project: DCPProject(title: "P", compositions: [ov, vf, copy], subtitleSources: [a, b]),
                tracks: [a.id: track("OV"), b.id: track("VF")])

            func decision(_ index: Int, _ standard: DCPStandard) -> DCPReelSubtitleCarriage.Decision {
                let composition = store.project.compositions[index]
                return DCPReelSubtitleCarriage.decide(reel: composition.reels[0], of: composition,
                                                      in: store.project, standard: standard,
                                                      loadedTrackIDs: Set(store.allTracks().keys))
            }
            let isMXF = path.hasSuffix(".mxf")
            // An MXF into SMPTE never asks: it ships as it is.
            let asked: [DCPStandard] = isMXF ? [.interop] : [.interop, .smpte]
            for standard in asked {
                let converted = isMXF || standard == .smpte
                XCTAssertEqual(decision(0, standard), .importedTrack(a.id, assetPath: path, converted: converted),
                               "\(path) as \(standard)")
                XCTAssertEqual(decision(1, standard), .importedTrack(b.id, assetPath: path, converted: converted),
                               "\(path) as \(standard): the second CPL has its own")
                XCTAssertEqual(decision(2, standard), .importedTrack(a.id, assetPath: path, converted: converted),
                               "\(path) as \(standard): none of its own, the first as before")
            }

            // What a reformat of the first CPL's subtitle does to its reel.
            store.assign(sourceID: a.id, toReel: 0, of: ov.uuid)
            for standard in [DCPStandard.interop, .smpte] {
                XCTAssertEqual(decision(0, standard), .projectTrack(a.id), "\(path) as \(standard)")
            }
            for standard in asked {
                XCTAssertEqual(decision(1, standard),
                               .importedTrack(b.id, assetPath: path, converted: isMXF || standard == .smpte),
                               "\(path) as \(standard): still its own, not the one taken over")
            }
            if isMXF {
                XCTAssertEqual(decision(1, .smpte), .passthroughMXF(path: path))
            }
        }
    }

    func testProjectTracksAndEmptySlotsAreUnchanged() {
        let id = UUID()
        var reel = DCPReel(uuid: UUID())
        let composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "Film",
                                         editRateNum: 24, editRateDen: 1, reels: [reel])
        let project = DCPProject(title: "P", compositions: [composition])
        XCTAssertEqual(DCPReelSubtitleCarriage.decide(reel: reel, of: composition, in: project,
                                                      standard: .interop, loadedTrackIDs: []), .absent)
        reel.subtitle = .projectSubtitle(trackID: id, editRateNum: 24, duration: 240)
        XCTAssertEqual(DCPReelSubtitleCarriage.decide(reel: reel, of: composition, in: project,
                                                      standard: .interop, loadedTrackIDs: []),
                       .projectTrack(id))
    }

    // MARK: The package that comes out

    /// The reported defect, end to end: import an InterOp package with a
    /// subtitle, export it as it stands, read the export back.
    func testAnImportedInterOpSubtitleSurvivesADefaultExport() throws {
        let source = try writePackage(standard: .interop)
        let (project, tracks) = try importedProject(source)
        let plan = try plan(project, tracks)
        XCTAssertTrue(plan.blockers.isEmpty, "\(plan.blockers)")
        XCTAssertFalse(plan.request.versions[0].reels[0].isAbsent)
        XCTAssertNil(plan.request.versions[0].reels[0].passthroughMXF)
        // Same standard: nothing to announce.
        XCTAssertFalse(plan.warnings.contains { $0.contains("written again") }, "\(plan.warnings)")

        let written = try DCPPackageWriter.write(plan.request, into: root.appendingPathComponent("out"))
        XCTAssertFalse(written.warnings.contains { $0.contains("skipped") }, "\(written.warnings)")

        let back = try DCPPackageReader.read(packageURL: written.packageURL)
        let slot = try XCTUnwrap(back.composition.reels.first?.subtitle, "the export lost its MainSubtitle")
        XCTAssertEqual((try XCTUnwrap(slot.filePath) as NSString).pathExtension, "xml")
        XCTAssertEqual(back.tracks.first?.subtitles.map(\.plainText), ["Bonjour"])
        XCTAssertEqual(back.tracks.first?.subtitles.first?.startTime.seconds ?? -1, 1, accuracy: 0.05)
    }

    /// The font an InterOp subtitle arrived with travels with it.
    func testTheImportedInterOpFontIsOfferedToTheWriter() throws {
        let source = try writePackage(standard: .interop)
        let (project, tracks) = try importedProject(source)
        let path = try XCTUnwrap(project.compositions[0].reels[0].subtitle?.filePath)
        let folder = URL(fileURLWithPath: path).deletingLastPathComponent()
        let fonts = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { ["ttf", "otf"].contains(($0 as NSString).pathExtension.lowercased()) }
        try XCTSkipIf(fonts.isEmpty, "the writer embedded no font on this machine")
        let expected = try Data(contentsOf: folder.appendingPathComponent(fonts[0]))
        XCTAssertEqual(DCPReelSubtitleCarriage.ownFont(forAssetAt: path), expected)
        XCTAssertEqual(try plan(project, tracks).request.versions[0].reels[0].fontData, expected)
    }

    /// The planner dropped every imported subtitle without a word — a SMPTE
    /// one included. It now hands the MXF to the writer.
    func testAnImportedSMPTESubtitleIsPassedThroughByThePlanner() throws {
        let (project, tracks) = try importedProject(try writePackage(standard: .smpte))
        let plan = try plan(project, tracks)
        XCTAssertNotNil(plan.request.versions[0].reels[0].passthroughMXF)
        XCTAssertTrue(plan.blockers.isEmpty)
    }

    /// Crossing standards converts through the parsed track and says so.
    func testASMPTEImportExportedAsInterOpIsConvertedAndAnnounced() throws {
        var (project, tracks) = try importedProject(try writePackage(standard: .smpte))
        project.standard = .interop
        let plan = try plan(project, tracks)
        XCTAssertTrue(plan.blockers.isEmpty, "\(plan.blockers)")
        XCTAssertNil(plan.request.versions[0].reels[0].passthroughMXF)
        XCTAssertFalse(plan.request.versions[0].reels[0].isAbsent)
        XCTAssertEqual(plan.warnings.filter { $0.contains("SMPTE subtitle MXF") }.count, 1, "\(plan.warnings)")

        let written = try DCPPackageWriter.write(plan.request, into: root.appendingPathComponent("out"))
        let back = try DCPPackageReader.read(packageURL: written.packageURL)
        XCTAssertNotNil(back.composition.reels.first?.subtitle)
        XCTAssertEqual(back.tracks.first?.subtitles.map(\.plainText), ["Bonjour"])
    }
}
