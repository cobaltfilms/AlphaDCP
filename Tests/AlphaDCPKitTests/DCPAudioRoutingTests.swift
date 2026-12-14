import XCTest
import AlphaSubDCPRead
import AlphaSubDCPNaming
@testable import AlphaDCPKit

/// Tests for the RDD 52 §10.3.1 routing model: the fixed 16-channel
/// container map, the silence rules, the CPL `MainSoundConfiguration`
/// generation, and the file-name auto-detection.
final class DCPAudioRoutingTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DCPAudioRoutingTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    /// Writes a minimal 48 kHz / 24-bit PCM WAV header so the file-existence
    /// check in `validate()` has a real file to see.
    private func makeWAV(_ name: String, channels: Int = 1,
                         sampleRate: Int = 48000, bits: Int = 24) -> URL {
        let url = tempDir.appendingPathComponent(name)
        let dataSize = sampleRate * channels * (bits / 8) // one second
        var bytes = [UInt8]()
        func append(_ string: String) { bytes.append(contentsOf: string.utf8) }
        func appendU32(_ value: Int) {
            bytes.append(contentsOf: (0..<4).map { UInt8((value >> (8 * $0)) & 0xFF) })
        }
        func appendU16(_ value: Int) {
            bytes.append(contentsOf: (0..<2).map { UInt8((value >> (8 * $0)) & 0xFF) })
        }
        append("RIFF"); appendU32(36 + dataSize); append("WAVE")
        append("fmt "); appendU32(16)
        appendU16(1); appendU16(channels); appendU32(sampleRate)
        appendU32(sampleRate * channels * (bits / 8))
        appendU16(channels * (bits / 8)); appendU16(bits)
        append("data"); appendU32(dataSize)
        bytes.append(contentsOf: [UInt8](repeating: 0, count: 16)) // a few samples
        FileManager.default.createFile(atPath: url.path, contents: Data(bytes))
        return url
    }

    // MARK: Layout tables (RDD 52 §10.3.1 Table 3)

    func testSoundfieldGroupLayouts() {
        XCTAssertEqual(DCPSoundfieldGroup.mono.channels.map(\.number), [3])
        XCTAssertEqual(DCPSoundfieldGroup.stereo.channels.map(\.number), [1, 2])
        XCTAssertEqual(DCPSoundfieldGroup.fiveOne.channels.map(\.number), [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(DCPSoundfieldGroup.fiveOne.channels.map(\.label),
                       ["L", "R", "C", "LFE", "Ls", "Rs"])
        XCTAssertEqual(DCPSoundfieldGroup.sixOne.channels.map(\.number), [1, 2, 3, 4, 5, 6, 11])
        XCTAssertEqual(DCPSoundfieldGroup.sevenOneDS.channels.map(\.label),
                       ["L", "R", "C", "LFE", "Lss", "Rss", "Lrs", "Rrs"])
        XCTAssertEqual(DCPSoundfieldGroup.sevenOneSDDS.channels.last?.label, "Rc")
    }

    func testRoles() {
        let routing = DCPAudioRouting(soundfieldGroup: .fiveOne)
        XCTAssertEqual(routing.role(of: 1, profile: .smpteBv21), .mainGroup(label: "L"))
        XCTAssertEqual(routing.role(of: 9, profile: .smpteBv21), .mandatorySilence)
        XCTAssertEqual(routing.role(of: 10, profile: .smpteBv21), .mandatorySilence)
        XCTAssertEqual(routing.role(of: 16, profile: .smpteBv21), .mandatorySilence)
        // 11/12 are "–" cells under 5.1 — unused, not optional.
        XCTAssertEqual(routing.role(of: 11, profile: .smpteBv21), .unusedInGroup)
        XCTAssertEqual(routing.role(of: 12, profile: .smpteBv21), .unusedInGroup)
        XCTAssertEqual(routing.role(of: 7, profile: .smpteBv21),
                       .optionalChannel(label: "HI", name: "Hearing Impaired"))
        XCTAssertEqual(routing.role(of: 14, profile: .smpteBv21),
                       .optionalChannel(label: "FSKSync", name: "FSK Sync Signal"))
        // Under 7.1 DS, 11/12 become main-group channels.
        let sevenOne = DCPAudioRouting(soundfieldGroup: .sevenOneDS)
        XCTAssertEqual(sevenOne.role(of: 11, profile: .smpteBv21), .mainGroup(label: "Lrs"))
        XCTAssertEqual(sevenOne.role(of: 12, profile: .smpteBv21), .mainGroup(label: "Rrs"))
    }

    // MARK: MainSoundConfiguration generation

    func testMainSoundConfiguration() {
        XCTAssertEqual(DCPAudioRouting(soundfieldGroup: .mono).mainSoundConfiguration(for: .smpteBv21), "10/C")
        XCTAssertEqual(DCPAudioRouting(soundfieldGroup: .stereo).mainSoundConfiguration(for: .smpteBv21), "20/L,R")
        XCTAssertEqual(DCPAudioRouting(soundfieldGroup: .fiveOne).mainSoundConfiguration(for: .smpteBv21),
                       "51/L,R,C,LFE,Ls,Rs")
        XCTAssertEqual(DCPAudioRouting(soundfieldGroup: .sevenOneDS).mainSoundConfiguration(for: .smpteBv21),
                       "71/L,R,C,LFE,Lss,Rss,Lrs,Rrs")
        XCTAssertEqual(DCPAudioRouting(soundfieldGroup: .sevenOneSDDS).mainSoundConfiguration(for: .smpteBv21),
                       "SDS/L,R,C,LFE,Ls,Rs,Lc,Rc")
        XCTAssertEqual(DCPAudioRouting(soundfieldGroup: .sixOne).mainSoundConfiguration(for: .smpteBv21),
                       "61/L,R,C,LFE,Ls,Rs,Cs")
    }

    func testMainSoundConfigurationAppendsOptionalChannelsInChannelOrder() {
        var routing = DCPAudioRouting(soundfieldGroup: .fiveOne)
        routing.optionalChannels = [8, 7, 13] // deliberately unordered
        XCTAssertEqual(routing.mainSoundConfiguration(for: .smpteBv21),
                       "51/L,R,C,LFE,Ls,Rs,HI,VIN,DBOX")
    }

    // MARK: Validation

    func testCleanRoutingValidates() {
        var routing = DCPAudioRouting(soundfieldGroup: .fiveOne)
        for (index, slot) in routing.soundfieldGroup.channels.enumerated() {
            let wav = makeWAV("mix_\(slot.label).wav")
            routing.assignments[slot.number] = DCPChannelAssignment(
                sourcePath: wav.path, channelInFile: 1,
                sourceChannelCount: 1, bitDepth: 24,
                sourceSampleRateHz: 48000, sourceDurationSeconds: 1)
            _ = index
        }
        routing.silenceFillReservedChannels()
        XCTAssertEqual(routing.validate(for: .smpteBv21), [])
    }

    func testNonSilenceOnReservedChannelsIsViolation() {
        for channel in [9, 10, 16] {
            var routing = DCPAudioRouting()
            let wav = makeWAV("oops\(channel).wav")
            routing.assignments[channel] = DCPChannelAssignment(sourcePath: wav.path)
            let violations = routing.validate(for: .smpteBv21)
            XCTAssertTrue(violations.contains { $0.contains("Channel \(channel) shall be silent") },
                          "channel \(channel): \(violations)")
        }
    }

    func testAssignmentOnUnusedGroupChannelIsViolation() {
        var routing = DCPAudioRouting(soundfieldGroup: .fiveOne)
        let wav = makeWAV("rear.wav")
        routing.assignments[11] = DCPChannelAssignment(sourcePath: wav.path)
        XCTAssertTrue(routing.validate(for: .smpteBv21).contains {
            $0.contains("Channel 11 is not used by the 5.1 soundfield group")
        })
        // Same assignment is legal under 7.1 DS.
        var sevenOne = DCPAudioRouting(soundfieldGroup: .sevenOneDS)
        sevenOne.assignments[11] = DCPChannelAssignment(sourcePath: wav.path)
        XCTAssertFalse(sevenOne.validate(for: .smpteBv21).contains { $0.contains("Channel 11 is not used") })
    }

    func testOptionalChannelRequiresEnabling() {
        var routing = DCPAudioRouting(soundfieldGroup: .fiveOne)
        let wav = makeWAV("hi_mix.wav")
        routing.assignments[7] = DCPChannelAssignment(sourcePath: wav.path)
        XCTAssertTrue(routing.validate(for: .smpteBv21).contains {
            $0.contains("Channel 7 (Hearing Impaired) is assigned but not enabled")
        })
        routing.optionalChannels = [7]
        XCTAssertFalse(routing.validate(for: .smpteBv21).contains { $0.contains("not enabled") })
    }

    func testWrongSampleRateIsViolation() {
        var routing = DCPAudioRouting(sampleRateHz: 44100)
        XCTAssertTrue(routing.validate(for: .smpteBv21).contains {
            $0.contains("requires 48000 Hz")
        })
        routing.sampleRateHz = 48000
        // A probed 44.1 kHz source is also caught.
        let wav = makeWAV("l.wav", sampleRate: 44100)
        routing.assignments[1] = DCPChannelAssignment(sourcePath: wav.path,
                                                      sourceSampleRateHz: 44100)
        XCTAssertTrue(routing.validate(for: .smpteBv21).contains {
            $0.contains("Channel 1 source is 44100 Hz")
        })
    }

    func testDuplicateSourceChannelIsViolation() {
        var routing = DCPAudioRouting(soundfieldGroup: .stereo)
        let wav = makeWAV("stereo.wav", channels: 2)
        routing.assignments[1] = DCPChannelAssignment(sourcePath: wav.path, channelInFile: 1)
        routing.assignments[2] = DCPChannelAssignment(sourcePath: wav.path, channelInFile: 1)
        XCTAssertTrue(routing.validate(for: .smpteBv21).contains {
            $0.contains("Channels 1 and 2 both read channel 1")
        })
        routing.assignments[2]?.channelInFile = 2
        XCTAssertFalse(routing.validate(for: .smpteBv21).contains { $0.contains("both read channel") })
    }

    func testOptionalChannelsRequireMCA() {
        var routing = DCPAudioRouting(soundfieldGroup: .fiveOne, useMCA: false)
        routing.optionalChannels = [7, 8]
        XCTAssertTrue(routing.validate(for: .smpteBv21).contains {
            $0.contains("Multi Channel Audio Labeling framework")
        })
        routing.useMCA = true
        XCTAssertFalse(routing.validate(for: .smpteBv21).contains { $0.contains("Labeling framework") })
    }

    func testSignLanguageVideoSlotRejectsAudio() {
        var routing = DCPAudioRouting(soundfieldGroup: .fiveOne)
        routing.optionalChannels = [15]
        let wav = makeWAV("slv.wav")
        routing.assignments[15] = DCPChannelAssignment(sourcePath: wav.path)
        XCTAssertTrue(routing.validate(for: .smpteBv21).contains {
            $0.contains("Channel 15 is the Sign Language Video Stream slot")
        })
    }

    func testMissingSourceFileIsViolation() {
        var routing = DCPAudioRouting(soundfieldGroup: .fiveOne)
        routing.assignments[1] = DCPChannelAssignment(sourcePath: "/nonexistent/mix_L.wav")
        XCTAssertTrue(routing.validate(for: .smpteBv21).contains {
            $0.contains("does not exist")
        })
    }

    // MARK: File-name auto-detection

    func testHintDetection() {
        XCTAssertEqual(DCPAudioRouting.hint(forFileName: "Film_L.wav"), .monoChannel(label: "L"))
        XCTAssertEqual(DCPAudioRouting.hint(forFileName: "Film_R.WAV"), .monoChannel(label: "R"))
        XCTAssertEqual(DCPAudioRouting.hint(forFileName: "Film_C.wav"), .monoChannel(label: "C"))
        XCTAssertEqual(DCPAudioRouting.hint(forFileName: "Film_LFE.wav"), .monoChannel(label: "LFE"))
        XCTAssertEqual(DCPAudioRouting.hint(forFileName: "Film_Ls.wav"), .monoChannel(label: "Ls"))
        XCTAssertEqual(DCPAudioRouting.hint(forFileName: "Film_Rs.wav"), .monoChannel(label: "Rs"))
        XCTAssertEqual(DCPAudioRouting.hint(forFileName: "mix.5.1.wav"), .interleaved51)
        XCTAssertEqual(DCPAudioRouting.hint(forFileName: "mix_5.1.wav"), .interleaved51)
        XCTAssertEqual(DCPAudioRouting.hint(forFileName: "dialogue_take3.wav"), .unknown)
    }

    func testAutoAssignFillsGridFromSixMonoWAVs() {
        var routing = DCPAudioRouting(soundfieldGroup: .fiveOne)
        let files = ["Mix_Ls.wav", "Mix_L.wav", "Mix_R.wav", "Mix_C.wav",
                     "Mix_LFE.wav", "Mix_Rs.wav"]
            .map { tempDir.appendingPathComponent($0) }
        let leftovers = routing.autoAssign(files: files, profile: .smpteBv21)
        XCTAssertEqual(leftovers, [])
        XCTAssertEqual(routing.assignments[1]?.sourcePath, files[1].path) // L
        XCTAssertEqual(routing.assignments[2]?.sourcePath, files[2].path) // R
        XCTAssertEqual(routing.assignments[3]?.sourcePath, files[3].path) // C
        XCTAssertEqual(routing.assignments[4]?.sourcePath, files[4].path) // LFE
        XCTAssertEqual(routing.assignments[5]?.sourcePath, files[0].path) // Ls
        XCTAssertEqual(routing.assignments[6]?.sourcePath, files[5].path) // Rs
    }

    func testAutoAssignInterleaved51() {
        var routing = DCPAudioRouting(soundfieldGroup: .fiveOne)
        let file = tempDir.appendingPathComponent("printmaster.5.1.wav")
        let leftovers = routing.autoAssign(files: [file], profile: .smpteBv21)
        XCTAssertEqual(leftovers, [])
        for (index, slot) in routing.soundfieldGroup.channels.enumerated() {
            XCTAssertEqual(routing.assignments[slot.number]?.sourcePath, file.path)
            XCTAssertEqual(routing.assignments[slot.number]?.channelInFile, index + 1)
        }
    }

    func testAutoAssignDoesNotOverwriteAndReturnsLeftovers() {
        var routing = DCPAudioRouting(soundfieldGroup: .fiveOne)
        let first = tempDir.appendingPathComponent("A_L.wav")
        let second = tempDir.appendingPathComponent("B_L.wav")
        let odd = tempDir.appendingPathComponent("B_Lc.wav") // no Lc slot in 5.1
        let mystery = tempDir.appendingPathComponent("scratch.wav")
        let leftovers = routing.autoAssign(files: [first, second, odd, mystery], profile: .smpteBv21)
        XCTAssertEqual(routing.assignments[1]?.sourcePath, first.path)
        XCTAssertEqual(Set(leftovers), Set([second, odd, mystery]))
    }

    func testAutoAssignLabelsFollowTheGroup() {
        // Lrs only exists under 7.1 DS.
        var fiveOne = DCPAudioRouting(soundfieldGroup: .fiveOne)
        let lrs = tempDir.appendingPathComponent("Mix_Lrs.wav")
        XCTAssertEqual(fiveOne.autoAssign(files: [lrs], profile: .smpteBv21), [lrs])
        var sevenOne = DCPAudioRouting(soundfieldGroup: .sevenOneDS)
        XCTAssertEqual(sevenOne.autoAssign(files: [lrs], profile: .smpteBv21), [])
        XCTAssertEqual(sevenOne.assignments[11]?.sourcePath, lrs.path)
    }

    // MARK: Silence fill

    func testSilenceFillSatisfiesReservedChannels() {
        var routing = DCPAudioRouting(soundfieldGroup: .fiveOne)
        let wav = makeWAV("wrong.wav")
        routing.assignments[9] = DCPChannelAssignment(sourcePath: wav.path)   // mistake
        routing.assignments[11] = DCPChannelAssignment(sourcePath: wav.path)  // mistake
        routing.silenceFillReservedChannels()
        XCTAssertEqual(routing.assignments[9], .silence)
        XCTAssertEqual(routing.assignments[10], .silence)
        XCTAssertEqual(routing.assignments[16], .silence)
        XCTAssertEqual(routing.assignments[11], .silence) // unused in 5.1
        XCTAssertEqual(routing.assignments[12], .silence)
        // Filled slots no longer produce violations for those channels.
        let violations = routing.validate(for: .smpteBv21)
        XCTAssertFalse(violations.contains { $0.contains("Channel 9 ") })
        XCTAssertFalse(violations.contains { $0.contains("Channel 11 ") })
    }

    func testSilenceFillLeavesMainAndOptionalSlotsAlone() {
        var routing = DCPAudioRouting(soundfieldGroup: .fiveOne)
        routing.optionalChannels = [7]
        routing.silenceFillReservedChannels()
        XCTAssertNil(routing.assignments[1]) // main L: a creative decision
        XCTAssertNil(routing.assignments[7]) // enabled HI: a creative decision
    }

    // MARK: Source files

    func testSourceFilesAreUniqueAndInChannelOrder() {
        var routing = DCPAudioRouting(soundfieldGroup: .stereo)
        let stereo = makeWAV("stereo.wav", channels: 2)
        let extra = makeWAV("extra.wav")
        routing.assignments[1] = DCPChannelAssignment(sourcePath: stereo.path, channelInFile: 1)
        routing.assignments[2] = DCPChannelAssignment(sourcePath: stereo.path, channelInFile: 2)
        routing.assignments[7] = DCPChannelAssignment(sourcePath: extra.path)
        routing.optionalChannels = [7]
        XCTAssertEqual(routing.sourceFiles(), [stereo, extra])
    }

    // MARK: Export reading (the RDD 52 §10.3.1 silence guarantee)

    func testEffectiveAssignmentForcesSilenceOnReservedChannels() {
        // A persisted routing can carry a source on a shall-be-silent channel
        // (validate() flags it, but the sheet is not the only writer). The
        // export reading must still be silence — that is the §10.3.1 promise.
        var routing = DCPAudioRouting(soundfieldGroup: .fiveOne)
        let wav = makeWAV("stray.wav")
        for ch in [9, 10, 16] {
            routing.assignments[ch] = DCPChannelAssignment(sourcePath: wav.path)
            XCTAssertEqual(routing.effectiveAssignment(forChannel: ch, profile: .smpteBv21), .silence,
                           "channel \(ch) shall be silent under every configuration")
        }
        // Unused slots of the group (11/12 under 5.1) are silence too.
        routing.assignments[11] = DCPChannelAssignment(sourcePath: wav.path)
        XCTAssertEqual(routing.effectiveAssignment(forChannel: 11, profile: .smpteBv21), .silence)
    }

    func testEffectiveAssignmentPassesRealSourcesThrough() {
        var routing = DCPAudioRouting(soundfieldGroup: .fiveOne)
        let wav = makeWAV("mix_L.wav")
        routing.assignments[1] = DCPChannelAssignment(sourcePath: wav.path)
        routing.assignments[4] = .silence // explicit silence on LFE: kept
        routing.optionalChannels = [7]
        routing.assignments[7] = DCPChannelAssignment(sourcePath: wav.path)

        XCTAssertEqual(routing.effectiveAssignment(forChannel: 1, profile: .smpteBv21),
                       DCPChannelAssignment(sourcePath: wav.path))
        XCTAssertEqual(routing.effectiveAssignment(forChannel: 4, profile: .smpteBv21), .silence)
        XCTAssertEqual(routing.effectiveAssignment(forChannel: 7, profile: .smpteBv21),
                       DCPChannelAssignment(sourcePath: wav.path),
                       "an enabled optional channel keeps its source")
        // Undecided main-group slot and disabled optional both read as silence.
        XCTAssertEqual(routing.effectiveAssignment(forChannel: 2, profile: .smpteBv21), .silence)
        routing.assignments[8] = DCPChannelAssignment(sourcePath: wav.path) // VIN not enabled
        XCTAssertEqual(routing.effectiveAssignment(forChannel: 8, profile: .smpteBv21), .silence,
                       "a disabled optional channel is outside the container")
    }

    func testHasAssignedSources() {
        var routing = DCPAudioRouting(soundfieldGroup: .fiveOne)
        XCTAssertFalse(routing.hasAssignedSources)
        routing.assignments[4] = .silence
        XCTAssertFalse(routing.hasAssignedSources,
                       "explicit silence is not a source")
        routing.assignments[1] = DCPChannelAssignment(sourcePath: "/tmp/x.wav")
        XCTAssertTrue(routing.hasAssignedSources)
    }

    func testContainerChannelCount() {
        XCTAssertEqual(DCPAudioRouting(soundfieldGroup: .stereo).containerChannelCount(for: .smpteBv21), 2)
        XCTAssertEqual(DCPAudioRouting(soundfieldGroup: .mono).containerChannelCount(for: .smpteBv21), 3)
        XCTAssertEqual(DCPAudioRouting(soundfieldGroup: .fiveOne).containerChannelCount(for: .smpteBv21), 6)
        XCTAssertEqual(DCPAudioRouting(soundfieldGroup: .sixOne).containerChannelCount(for: .smpteBv21), 11)
        XCTAssertEqual(DCPAudioRouting(soundfieldGroup: .sevenOneDS).containerChannelCount(for: .smpteBv21), 12)
        XCTAssertEqual(DCPAudioRouting(soundfieldGroup: .sevenOneSDDS).containerChannelCount(for: .smpteBv21), 12)
        var withOptions = DCPAudioRouting(soundfieldGroup: .fiveOne, optionalChannels: [7, 8])
        XCTAssertEqual(withOptions.containerChannelCount(for: .smpteBv21), 8)
        withOptions.optionalChannels = [13]
        XCTAssertEqual(withOptions.containerChannelCount(for: .smpteBv21), 13)
    }

    // MARK: Agreement with the read layer

    /// The routing generates `MainSoundConfiguration` from RDD 52 Table 3
    /// channel numbers; `DCPSoundConfiguration` checks it against a slot-order
    /// table. Two derivations of one fact, in two targets that cannot see each
    /// other's reasoning — the exact shape that has already produced three
    /// bugs here (colour ULs, MCA sub-descriptors, Language).
    ///
    /// So: whatever the routing writes must pass what the validator checks. If
    /// this fails, one of the two tables moved and the other did not.
    func testEveryRoutingProducesAConfigurationTheValidatorAccepts() {
        for group in DCPSoundfieldGroup.allCases {
            let config = DCPAudioRouting(soundfieldGroup: group).mainSoundConfiguration(for: .smpteBv21)
            XCTAssertNil(DCPSoundConfiguration.repair(config),
                         "\(group.rawValue) generates \(config), which the read layer rejects")

            // And with the optional channels appended, since those slots sit
            // past the soundfield group and have no canonical symbol.
            let withOptions = DCPAudioRouting(soundfieldGroup: group,
                                              optionalChannels: [7, 8, 13, 14, 15])
                .mainSoundConfiguration(for: .smpteBv21)
            XCTAssertNil(DCPSoundConfiguration.repair(withOptions),
                         "\(group.rawValue) with optionals generates \(withOptions), which the read layer rejects")
        }
    }
}
