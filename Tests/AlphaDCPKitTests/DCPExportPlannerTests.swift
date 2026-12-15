import XCTest
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaSubDCPNaming
@testable import AlphaDCPKit

/// `DCPExportPlanner` turns a `DCPProject` into a `DCPPackageWriter.Request`
/// without touching disk. These tests pin the mappings whose failure is
/// silent in a real package: the positional reel list (a short array shifts
/// every later reel's subtitles), the verbatim style projection (the
/// `MigrationByteIdentityTests` gate protects the same bytes), and the
/// passthrough of pre-wrapped MXF sources.
final class DCPExportPlannerTests: XCTestCase {

    // MARK: Fixtures

    private func makeTrack(id: UUID = UUID(),
                           cues: [(start: Double, end: Double, text: String)] = [(1, 3, "Bonjour")]) -> Track {
        var track = Track(id: id, name: "FR", language: "fr")
        track.subtitles = cues.map {
            Subtitle(startTime: Timecode(totalFrames: Int64(($0.start * 24).rounded()), frameRate: .fps24),
                     endTime: Timecode(totalFrames: Int64(($0.end * 24).rounded()), frameRate: .fps24),
                     textBlocks: [TextBlock(plainText: $0.text)])
        }
        return track
    }

    /// The rate is a parameter because a reel's essence has to agree with the
    /// composition holding it — `DCPExportPlanner.frameRateMismatches` refuses
    /// an export where it does not, so a fixture that disagrees is not a
    /// package that could exist.
    private func makeReel(duration: Int = 240, sourceID: UUID? = nil,
                          editRateNum: Int = 24, editRateDen: Int = 1) -> DCPReel {
        var reel = DCPReel(uuid: UUID())
        reel.picture = DCPAssetRef(kind: .picture, editRateNum: editRateNum,
                                   editRateDen: editRateDen,
                                   intrinsicDuration: duration, duration: duration)
        if let sourceID {
            reel.subtitle = .projectSubtitle(trackID: sourceID, editRateNum: editRateNum,
                                             duration: duration, language: "fr")
        }
        return reel
    }

    private func makeComposition(title: String = "Film",
                                 editRateNum: Int = 24, editRateDen: Int = 1,
                                 reels: [DCPReel]) -> DCPComposition {
        DCPComposition(uuid: UUID(), standard: .smpte, title: title,
                       editRateNum: editRateNum, editRateDen: editRateDen,
                       reels: reels)
    }

    private func makeSource(id: UUID = UUID(), name: String = "FR",
                            origin: DCPSubtitleSource.Origin? = nil,
                            binding: DCPSubtitleSource.Binding = .compositionTime,
                            style: DCPSubtitleStyle = .init()) -> DCPSubtitleSource {
        DCPSubtitleSource(id: id, name: name, language: "fr",
                          origin: origin ?? .embedded(entry: "subtitles/\(id.uuidString).json"),
                          binding: binding, style: style)
    }

    private func planned(_ result: Result<DCPExportPlanner.Plan, DCPExportPlanner.PlanError>,
                         file: StaticString = #filePath, line: UInt = #line) throws -> DCPExportPlanner.Plan {
        switch result {
        case .success(let plan): return plan
        case .failure(let error):
            XCTFail("expected a plan, got \(error)", file: file, line: line)
            throw error
        }
    }

    // MARK: Fatal errors

    func testEmptyProjectIsNoCompositions() {
        let result = DCPExportPlanner.plan(project: DCPProject(title: "Empty"),
                                           tracks: [:], packageName: "PKG")
        guard case .failure(.noCompositions) = result else {
            return XCTFail("expected .noCompositions, got \(result)")
        }
    }

    func testCompositionWithNoReelsIsAnError() {
        let project = DCPProject(title: "Film",
                                 compositions: [makeComposition(reels: [])])
        let result = DCPExportPlanner.plan(project: project, tracks: [:], packageName: "PKG")
        guard case .failure(.compositionHasNoReels(index: 0)) = result else {
            return XCTFail("expected .compositionHasNoReels, got \(result)")
        }
    }

    // MARK: The positional reel list

    func testOneReelSubtitlesPerReelIncludingGaps() throws {
        let source = makeSource()
        let comp = makeComposition(reels: [makeReel(), makeReel(sourceID: source.id), makeReel()])
        let project = DCPProject(title: "Film", compositions: [comp], subtitleSources: [source])

        let plan = try planned(DCPExportPlanner.plan(project: project,
                                                     tracks: [source.id: makeTrack(id: source.id)],
                                                     packageName: "PKG"))

        let reels = plan.request.versions[0].reels
        XCTAssertEqual(reels.count, 3, "one ReelSubtitles per reel, gaps included")
        XCTAssertTrue(reels[0].isAbsent)
        XCTAssertFalse(reels[1].isAbsent)
        XCTAssertTrue(reels[2].isAbsent)
    }

    func testSourceOnSecondReelOnlyLandsOnSecondSlot() throws {
        let comp = makeComposition(reels: [makeReel(), makeReel()])
        let source = makeSource(binding: .reelLocal(compositionID: comp.uuid, reelIndex: 1))
        var project = DCPProject(title: "Film", compositions: [comp], subtitleSources: [source])
        project.compositions[0].reels[1].subtitle = .projectSubtitle(
            trackID: source.id, editRateNum: 24, duration: 240, language: "fr")

        let plan = try planned(DCPExportPlanner.plan(project: project,
                                                     tracks: [source.id: makeTrack(id: source.id)],
                                                     packageName: "PKG"))

        let reels = plan.request.versions[0].reels
        XCTAssertEqual(reels[1].track.subtitles.first?.plainText, "Bonjour")
        XCTAssertTrue(reels[0].isAbsent,
                      "a short array would shift reel 2's subtitles onto reel 1")
    }

    // MARK: The style adapter (the MigrationByteIdentity gate)

    func testStyleValuesReachThePlannedTrackVerbatim() throws {
        // "1.50" is the settings sheet's spelling; the exporter's fallback is
        // "1.5". Any reformatting on the way through changes the emitted XML.
        let style = DCPSubtitleStyle(raw: [DCPSubtitleStyle.Key.effectSize: "1.50",
                                           DCPSubtitleStyle.Key.size: "42"])
        let source = makeSource(style: style)
        let comp = makeComposition(reels: [makeReel(sourceID: source.id)])
        let project = DCPProject(title: "Film", compositions: [comp], subtitleSources: [source])

        let plan = try planned(DCPExportPlanner.plan(project: project,
                                                     tracks: [source.id: makeTrack(id: source.id)],
                                                     packageName: "PKG"))

        let metadata = plan.request.versions[0].reels[0].track.metadata
        XCTAssertEqual(metadata["dcp_font_effectSize"], "1.50", "must not be reformatted to 1.5")
        XCTAssertEqual(metadata["dcp_font_size"], "42")
    }

    func testStyleRemovesKeysItDoesNotOwn() throws {
        // A stale key on the in-memory track must not leak past the adapter:
        // the style is the single source of truth for the dcp_* keys.
        var track = makeTrack()
        track.metadata["dcp_font_size"] = "99"
        let source = makeSource()   // empty style
        let comp = makeComposition(reels: [makeReel(sourceID: source.id)])
        let project = DCPProject(title: "Film", compositions: [comp], subtitleSources: [source])

        let plan = try planned(DCPExportPlanner.plan(project: project,
                                                     tracks: [source.id: track],
                                                     packageName: "PKG"))

        XCTAssertNil(plan.request.versions[0].reels[0].track.metadata["dcp_font_size"])
    }

    // MARK: Passthrough MXF

    func testMXFSourceBecomesPassthrough() throws {
        let source = makeSource(origin: .mxf(path: "/tmp/reel1_sub.mxf"))
        let reel = makeReel(duration: 480, sourceID: source.id)
        let slotUUID = try XCTUnwrap(reel.subtitle?.uuid)
        let comp = makeComposition(reels: [reel])
        let project = DCPProject(title: "Film", compositions: [comp], subtitleSources: [source])

        let plan = try planned(DCPExportPlanner.plan(project: project, tracks: [:],
                                                     packageName: "PKG"))

        let planned = plan.request.versions[0].reels[0]
        XCTAssertEqual(planned.passthroughMXF, URL(fileURLWithPath: "/tmp/reel1_sub.mxf"))
        XCTAssertEqual(planned.passthroughAssetUUID, slotUUID,
                       "the CPL <Id> must match the MXF's internal asset UUID")
        XCTAssertEqual(planned.passthroughDuration, 480)
        XCTAssertFalse(planned.isAbsent)
    }

    func testMXFSourceIsNeverReEmittedFromCues() throws {
        // Even when cue content is somehow present for the source, a wrapped
        // MXF must ship verbatim — re-encoding it is a silent alteration.
        let source = makeSource(origin: .mxf(path: "/tmp/reel1_sub.mxf"))
        let comp = makeComposition(reels: [makeReel(sourceID: source.id)])
        let project = DCPProject(title: "Film", compositions: [comp], subtitleSources: [source])

        let plan = try planned(DCPExportPlanner.plan(project: project,
                                                     tracks: [source.id: makeTrack(id: source.id)],
                                                     packageName: "PKG"))

        let planned = plan.request.versions[0].reels[0]
        XCTAssertNotNil(planned.passthroughMXF)
        XCTAssertTrue(planned.track.subtitles.isEmpty)
    }

    // MARK: Composition-time slicing (rule 5)

    func testCompositionTimeSourceIsSlicedPerReelAndRebased() throws {
        // Two 10-second reels (240 edit units @ 24 fps). Cue times are
        // composition-relative, so reel 2's cue at 12–14 s becomes 2–4 s local.
        let source = makeSource(binding: .compositionTime)
        let comp = makeComposition(reels: [makeReel(sourceID: source.id),
                                           makeReel(sourceID: source.id)])
        let project = DCPProject(title: "Film", compositions: [comp], subtitleSources: [source])
        let track = makeTrack(id: source.id, cues: [(1, 3, "first"), (12, 14, "second")])

        let plan = try planned(DCPExportPlanner.plan(project: project,
                                                     tracks: [source.id: track],
                                                     packageName: "PKG"))

        let reels = plan.request.versions[0].reels
        XCTAssertEqual(reels[0].track.subtitles.map(\.plainText), ["first"])
        XCTAssertEqual(reels[1].track.subtitles.map(\.plainText), ["second"])
        XCTAssertEqual(reels[1].track.subtitles[0].startTime.seconds, 2.0, accuracy: 0.001,
                       "cue times must be rebased to the reel start")
        XCTAssertEqual(reels[1].track.subtitles[0].endTime.seconds, 4.0, accuracy: 0.001)
    }

    func testReelLocalSourceIsNotSliced() throws {
        let comp = makeComposition(reels: [makeReel(), makeReel()])
        let source = makeSource(binding: .reelLocal(compositionID: comp.uuid, reelIndex: 1))
        var project = DCPProject(title: "Film", compositions: [comp], subtitleSources: [source])
        project.compositions[0].reels[1].subtitle = .projectSubtitle(
            trackID: source.id, editRateNum: 24, duration: 240, language: "fr")

        let plan = try planned(DCPExportPlanner.plan(project: project,
                                                     tracks: [source.id: makeTrack(id: source.id)],
                                                     packageName: "PKG"))

        let reel = plan.request.versions[0].reels[1]
        XCTAssertEqual(reel.track.subtitles.first?.plainText, "Bonjour")
        XCTAssertEqual(reel.track.subtitles.first?.startTime.seconds ?? -1, 1.0, accuracy: 0.001,
                       "reel-local cues are already relative to the reel start")
    }

    // MARK: Warnings — non-fatal problems

    func testDanglingSourceTrackIDWarnsAndDoesNotCrash() throws {
        var reel = makeReel()
        reel.subtitle = .projectSubtitle(trackID: UUID(), editRateNum: 24, duration: 240)
        let comp = makeComposition(reels: [reel])
        let project = DCPProject(title: "Film", compositions: [comp])

        let plan = try planned(DCPExportPlanner.plan(project: project, tracks: [:],
                                                     packageName: "PKG"))

        XCTAssertTrue(plan.request.versions[0].reels[0].isAbsent)
        XCTAssertTrue(plan.warnings.contains { $0.contains("no longer exists") },
                      "got \(plan.warnings)")
    }

    func testReelWithoutSubtitleWarnsWhenOtherReelsHaveOne() throws {
        let source = makeSource()
        let comp = makeComposition(reels: [makeReel(sourceID: source.id), makeReel()])
        let project = DCPProject(title: "Film", compositions: [comp], subtitleSources: [source])

        let plan = try planned(DCPExportPlanner.plan(project: project,
                                                     tracks: [source.id: makeTrack(id: source.id)],
                                                     packageName: "PKG"))

        XCTAssertTrue(plan.warnings.contains { $0.contains("reel 2 has no subtitle") },
                      "got \(plan.warnings)")
    }

    /// A composition with no subtitles is an ORDINARY deliverable — the
    /// picture-and-sound OV, the "XX" version of a multi-language set — and
    /// warning about it every time trains people to ignore the findings strip,
    /// which is where the real problems appear. It used to warn; it must not.
    func testCompositionWithNoSubtitlesAtAllIsNotAWarning() throws {
        let comp = makeComposition(reels: [makeReel(), makeReel()])
        let project = DCPProject(title: "Film", compositions: [comp])

        let plan = try planned(DCPExportPlanner.plan(project: project, tracks: [:],
                                                     packageName: "PKG"))

        XCTAssertTrue(plan.request.versions[0].reels.allSatisfy(\.isAbsent))
        XCTAssertFalse(plan.warnings.contains { $0.contains("no subtitles on any reel") },
                       "got \(plan.warnings)")
    }

    /// The false alarm this replaced: an imported package's subtitles ship
    /// verbatim and therefore have no `sourceTrackID`, which made every reel
    /// look "absent" and produced "this CPL carries no MainSubtitle" about a
    /// package whose every reel plainly had one. A findings strip that says
    /// false things is one people stop reading.
    func testImportedPassthroughSubtitlesDoNotWarn() throws {
        var reelA = makeReel()
        var reelB = makeReel()
        reelA.subtitle = DCPAssetRef(uuid: UUID(), kind: .subtitle,
                                     editRateNum: 24, editRateDen: 1,
                                     intrinsicDuration: 240, entryPoint: 0, duration: 240)
        reelA.subtitle?.filePath = "/tmp/a_sub.mxf"
        reelB.subtitle = DCPAssetRef(uuid: UUID(), kind: .subtitle,
                                     editRateNum: 24, editRateDen: 1,
                                     intrinsicDuration: 240, entryPoint: 0, duration: 240)
        reelB.subtitle?.filePath = "/tmp/b_sub.mxf"

        let comp = makeComposition(reels: [reelA, reelB])
        let project = DCPProject(title: "Film", compositions: [comp])

        let plan = try planned(DCPExportPlanner.plan(project: project, tracks: [:],
                                                     packageName: "PKG"))

        XCTAssertFalse(plan.warnings.contains { $0.contains("MainSubtitle") },
                       "every reel has a subtitle asset; got \(plan.warnings)")
    }

    /// RDD 52 §8.3.1: MainSubtitle on all reels if on any.
    func testASubtitleOnOnlySomeReelsWarnsPerReel() throws {
        var reelA = makeReel()
        reelA.subtitle = DCPAssetRef(uuid: UUID(), kind: .subtitle,
                                     editRateNum: 24, editRateDen: 1,
                                     intrinsicDuration: 240, entryPoint: 0, duration: 240)
        reelA.subtitle?.filePath = "/tmp/a_sub.mxf"

        let comp = makeComposition(reels: [reelA, makeReel()])
        let project = DCPProject(title: "Film", compositions: [comp])

        let plan = try planned(DCPExportPlanner.plan(project: project, tracks: [:],
                                                     packageName: "PKG"))

        XCTAssertTrue(plan.warnings.contains { $0.contains("§8.3.1") },
                      "got \(plan.warnings)")
    }

    func testSourceWithoutLoadedContentWarns() throws {
        let source = makeSource()
        let comp = makeComposition(reels: [makeReel(sourceID: source.id)])
        let project = DCPProject(title: "Film", compositions: [comp], subtitleSources: [source])

        let plan = try planned(DCPExportPlanner.plan(project: project, tracks: [:],
                                                     packageName: "PKG"))

        XCTAssertTrue(plan.request.versions[0].reels[0].isAbsent)
        XCTAssertTrue(plan.warnings.contains { $0.contains("no loaded content") },
                      "got \(plan.warnings)")
    }

    // MARK: Versions, naming, metadata, packaging

    func testMultiCompositionProducesOneVersionEach() throws {
        let sourceA = makeSource(name: "FR")
        let sourceB = makeSource(name: "NL")
        let compA = makeComposition(title: "Film FR", reels: [makeReel(sourceID: sourceA.id)])
        let compB = makeComposition(title: "Film NL", reels: [makeReel(sourceID: sourceB.id)])
        let project = DCPProject(title: "Film", compositions: [compA, compB],
                                 subtitleSources: [sourceA, sourceB])

        let plan = try planned(DCPExportPlanner.plan(project: project,
                                                     tracks: [sourceA.id: makeTrack(id: sourceA.id),
                                                              sourceB.id: makeTrack(id: sourceB.id)],
                                                     packageName: "PKG"))

        XCTAssertEqual(plan.request.versions.count, 2)
        XCTAssertEqual(plan.request.versions.map(\.cplName), ["Film FR", "Film NL"])
    }

    func testCPLNameOverrideWinsOverCompositionTitle() throws {
        let comp = makeComposition(title: "Film", reels: [makeReel()])
        let project = DCPProject(title: "Film", compositions: [comp],
                                 cplNameOverrides: [comp.uuid: "Custom_CPL_Name"])

        let plan = try planned(DCPExportPlanner.plan(project: project, tracks: [:],
                                                     packageName: "PKG"))

        XCTAssertEqual(plan.request.versions[0].cplName, "Custom_CPL_Name")
    }

    func testCPLMetadataMapsOntoCompositionMetadata() throws {
        var cplMetadata = DCPCPLMetadata(contentTitleText: "My Title",
                                         contentKind: "trailer",
                                         releaseTerritory: "BE",
                                         versionNumber: 3,
                                         distributor: "Dist",
                                         facility: "Fac",
                                         luminanceFootLamberts: 12.5,
                                         mainSoundConfiguration: "51/L,R,C,LFE,Ls,Rs",
                                         mainPictureStoredWidth: 2048,
                                         mainPictureStoredHeight: 1080)
        cplMetadata.chain = "MyChain"
        let comp = makeComposition(reels: [makeReel()])
        let project = DCPProject(title: "Film", compositions: [comp], cplMetadata: cplMetadata)

        let plan = try planned(DCPExportPlanner.plan(project: project, tracks: [:],
                                                     packageName: "PKG"))

        XCTAssertEqual(plan.request.contentKind, "trailer")
        let metadata = try XCTUnwrap(plan.request.metadata)
        XCTAssertEqual(metadata.fullContentTitle, "My Title")
        XCTAssertEqual(metadata.releaseTerritory, "BE")
        XCTAssertEqual(metadata.versionNumber, 3)
        XCTAssertEqual(metadata.chain, "MyChain")
        XCTAssertEqual(metadata.distributor, "Dist")
        XCTAssertEqual(metadata.facility, "Fac")
        XCTAssertEqual(metadata.luminanceFootLamberts, 12.5)
        XCTAssertEqual(metadata.mainSoundConfig, "51/L,R,C,LFE,Ls,Rs")
        XCTAssertEqual(metadata.pictureWidth, 2048)
        XCTAssertEqual(metadata.pictureHeight, 1080)
    }

    func testPackagingMapsOntoMediaModeSilentAudioAndEncrypt() throws {
        let packaging = DCPPackagingOptions(packageType: .ov,
                                            addSilentAudio: true,
                                            silentChannels: 6,
                                            encrypt: true)
        let comp = makeComposition(reels: [makeReel()])
        let project = DCPProject(title: "Film", compositions: [comp], packaging: packaging)

        let plan = try planned(DCPExportPlanner.plan(project: project, tracks: [:],
                                                     packageName: "PKG"))

        XCTAssertEqual(plan.request.mediaMode, .rewrap,
                       "encrypted: rewrapped, as the export window does — never Copy MXF")
        XCTAssertNil(plan.request.sourceComposition, "an OV carries no VF reference")
        XCTAssertEqual(plan.request.silentAudioChannels, 6)
        XCTAssertTrue(plan.request.encrypt)
        XCTAssertEqual(plan.request.metadata?.mainSoundConfig, "51/L,R,C,LFE,Ls,Rs",
                       "the silent asset's config comes from soundConfig(channels:)")
    }

    func testVFPackageTypeReferencesTheSourceComposition() throws {
        let packaging = DCPPackagingOptions(packageType: .vf)
        let comp = makeComposition(reels: [makeReel()])
        let project = DCPProject(title: "Film", compositions: [comp], packaging: packaging)

        let plan = try planned(DCPExportPlanner.plan(project: project, tracks: [:],
                                                     packageName: "PKG"))

        XCTAssertEqual(plan.request.mediaMode, .reference)
        XCTAssertEqual(plan.request.sourceComposition?.uuid, comp.uuid)
    }

    func testFrameRateComesFromTheCompositionEditRate() throws {
        let project25 = DCPProject(title: "Film",
                                   compositions: [makeComposition(editRateNum: 25,
                                                                  reels: [makeReel(editRateNum: 25)])])
        let plan25 = try planned(DCPExportPlanner.plan(project: project25, tracks: [:],
                                                       packageName: "PKG"))
        XCTAssertEqual(plan25.request.frameRate, .fps25)

        let project23976 = DCPProject(title: "Film",
                                      compositions: [makeComposition(editRateNum: 24000,
                                                                     editRateDen: 1001,
                                                                     reels: [makeReel(editRateNum: 24000,
                                                                                      editRateDen: 1001)])])
        let plan23976 = try planned(DCPExportPlanner.plan(project: project23976, tracks: [:],
                                                          packageName: "PKG"))
        XCTAssertEqual(plan23976.request.frameRate, .fps23_976)
    }

    // MARK: Sound labelling, per profile
    //
    // The shape of the package that failed easyDCP after b11: a plain
    // ST 429-2 project, four compositions, 7.1 sound, and no audio routing at
    // all. It asked for MCA labels anyway and paired them with Configuration 4
    // — RDD 52's pairing, which RDD 52's own footnote 4 says is "not specified
    // in the current version of ST 429-2". easyDCP: "Audio Channel Format
    // (Wild Track Format) not supported with MCA Framework."

    func testAPlainSMPTEProjectWithNoRoutingAsksForNoLabelling() throws {
        var project = DCPProject(title: "Film",
                                 compositions: [makeComposition(reels: [makeReel()])])
        project.profile = .smpte422
        XCTAssertNil(project.audioRouting, "the shipped project had none")

        let plan = try planned(DCPExportPlanner.plan(project: project, tracks: [:],
                                                     packageName: "PKG"))

        XCTAssertNil(plan.request.mcaConfig)
        XCTAssertEqual(plan.request.soundChannelConfig, .wildTrack,
                       "unlabelled, and nobody has chosen: a SMPTE package "
                         + "declares Wild Track, which is what Resolve and "
                         + "easyDCP write and the only value ClairMeta's "
                         + "channel-assignment check accepts")
        XCTAssertNil(plan.request.soundChannelContainer,
                     "the 16-slot container is Table 3's, not ST 429-2's")
    }

    /// The default must never reconstruct the b11 pairing. A project with an
    /// MCA routing is labelled, and a labelled plain ST 429-2 file declares
    /// Configuration 6 — never Configuration 4 — however the default would
    /// otherwise fall. Covered end-to-end here because the two halves live in
    /// different types: `DCPProject` picks the default, `DCPAudioRouting`
    /// applies the profile rule, and only the planner runs both.
    func testTheWildTrackDefaultNeverPairsWithMCALabels() throws {
        var project = DCPProject(title: "Film",
                                 compositions: [makeComposition(reels: [makeReel()])])
        project.profile = .smpte422
        project.audioRouting = DCPAudioRouting(soundfieldGroup: .fiveOne, useMCA: true)
        XCTAssertNil(project.packaging.soundChannelAssignmentChoice, "nobody chose")

        let plan = try planned(DCPExportPlanner.plan(project: project, tracks: [:],
                                                     packageName: "PKG"))

        XCTAssertNotNil(plan.request.mcaConfig, "the routing asked for labels")
        XCTAssertEqual(plan.request.soundChannelConfig, .mca,
                       "Configuration 4 next to MCA labels is what easyDCP "
                         + "rejected in 1.0.0b11")
    }

    func testABv21ProjectStillLabelsAndClaimsConfigurationFour() throws {
        var project = DCPProject(title: "Film",
                                 compositions: [makeComposition(reels: [makeReel()])])
        project.profile = .smpteBv21

        let plan = try planned(DCPExportPlanner.plan(project: project, tracks: [:],
                                                     packageName: "PKG"))

        XCTAssertEqual(plan.request.mcaConfig, "auto", "RDD 52 §10.3.2 requires it")
        XCTAssertEqual(plan.request.soundChannelConfig, .wildTrack, "RDD 52 §10.3.1")
        XCTAssertEqual(plan.request.soundChannelContainer, 16)
    }

    func testALabelledPlainSMPTEProjectClaimsTheMCAAssignment() throws {
        var project = DCPProject(title: "Film",
                                 compositions: [makeComposition(reels: [makeReel()])])
        project.profile = .smpte422
        project.audioRouting = DCPAudioRouting(soundfieldGroup: .sevenOneDS, useMCA: true)

        let plan = try planned(DCPExportPlanner.plan(project: project, tracks: [:],
                                                     packageName: "PKG"))

        XCTAssertEqual(plan.request.mcaConfig, "71(L,R,C,LFE,Lss,Rss,Lrs,Rrs)")
        XCTAssertEqual(plan.request.soundChannelConfig, .mca,
                       "ST 429-2 Annex A.2.2 Table A.8, not RDD 52's Configuration 4")
    }

    func testAnInterOpProjectIsNeverLabelledWhateverTheRoutingSays() throws {
        var project = DCPProject(title: "Film",
                                 compositions: [makeComposition(reels: [makeReel()])])
        project.profile = .interop
        project.audioRouting = DCPAudioRouting(soundfieldGroup: .fiveOne, useMCA: true)

        let plan = try planned(DCPExportPlanner.plan(project: project, tracks: [:],
                                                     packageName: "PKG"))

        XCTAssertNil(plan.request.mcaConfig, "ST 377-4 is a SMPTE framework")
        // No ST 429-2 channel assignment either: InterOp carries none by
        // default (asdcp-wrap: "Default is no label (valid for Interop
        // only)"); writing the layout's made ClairMeta warn on every package.
        XCTAssertNil(plan.request.soundChannelConfig)
    }

    func testAnInterOpProjectStillHonoursAnExplicitWildTrack() throws {
        var project = DCPProject(title: "Film",
                                 compositions: [makeComposition(reels: [makeReel()])])
        project.profile = .interop
        project.packaging.soundChannelAssignment = .wildTrack

        let plan = try planned(DCPExportPlanner.plan(project: project, tracks: [:],
                                                     packageName: "PKG"))
        XCTAssertEqual(plan.request.soundChannelConfig, .wildTrack)
    }

    // MARK: Blockers
    //
    // Things a validator calls errors, known from the project alone. They are
    // kept apart from `warnings` because they are shown differently: as an
    // error in the live findings strip, and as a confirmation in front of the
    // export. ClairMeta reporting a subtitle overrun AFTER a package has been
    // written costs a QC pass and a re-export.

    /// The shape that actually overruns, and the one the operator hit:
    ///
    ///   - the reels come from the SOURCE package, so their length is a fact
    ///     the subtitles must fit inside (a subtitle-only OV derives its reel
    ///     length from the cues and cannot overrun — see below), and
    ///   - the subtitle source is `.reelLocal`, whose cues are already in the
    ///     reel's own time base and are therefore exported UNCLIPPED. A
    ///     `.compositionTime` source is sliced to the reel window by
    ///     `ReelMapper`, which trims the overhang away before it can become
    ///     one.
    ///
    /// So: subtitles imported from a multi-reel DCP, edited, and one cue at
    /// the tail of a reel now ending after the picture does.
    private func reelLocalProject(cueEnd: Double, reelDuration: Int = 240)
        -> (DCPProject, [UUID: Track]) {
        let compositionID = UUID()
        let source = makeSource(binding: .reelLocal(compositionID: compositionID, reelIndex: 0))
        let comp = DCPComposition(uuid: compositionID, standard: .smpte, title: "Film",
                                  editRateNum: 24, editRateDen: 1,
                                  reels: [makeReel(duration: reelDuration, sourceID: source.id)])
        var project = DCPProject(title: "Film", compositions: [comp], subtitleSources: [source])
        project.packaging = DCPPackagingOptions(packageType: .vf)
        return (project, [source.id: makeTrack(id: source.id, cues: [(1, cueEnd, "cue")])])
    }

    func testASubtitleRunningPastItsReelIsABlocker() throws {
        // The reel is 240 edit units — 10 s at 24 fps — and the cue ends at 12.
        let (project, tracks) = reelLocalProject(cueEnd: 12)
        let plan = try planned(DCPExportPlanner.plan(project: project, tracks: tracks,
                                                     packageName: "PKG"))

        let blocker = try XCTUnwrap(plan.blockers.first)
        XCTAssertTrue(blocker.contains("reel 1"), blocker)
        XCTAssertTrue(blocker.contains("00:00:12:00"), "the cue's end, as a validator prints it: \(blocker)")
        XCTAssertTrue(blocker.contains("00:00:10:00"), "the reel's end: \(blocker)")
        XCTAssertFalse(plan.warnings.contains(where: { $0.contains("run past") }),
                       "a blocker is not also a warning — it would be reported twice")
    }

    func testACueEndingInsideItsReelIsNotABlocker() throws {
        let (project, tracks) = reelLocalProject(cueEnd: 9)
        let plan = try planned(DCPExportPlanner.plan(project: project, tracks: tracks,
                                                     packageName: "PKG"))
        XCTAssertTrue(plan.blockers.isEmpty, "got \(plan.blockers)")
    }

    /// A subtitle-only OV has no reels of its own: the planner derives each
    /// reel's length from the cues it contains, so there is nothing to run
    /// past and nothing to warn about.
    func testASubtitleOnlyOVCannotOverrun() throws {
        let source = makeSource()
        let comp = makeComposition(reels: [makeReel(duration: 240, sourceID: source.id)])
        let project = DCPProject(title: "Film", compositions: [comp], subtitleSources: [source])
        let plan = try planned(DCPExportPlanner.plan(
            project: project,
            tracks: [source.id: makeTrack(id: source.id, cues: [(1, 99, "long")])],
            packageName: "PKG"))
        XCTAssertTrue(plan.blockers.isEmpty, "got \(plan.blockers)")
    }

    // MARK: Routed audio
    //
    // A routing naming real WAVs used to reach the writer as a WARNING and a
    // silent track: "this build cannot write multichannel PCM sound MXFs".
    // The essence is written now, and the channel list handed to the writer is
    // the same `slots(for:)` the CPL's MainSoundConfiguration comes from —
    // which is the point, because a second derivation of the channel order is
    // how a centre channel ends up in the LFE slot.

    private func routedProject(_ routing: DCPAudioRouting,
                               profile: DCPProfile = .smpte422) -> DCPProject {
        var project = DCPProject(title: "Film",
                                 compositions: [makeComposition(reels: [makeReel()])])
        project.profile = profile
        project.audioRouting = routing
        return project
    }

    private func routing51(sources: [String]) -> DCPAudioRouting {
        var routing = DCPAudioRouting(soundfieldGroup: .fiveOne)
        for (index, path) in sources.enumerated() {
            routing.assignments[index + 1] = DCPChannelAssignment(sourcePath: path)
        }
        return routing
    }

    /// Routing sources never reach the export on their own. They used to be
    /// written into every reel without a sound track file — the opening's
    /// stems on the feature reel too. Import Audio wraps them into a sound
    /// asset the operator places; the export only copies what is on the reels.
    func testARoutingsSourcesNeverReachTheExport() throws {
        let sources = (1...6).map { "/tmp/mix_\($0).wav" }
        let plan = try planned(DCPExportPlanner.plan(project: routedProject(routing51(sources: sources)),
                                                     tracks: [:], packageName: "PKG"))
        XCTAssertNil(plan.request.routedAudio)
        XCTAssertEqual(plan.request.mediaMode, .copy, "nothing left to lay into a new container")
    }

    /// A routing with nothing but silence is not routed audio — it describes
    /// the container "add a silent track" already writes, and asking the
    /// routed writer for it would mean opening no files at all.
    func testARoutingWithNoSourcesDoesNotBecomeRoutedAudio() throws {
        var routing = DCPAudioRouting(soundfieldGroup: .fiveOne)
        routing.assignments[1] = .silence
        let plan = try planned(DCPExportPlanner.plan(project: routedProject(routing),
                                                     tracks: [:], packageName: "PKG"))
        XCTAssertNil(plan.request.routedAudio)
    }

    func testSigningRequestWarnsBecauseThePlannerCarriesNoCertificates() throws {
        let packaging = DCPPackagingOptions(signPackage: true)
        let comp = makeComposition(reels: [makeReel()])
        let project = DCPProject(title: "Film", compositions: [comp], packaging: packaging)

        let plan = try planned(DCPExportPlanner.plan(project: project, tracks: [:],
                                                     packageName: "PKG"))

        XCTAssertNil(plan.request.signer)
        XCTAssertTrue(plan.warnings.contains { $0.contains("signing") },
                      "got \(plan.warnings)")
    }

    // MARK: The one timing rule (what the authoring panel asks too)

    // `subtitleTiming` is the answer to "are this reel's cues already reel-local,
    // or do they have to be sliced out of composition time?". It is public
    // because the authoring panel builds its own Request and used to answer it
    // for itself — from the track's `dcp_reel_local` metadata, while the planner
    // read the source's binding. One project, two Export commands, two
    // differently-timed packages. These tests pin the rule and, above all, its
    // MIRROR: the metadata is not a second opinion.

    private func timing(_ project: DCPProject, sourceID: UUID, reelIndex: Int = 0,
                        warnings: inout [String]) -> DCPExportPlanner.SubtitleTiming {
        DCPExportPlanner.subtitleTiming(forSourceID: sourceID, in: project,
                                        composition: project.compositions[0],
                                        reelIndex: reelIndex, warnings: &warnings)
    }

    func testABoundSourceIsReelLocal() {
        let comp = makeComposition(reels: [makeReel()])
        let source = makeSource(binding: .reelLocal(compositionID: comp.uuid, reelIndex: 0))
        let project = DCPProject(title: "Film", compositions: [comp], subtitleSources: [source])

        var warnings: [String] = []
        XCTAssertEqual(timing(project, sourceID: source.id, warnings: &warnings), .reelLocal)
        XCTAssertTrue(warnings.isEmpty, "got \(warnings)")
    }

    func testAnUnboundSourceIsSliced() {
        let comp = makeComposition(reels: [makeReel()])
        let source = makeSource(binding: .compositionTime)
        let project = DCPProject(title: "Film", compositions: [comp], subtitleSources: [source])

        var warnings: [String] = []
        XCTAssertEqual(timing(project, sourceID: source.id, warnings: &warnings),
                       .sliceFromCompositionTime)
    }

    /// The mirror case, and the reason this function exists. A track can carry
    /// the legacy `dcp_reel_local` stamp — it comes home on every track handed
    /// to AlphaSUB, which is now TOLD the binding — while its source is bound to
    /// composition time. The stamp must not move the export onto the other
    /// path: the binding is decoded from that metadata once, on import, and is
    /// the only spelling afterwards.
    func testAReelLocalStampOnTheTrackDoesNotOverrideACompositionTimeBinding() throws {
        let source = makeSource(binding: .compositionTime)
        let comp = makeComposition(reels: [makeReel(sourceID: source.id),
                                           makeReel(sourceID: source.id)])
        let project = DCPProject(title: "Film", compositions: [comp], subtitleSources: [source])
        var track = makeTrack(id: source.id, cues: [(1, 3, "first"), (12, 14, "second")])
        track.metadata[DCPPackageReader.reelLocalMetadataKey] = "1"
        track.metadata[DCPPackageReader.reelIndexMetadataKey] = "0"
        track.metadata[DCPPackageReader.reelCompositionMetadataKey] = comp.uuid.uuidString

        let plan = try planned(DCPExportPlanner.plan(project: project,
                                                     tracks: [source.id: track],
                                                     packageName: "PKG"))

        let reels = plan.request.versions[0].reels
        XCTAssertEqual(reels[0].track.subtitles.map(\.plainText), ["first"],
                       "still sliced per reel — the stamp is not a second opinion")
        XCTAssertEqual(reels[1].track.subtitles.map(\.plainText), ["second"])
        XCTAssertEqual(reels[1].track.subtitles[0].startTime.seconds, 2.0, accuracy: 0.001)
    }

    /// The reel's own reference wins, because the reel is what the CPL emits.
    /// Retiming on the strength of the disagreeing half would move cues.
    func testABindingNamingAnotherReelWarnsAndStaysReelLocal() {
        let comp = makeComposition(reels: [makeReel(), makeReel()])
        let source = makeSource(binding: .reelLocal(compositionID: comp.uuid, reelIndex: 1))
        let project = DCPProject(title: "Film", compositions: [comp], subtitleSources: [source])

        var warnings: [String] = []
        XCTAssertEqual(timing(project, sourceID: source.id, reelIndex: 0, warnings: &warnings),
                       .reelLocal)
        XCTAssertTrue(warnings.contains { $0.contains("bound to reel 2") }, "got \(warnings)")
    }

    /// A source deleted out from under a reel slices rather than passing
    /// through: cues of unknown provenance clipped to the reel are recoverable,
    /// a whole film's cues emitted into one reel is not.
    func testAnUnknownSourceSlices() {
        let comp = makeComposition(reels: [makeReel()])
        let project = DCPProject(title: "Film", compositions: [comp])

        var warnings: [String] = []
        XCTAssertEqual(timing(project, sourceID: UUID(), warnings: &warnings),
                       .sliceFromCompositionTime)
    }

    // MARK: Markers

    private func markerProject(offsets: [Int], reelDuration: Int = 240)
        -> (DCPProject, DCPComposition) {
        let comp = makeComposition(reels: [makeReel(duration: reelDuration)])
        let set = DCPMarkerSet(compositionID: comp.uuid, reelIndex: 0,
                               markers: offsets.map { DCPMarker(label: .ffoc, offsetEditUnits: $0) })
        return (DCPProject(title: "Film", compositions: [comp], markers: [set]), comp)
    }

    /// ST 429-2 §9.9: no marker Offset may exceed its reel. A marker left past
    /// the end — the reel was trimmed after it was placed — reaches the CPL on
    /// the reel's last frame, with a warning, never out of range.
    func testMarkerPastTheReelEndIsMovedToItsLastFrame() {
        let (project, comp) = markerProject(offsets: [0, 300])
        var warnings: [String] = []
        let sets = DCPExportPlanner.markersForWriting(project: project, composition: comp,
                                                      warnings: &warnings)
        XCTAssertEqual(sets[0]?.markers.map(\.offsetEditUnits), [0, 239])
        XCTAssertEqual(warnings.count, 1, "got \(warnings)")
        XCTAssertTrue(warnings[0].hasPrefix("1 marker"), warnings[0])
    }

    /// The last frame itself is in range (LFOC lives there) and is not news.
    func testMarkersInsideTheReelAreWrittenUntouched() {
        let (project, comp) = markerProject(offsets: [0, 239])
        var warnings: [String] = []
        let sets = DCPExportPlanner.markersForWriting(project: project, composition: comp,
                                                      warnings: &warnings)
        XCTAssertEqual(sets[0]?.markers.map(\.offsetEditUnits), [0, 239])
        XCTAssertTrue(warnings.isEmpty, "got \(warnings)")
    }
}
