import XCTest
import AlphaSubDCPRead
import AlphaSubDCPNaming
@testable import AlphaDCPKit

/// A WAV put on a reel's sound slot: the routing it makes, and the reels the
/// routed sound then reaches. The reel editor refused the WAV and went on
/// saying "none" after Import Audio had routed it, so an operator with one
/// interleaved mix had no way to see that it was in the package at all.
final class RoutedSoundSlotTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RoutedSoundSlotTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    /// `validate()` checks the file exists; nothing here reads the samples.
    private func makeFile(_ name: String) -> String {
        let url = tempDir.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: Data([0]))
        return url.path
    }

    // MARK: The routing a file makes

    func testASixChannelMixBecomesFiveOneInFileOrder() {
        let path = makeFile("ExampleFilm_R709__2048x858.wav")
        let routing = DCPAudioRouting().adding(sourceAt: path, channelCount: 6,
                                               profile: .smpte422, bitDepth: 24,
                                               sampleRateHz: 48000, durationSeconds: 1)
        XCTAssertEqual(routing.soundfieldGroup, .fiveOne)
        XCTAssertEqual((1...6).map { routing.assignments[$0]?.channelInFile }, [1, 2, 3, 4, 5, 6])
        XCTAssertTrue((1...6).allSatisfy { routing.assignments[$0]?.sourcePath == path })
        XCTAssertEqual(routing.assignments[1]?.bitDepth, 24,
                       "the probe travels with the assignment, as the sheet's own browse does")
        XCTAssertTrue(routing.hasAssignedSources)
        XCTAssertEqual(routing.validate(for: .smpte422), [])
        XCTAssertEqual(routing.validate(for: .smpteBv21), [])
        XCTAssertEqual(routing.containerChannels(for: .smpte422).map(\.channelInFile),
                       [1, 2, 3, 4, 5, 6])
    }

    func testTheChannelCountPicksTheGroup() {
        let path = makeFile("mix.wav")
        XCTAssertEqual(DCPAudioRouting().adding(sourceAt: path, channelCount: 2,
                                                profile: .smpte422).soundfieldGroup, .stereo)
        XCTAssertEqual(DCPAudioRouting().adding(sourceAt: path, channelCount: 7,
                                                profile: .smpte422).soundfieldGroup, .sixOne)
        XCTAssertEqual(DCPAudioRouting().adding(sourceAt: path, channelCount: 8,
                                                profile: .smpte422).soundfieldGroup, .sevenOneDS)
        let mono = DCPAudioRouting().adding(sourceAt: path, channelCount: 1, profile: .smpte422)
        XCTAssertEqual(mono.soundfieldGroup, .mono)
        XCTAssertEqual(mono.assignments[3]?.sourcePath, path, "mono content is the centre channel")
    }

    func testAnEightChannelFileKeepsSDDSWhenThatWasChosen() {
        let path = makeFile("mix.wav")
        let routing = DCPAudioRouting(soundfieldGroup: .sevenOneSDDS)
            .adding(sourceAt: path, channelCount: 8, profile: .smpte422)
        XCTAssertEqual(routing.soundfieldGroup, .sevenOneSDDS,
                       "SDDS and DS are both eight channels — the operator's choice stands")
    }

    func testAMixReplacesTheRoutingItIsDroppedOn() {
        let old = makeFile("old_5.1.wav")
        let new = makeFile("new_stereo.wav")
        var routing = DCPAudioRouting(soundfieldGroup: .fiveOne, optionalChannels: [7])
        routing.spread(file: old, channels: 6, startingAt: 1)
        routing = routing.adding(sourceAt: new, channelCount: 2, profile: .smpteBv21)
        XCTAssertFalse(routing.takesAudio(fromPath: old))
        XCTAssertEqual(routing.soundfieldGroup, .stereo)
        XCTAssertEqual(Set(routing.assignments.keys), [1, 2])
        XCTAssertEqual(routing.optionalChannels, [], "a replaced mix takes its optional channels with it")
    }

    func testANamedMonoStemJoinsTheSetInsteadOfReplacingIt() {
        let left = makeFile("Mix_L.wav")
        let centre = makeFile("Mix_C.wav")
        let routing = DCPAudioRouting(soundfieldGroup: .fiveOne)
            .adding(sourceAt: left, channelCount: 1, profile: .smpte422)
            .adding(sourceAt: centre, channelCount: 1, profile: .smpte422)
        XCTAssertEqual(routing.soundfieldGroup, .fiveOne)
        XCTAssertEqual(routing.assignments[1]?.sourcePath, left)
        XCTAssertEqual(routing.assignments[3]?.sourcePath, centre)
        XCTAssertEqual(routing.assignments.count, 2)
    }

    func testLabellingStartsWhereTheProfileStartsIt() {
        let path = makeFile("mix.wav")
        XCTAssertTrue(DCPAudioRouting(useMCA: false)
            .adding(sourceAt: path, channelCount: 6, profile: .smpteBv21).useMCA)
        XCTAssertFalse(DCPAudioRouting(useMCA: true)
            .adding(sourceAt: path, channelCount: 6, profile: .smpte422).useMCA)
        XCTAssertFalse(DCPAudioRouting(useMCA: true)
            .adding(sourceAt: path, channelCount: 6, profile: .interop).useMCA)
    }

    func testTakesAudioIgnoresSilence() {
        var routing = DCPAudioRouting()
        routing.assignments[1] = DCPChannelAssignment(sourcePath: "/x.wav", channelInFile: 1)
        XCTAssertTrue(routing.takesAudio(fromPath: "/x.wav"))
        XCTAssertFalse(routing.takesAudio(fromPath: "/y.wav"))
        routing.assignments[1]?.isSilence = true
        XCTAssertFalse(routing.takesAudio(fromPath: "/x.wav"))
    }

    // MARK: One import, one sound asset

    private func imported51(_ profile: DCPProfile = .smpte422) -> (DCPProject, DCPAudioRouting) {
        var project = DCPProject(title: "Film", compositions: [])
        project.profile = profile
        let path = makeFile("mix.wav")
        let routing = DCPAudioRouting().adding(sourceAt: path, channelCount: 6, profile: profile,
                                               bitDepth: 24, sampleRateHz: 48000,
                                               durationSeconds: 4740)
        return (project, routing)
    }

    func testAnImportIsWrappedAtTheCompositionRateForItsWholeLength() throws {
        let (project, routing) = imported51()
        let plan = try XCTUnwrap(project.soundWrapPlan(for: routing, editRateNum: 25))
        XCTAssertEqual(plan.durationFrames, 118_500, "4740 s at 25 fps")
        XCTAssertEqual(plan.channels.map(\.channelInFile), [1, 2, 3, 4, 5, 6])
        XCTAssertFalse(plan.interOpLabels)
        XCTAssertEqual(plan.suggestedFileName, "mix_51.mxf")
        XCTAssertEqual(plan.assetName, "mix — 5.1")
        XCTAssertEqual(try XCTUnwrap(project.soundWrapPlan(for: routing, editRateNum: 24000,
                                                           editRateDen: 1001)).durationFrames,
                       113_646, "4740 s × 24000/1001 = 113 646.35, floored")
    }

    /// Bv2.1 writes the full Table 3 container: the mix in its slots, silence
    /// everywhere else, labelled.
    func testBv21WrapsTheSixteenSlotContainer() throws {
        let (project, routing) = imported51(.smpteBv21)
        let plan = try XCTUnwrap(project.soundWrapPlan(for: routing, editRateNum: 25))
        XCTAssertEqual(plan.channels.count, 16)
        XCTAssertTrue(plan.channels[6...].allSatisfy { $0.sourcePath == nil })
        XCTAssertNotNil(plan.mcaConfig, "RDD 52 §10.3.2: Bv2.1 sound is labelled")
    }

    /// The same 7.1 DS mix on plain ST 429-2 is eight channels straight through.
    func testASevenOneOnPlainSMPTEIsLaidOutSequentially() throws {
        var project = DCPProject(title: "Film", compositions: [])
        project.profile = .smpte422
        let routing = DCPAudioRouting().adding(sourceAt: makeFile("bed.wav"), channelCount: 8,
                                               profile: .smpte422, durationSeconds: 10)
        let plan = try XCTUnwrap(project.soundWrapPlan(for: routing, editRateNum: 25))
        XCTAssertEqual(plan.channels.map(\.channelInFile), Array(1...8))
    }

    func testStemsAreNamedAfterTheirMix() throws {
        let project = DCPProject(title: "Film", compositions: [])
        var routing = DCPAudioRouting()
        for label in ["L", "R", "C", "LFE", "Ls", "Rs"] {
            routing = routing.adding(sourceAt: makeFile("ExampleFilm_A01_\(label).wav"),
                                     channelCount: 1, profile: .smpte422, durationSeconds: 4740)
        }
        let plan = try XCTUnwrap(project.soundWrapPlan(for: routing, editRateNum: 25))
        XCTAssertEqual(plan.mixName, "ExampleFilm_A01")
        XCTAssertEqual(plan.suggestedFileName, "ExampleFilm_A01_51.mxf")
    }

    func testNothingToWrapWithoutASourceOrALength() {
        let project = DCPProject(title: "Film", compositions: [])
        XCTAssertNil(project.soundWrapPlan(for: DCPAudioRouting(), editRateNum: 25))
        let unprobed = DCPAudioRouting().adding(sourceAt: makeFile("x.wav"), channelCount: 2,
                                                profile: .smpte422)
        XCTAssertNil(project.soundWrapPlan(for: unprobed, editRateNum: 25),
                     "an unknown length is not guessed")
    }
}

/// Stem sets, with the file names a real delivery used (2026-09-10): six mono
/// WAVs per mix, named by channel, two mixes in one folder, on an SMB share.
final class StemSetTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("StemSetTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for suffix in ["C", "L", "LFE", "Ls", "R", "Rs"] {
            makeMonoWAV("ExampleFilm_R709__2048x858_20260910_A01_\(suffix).wav")
        }
        for suffix in ["C", "L", "LFE", "Lsr", "Lss", "R"] {
            makeMonoWAV("BOB0-EPYC__2048x858_20260910_A01_\(suffix).wav")
        }
        // What an SMB share leaves beside every file.
        FileManager.default.createFile(
            atPath: dir.appendingPathComponent("._ExampleFilm_R709__2048x858_20260910_A01_L.wav").path,
            contents: Data([0]))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// A real mono 48 kHz / 24-bit WAV, a few samples long.
    private func makeMonoWAV(_ name: String) {
        let dataSize = 48 * 3
        var bytes = [UInt8]()
        func append(_ s: String) { bytes.append(contentsOf: s.utf8) }
        func u32(_ v: Int) { bytes.append(contentsOf: (0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) }) }
        func u16(_ v: Int) { bytes.append(contentsOf: (0..<2).map { UInt8((v >> (8 * $0)) & 0xFF) }) }
        append("RIFF"); u32(36 + dataSize); append("WAVE")
        append("fmt "); u32(16); u16(1); u16(1); u32(48000); u32(48000 * 3); u16(3); u16(24)
        append("data"); u32(dataSize)
        bytes.append(contentsOf: [UInt8](repeating: 0, count: dataSize))
        FileManager.default.createFile(atPath: dir.appendingPathComponent(name).path, contents: Data(bytes))
    }

    private func url(_ name: String) -> URL { dir.appendingPathComponent(name) }

    func testOneStemFindsItsWholeSetAndOnlyItsSet() {
        let set = DCPAudioRouting.stemSet(containing: url("ExampleFilm_R709__2048x858_20260910_A01_C.wav"))
        XCTAssertEqual(set.map { $0.deletingPathExtension().lastPathComponent.components(separatedBy: "_").last! },
                       ["L", "R", "C", "LFE", "Ls", "Rs"],
                       "routing order, the other mix and the AppleDouble files left out")
    }

    func testTheSetBecomesAFiveOneWithEveryStemOnItsChannel() {
        let set = DCPAudioRouting.stemSet(containing: url("ExampleFilm_R709__2048x858_20260910_A01_L.wav"))
        let (routing, unplaced) = DCPAudioRouting().adding(stems: set, profile: .smpte422)
        XCTAssertEqual(unplaced, [])
        XCTAssertEqual(routing.soundfieldGroup, .fiveOne)
        for (channel, suffix) in [(1, "L"), (2, "R"), (3, "C"), (4, "LFE"), (5, "Ls"), (6, "Rs")] {
            XCTAssertTrue(routing.assignments[channel]?.sourcePath?.hasSuffix("_A01_\(suffix).wav") == true,
                          "channel \(channel) should be the _\(suffix) stem")
            XCTAssertEqual(routing.assignments[channel]?.channelInFile, 1)
            XCTAssertEqual(routing.assignments[channel]?.sourceChannelCount, 1)
            XCTAssertEqual(routing.assignments[channel]?.bitDepth, 24)
        }
        XCTAssertEqual(routing.validate(for: .smpte422), [])
        XCTAssertEqual(routing.validate(for: .smpteBv21), [])
    }

    func testSurroundRearSpellingIsRecognised() {
        XCTAssertEqual(DCPAudioRouting.stemLabel(forFileName: "BOB0-EPYC__2048x858_20260910_A01_Lsr.wav"), "Lrs")
        let set = DCPAudioRouting.stemSet(containing: url("BOB0-EPYC__2048x858_20260910_A01_Lss.wav"))
        XCTAssertEqual(set.count, 6)
        let (routing, unplaced) = DCPAudioRouting().adding(stems: set, profile: .smpte422)
        XCTAssertEqual(routing.soundfieldGroup, .sevenOneDS)
        XCTAssertEqual(unplaced, [])
        XCTAssertTrue(routing.assignments[5]?.sourcePath?.hasSuffix("_Lss.wav") == true)
        XCTAssertTrue(routing.assignments[11]?.sourcePath?.hasSuffix("_Lsr.wav") == true)
    }

    func testAFileWithoutAChannelInItsNameIsNoSet() {
        XCTAssertEqual(DCPAudioRouting.stemSet(containing: url("ExampleFilm_R709__2048x858_20260909.wav")), [])
    }

    func testAStereoPairIsStereo() {
        XCTAssertEqual(DCPAudioRouting.soundfieldGroup(forStemLabels: ["L", "R"]), .stereo)
        XCTAssertEqual(DCPAudioRouting.soundfieldGroup(forStemLabels: ["L", "R", "C"]), .fiveOne)
        XCTAssertEqual(DCPAudioRouting.soundfieldGroup(forStemLabels: ["M"]), .mono)
    }
}

/// Stems shown as one asset: the Bin listed a routed 5.1 as six sounds.
final class StemGroupTests: XCTestCase {

    private func wav(_ name: String, channels: Int? = 1) -> DCPPoolAsset {
        DCPPoolAsset(name: name, kind: .sound,
                     path: "/Volumes/Delivery/PROJECTS/ExampleFilm/AUDIO/SPLIT_DCP/" + name,
                     editRateNum: 48000, durationEditUnits: 48000 * 4740, channelCount: channels)
    }

    private let mix = "ExampleFilm_R709__2048x858_20260910_A01"

    func testTheSixStemsOfOneMixAreOneAsset() {
        let order = ["L", "R", "C", "LFE", "Ls", "Rs"]
        let pool = DCPAssetPool(assets:
            [DCPPoolAsset(name: "FILM-7.1", kind: .sound, path: "/x/d8e4f434_audio.mxf")]
            + ["Rs", "C", "L", "LFE", "R", "Ls"].map { wav("\(mix)_\($0).wav") })
        let groups = pool.stemGroups()
        XCTAssertEqual(groups.count, 1, "the MXF is its own asset; the six WAVs are one")
        XCTAssertEqual(groups.first?.name, mix)
        XCTAssertEqual(groups.first?.layout, .fiveOne)
        XCTAssertEqual(groups.first?.assets.map(\.name), order.map { "\(mix)_\($0).wav" },
                       "routing order, whatever order they were imported in")
    }

    func testTwoMixesInOneFolderAreTwoAssets() {
        let pool = DCPAssetPool(assets:
            ["L", "R", "C", "LFE", "Ls", "Rs"].map { wav("\(mix)_\($0).wav") }
            + ["C", "L", "LFE", "Lsr", "Lss", "R"].map { wav("BOB0-EPYC__2048x858_20260910_A01_\($0).wav") })
        let groups = pool.stemGroups()
        XCTAssertEqual(groups.map(\.name), [mix, "BOB0-EPYC__2048x858_20260910_A01"])
        XCTAssertEqual(groups.map(\.layout), [.fiveOne, .sevenOneDS])
    }

    func testALoneStemOrAnInterleavedFileIsNoGroup() {
        XCTAssertEqual(DCPAssetPool(assets: [wav("\(mix)_L.wav")]).stemGroups(), [])
        XCTAssertEqual(DCPAssetPool(assets: [wav("\(mix)_L.wav", channels: 2),
                                             wav("\(mix)_R.wav", channels: 2)]).stemGroups(), [],
                       "two stereo files are not stems of a mix")
    }

    func testStemSetNameNamesTheMix() {
        let urls = ["L", "R", "C"].map { URL(fileURLWithPath: "/a/\(mix)_\($0).wav") }
        XCTAssertEqual(DCPAudioRouting.stemSetName(of: urls), mix)
        XCTAssertNil(DCPAudioRouting.stemSetName(of: urls + [URL(fileURLWithPath: "/a/other_L.wav")]))
    }
}
