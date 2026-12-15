import XCTest
import AlphaSubDCPRead
import AlphaSubDCPWrite
@testable import AlphaDCPKit

/// #14: what the tracks already determine is stated without anyone typing
/// it, and nothing typed or imported is replaced by it.
final class SoundStatementTests: XCTestCase {

    private func statement(_ edit: (inout DCPProject) -> Void = { _ in },
                           channels: Int? = nil, rate: Int? = nil) -> DCPSoundStatement {
        var project = DCPProject(title: "ExampleFilm")
        edit(&project)
        return DCPSoundStatement.resolve(project: project, metadata: project.cplMetadata,
                                         inputs: DCPSoundInputs(measuredChannels: channels,
                                                                measuredSampleRateHz: rate))
    }

    func testTheSoundTrackFileFillsWhatNobodyStated() {
        let s = statement(channels: 6, rate: 96000)
        XCTAssertEqual(s.configuration, "51/L,R,C,LFE,Ls,Rs")
        XCTAssertEqual(s.configurationOrigin, .soundTrackFile)
        XCTAssertEqual(s.sampleRateHz, 96000)
        XCTAssertEqual(s.sampleRateOrigin, .soundTrackFile)
    }

    /// A typed or imported sample rate stays; the configuration follows the
    /// file, as the export already did, because the CPL has to describe it.
    func testAStatedSampleRateIsKeptAndTheConfigurationFollowsTheFile() {
        let s = statement({ $0.cplMetadata.mainSoundSampleRateHz = 48000
                            $0.cplMetadata.mainSoundConfiguration = "20/L,R" },
                          channels: 8, rate: 96000)
        XCTAssertEqual(s.sampleRateHz, 48000)
        XCTAssertEqual(s.sampleRateOrigin, .stated)
        XCTAssertEqual(s.configuration, "71/L,R,C,LFE,Lss,Rss,Lrs,Rrs")
    }

    func testWithoutAFileTheStatedValuesStand() {
        let s = statement({ $0.cplMetadata.mainSoundConfiguration = "20/L,R" })
        XCTAssertEqual(s.configuration, "20/L,R")
        XCTAssertEqual(s.configurationOrigin, .stated)
        XCTAssertEqual(s.sampleRateHz, 48000)
        XCTAssertEqual(s.sampleRateOrigin, .unstated)
    }

    func testNothingStatedAndNothingReadLeavesTheConfigurationOut() {
        let s = statement()
        XCTAssertNil(s.configuration)
        XCTAssertEqual(s.configurationOrigin, .unstated)
    }

    /// Update DCP writes the statement: a 96 kHz track file is no longer
    /// declared 48000 because nobody typed the rate.
    func testAnUpdateWritesTheSampleRateTheFileRunsAt() {
        let composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "ExampleFilm",
                                         editRateNum: 24, editRateDen: 1,
                                         reels: [DCPReel(uuid: UUID())])
        var project = DCPProject(title: "ExampleFilm", compositions: [composition])
        project.cplMetadata.mainPictureStoredWidth = 1998
        project.cplMetadata.mainPictureStoredHeight = 1080
        func xml(_ project: DCPProject) -> String {
            let request = DCPExportPlanner.updateRequest(project: project, composition: composition,
                                                         soundChannels: 6, soundSampleRateHz: 96000)
            return DCPPackageWriter.buildCPL(request: request, cplName: composition.title,
                                             cplUUID: composition.uuid, subtitleRefs: [nil],
                                             firstReelDuration: 240,
                                             reelUUIDs: composition.reels.map(\.uuid))
        }
        XCTAssertTrue(xml(project).contains("<meta:MainSoundSampleRate>96000 1</meta:MainSoundSampleRate>"))
        XCTAssertTrue(xml(project).contains("<meta:MainSoundConfiguration>51/L,R,C,LFE,Ls,Rs</meta:MainSoundConfiguration>"))
        project.cplMetadata.mainSoundSampleRateHz = 48000
        XCTAssertTrue(xml(project).contains("<meta:MainSoundSampleRate>48000 1</meta:MainSoundSampleRate>"),
                      "a rate someone stated is never replaced")
    }

    /// #14: a project saved with the old seeded 48000 keeps writing
    /// it, and the tab is told the file says otherwise.
    func testAnOldSeededRateIsKeptAndTheMismatchIsReported() {
        let s = statement({ $0.cplMetadata.mainSoundSampleRateHz = 48000 }, channels: 6, rate: 96000)
        XCTAssertEqual(s.sampleRateHz, 48000)
        XCTAssertEqual(s.mismatchedFileSampleRateHz, 96000)
        XCTAssertNil(statement({ $0.cplMetadata.mainSoundSampleRateHz = 96000 }, channels: 6, rate: 96000)
            .mismatchedFileSampleRateHz)
    }

    /// A new project no longer states a rate, so its 96 kHz file is written
    /// as 96000 (the defaults used to seed 48000, which then outranked it).
    func testANewProjectFollowsTheFilesRate() {
        let fresh = DCPMetadataDefaults(contentKind: "feature").newProjectMetadata()
        XCTAssertNil(fresh.mainSoundSampleRateHz)
        let filled = DCPMetadataDefaults(contentKind: "feature").fillingEmptyFields(of: DCPCPLMetadata())
        XCTAssertNil(filled.mainSoundSampleRateHz)
        let s = statement({ $0.cplMetadata = fresh }, channels: 6, rate: 96000)
        XCTAssertEqual(s.sampleRateHz, 96000)
        XCTAssertEqual(s.sampleRateOrigin, .soundTrackFile)
    }

    /// 5.1 + HI/VI (or SDDS) in an 8-channel file describes
    /// it; it is written as stated and nothing warns.
    func testAnEightChannelLayoutThatDescribesTheFileStands() {
        let hiVI = "51/L,R,C,LFE,Ls,Rs,HI,VIN"
        let s = statement({ $0.cplMetadata.mainSoundConfiguration = hiVI }, channels: 8)
        XCTAssertEqual(s.configuration, hiVI)
        XCTAssertEqual(s.configurationOrigin, .stated)
        XCTAssertNil(s.overriddenConfiguration)
        let wrong = statement({ $0.cplMetadata.mainSoundConfiguration = "20/L,R" }, channels: 8)
        XCTAssertEqual(wrong.overriddenConfiguration, "20/L,R")
    }

    /// The silent track an export adds is what the package carries, over a
    /// stated layout of another width; it counts only when given.
    func testTheSilentTrackIsMeasuredLikeAFile() {
        var project = DCPProject(title: "ExampleFilm")
        project.cplMetadata.mainSoundConfiguration = "51/L,R,C,LFE,Ls,Rs"
        let s = DCPSoundStatement.resolve(project: project, metadata: project.cplMetadata,
                                          inputs: DCPSoundInputs(silentTrackChannels: 2))
        XCTAssertEqual(s.configuration, "20/L,R")
        XCTAssertEqual(s.configurationOrigin, .silentTrack)
    }

    /// One file for every reader: the first reel that has one.
    func testEveryReaderProbesTheFirstReelThatHasASoundFile() {
        var withSound = DCPReel(uuid: UUID())
        var sound = DCPAssetRef(kind: .sound, editRateNum: 24, intrinsicDuration: 240, duration: 240)
        sound.filePath = "/essence/ExampleFilm_snd.mxf"
        withSound.sound = sound
        let composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "ExampleFilm",
                                         reels: [DCPReel(uuid: UUID()), withSound])
        XCTAssertEqual(DCPSoundInputs.soundFilePath(of: composition), "/essence/ExampleFilm_snd.mxf")
    }

    /// compositionMetadata — what the panel, Update DCP and the planner all
    /// call — writes the statement.
    func testCompositionMetadataWritesTheStatement() {
        let composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "ExampleFilm",
                                         reels: [DCPReel(uuid: UUID())])
        let project = DCPProject(title: "ExampleFilm", compositions: [composition])
        let written = DCPExportPlanner.compositionMetadata(
            from: project, composition: composition, packageName: "ExampleFilm",
            sound: DCPSoundInputs(measuredChannels: 8, measuredSampleRateHz: 96000))
        XCTAssertEqual(written.mainSoundConfig, "71/L,R,C,LFE,Lss,Rss,Lrs,Rrs")
        XCTAssertEqual(written.mainSoundSampleRateHz, 96000)
    }

    /// A layout padded to the file's width describes it — the
    /// dashes are channels of the file.
    func testAPaddedLayoutStands() {
        let padded = "51/L,R,C,LFE,Ls,Rs,-,-"
        XCTAssertEqual(DCPSoundStatement.slotCount(padded), 8)
        let s = statement({ $0.cplMetadata.mainSoundConfiguration = padded }, channels: 8)
        XCTAssertEqual(s.configuration, padded)
        XCTAssertNil(s.overriddenConfiguration)
    }

    /// The Metadata tab offers only what the file allows, so a choice is
    /// never refused and a stated layout never lost to one.
    func testOnlyLayoutsOfTheFilesWidthAreOffered() {
        XCTAssertTrue(DCPSoundStatement.describes("71/L,R,C,LFE,Lc,Rc,Ls,Rs", channels: 8), "SDDS")
        XCTAssertFalse(DCPSoundStatement.describes("51/L,R,C,LFE,Ls,Rs", channels: 8))
        XCTAssertTrue(DCPSoundStatement.describes("51/L,R,C,LFE,Ls,Rs", channels: nil), "no file, everything")
    }

    /// The planner adds silence only to a composition with no
    /// sound, as the export panel does, so it does not state the silent
    /// track's layout over a real file's.
    func testThePlannerStatesNoSilentTrackForACompositionWithSound() throws {
        var reel = DCPReel(uuid: UUID())
        reel.picture = DCPAssetRef(kind: .picture, editRateNum: 24, editRateDen: 1,
                                   intrinsicDuration: 240, duration: 240)
        var sound = DCPAssetRef(kind: .sound, editRateNum: 24, editRateDen: 1,
                                intrinsicDuration: 240, duration: 240)
        sound.filePath = "/essence/ExampleFilm_snd.mxf"
        reel.sound = sound
        let composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "ExampleFilm",
                                         editRateNum: 24, editRateDen: 1, reels: [reel])
        var project = DCPProject(title: "ExampleFilm", compositions: [composition])
        project.packaging.addSilentAudio = true
        project.packaging.silentChannels = 2
        project.cplMetadata.mainSoundConfiguration = "51/L,R,C,LFE,Ls,Rs"
        guard case .success(let plan) = DCPExportPlanner.plan(project: project, tracks: [:],
                                                              packageName: "ExampleFilm")
        else { return XCTFail("no plan") }
        XCTAssertEqual(plan.request.metadata?.mainSoundConfig, "51/L,R,C,LFE,Ls,Rs")
        XCTAssertFalse(DCPSoundInputs.addsSilentTrack(to: composition))
    }
}
