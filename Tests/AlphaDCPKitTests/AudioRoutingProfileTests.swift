import XCTest
import AlphaSubDCPNaming
@testable import AlphaDCPKit

// MARK: - The routing follows the project's profile
//
// The Import Audio sheet offered the RDD 52 Table 3 container to every project:
// sixteen slots, five optional channels, mandatory MCA labelling, "Bv2.1" on
// the preset — including to a SMPTE 429 or InterOp project, which cannot carry
// any of it. What the operator chose there was not what the package would hold.
//
// Table 3 is Bv2.1's. The other two profiles lay a sound track file out per
// ST 429-2 Annex A: the soundfield group on channels 1…n, the optional channels
// straight after it, no holes. That is what the Annex A channel counts describe
// (Configuration 1 is "5.1 with optional HI/VI" at 6 **or** 8 channels — there
// is nothing in between to be silent), and it is why a 7.1 DS delivery is ten
// channels rather than the twelve Table 3 needs.

final class AudioRoutingProfileTests: XCTestCase {

    // MARK: The channel map

    func testBv21KeepsTheSixteenSlotContainer() {
        let routing = DCPAudioRouting(soundfieldGroup: .fiveOne)
        let slots = routing.slots(for: .smpteBv21)
        XCTAssertEqual(slots.count, 16)
        XCTAssertEqual(slots.map(\.channel), slots.map(\.key),
                       "under Table 3 the stored key IS the file channel")
        XCTAssertEqual(routing.containerChannelCount(for: .smpteBv21), 6)
    }

    /// The heart of it: 7.1 DS keeps its rear surrounds on Table 3's 11 and 12
    /// in the MODEL — so switching profile loses no work — but writes them as
    /// channels 7 and 8 of an eight-channel file.
    func testSequentialProfilesNumberTheChannelsStraightThrough() {
        for profile in [DCPProfile.smpte422, .interop] {
            let routing = DCPAudioRouting(soundfieldGroup: .sevenOneDS)
            let slots = routing.slots(for: profile)
            XCTAssertEqual(slots.map(\.channel), Array(1...8), "\(profile)")
            XCTAssertEqual(slots.map(\.key), [1, 2, 3, 4, 5, 6, 11, 12], "\(profile)")
            XCTAssertEqual(slots.last?.role, .mainGroup(label: "Rrs"), "\(profile)")
            XCTAssertEqual(routing.containerChannelCount(for: profile), 8, "\(profile)")
        }
    }

    /// ST 429-2 Annex A Configuration 1: 5.1 at six channels, or eight with
    /// HI and VI-N — which sit immediately after the bed, not in fixed slots.
    func testOptionalChannelsFollowTheBed() {
        let routing = DCPAudioRouting(soundfieldGroup: .sevenOneDS,
                                      optionalChannels: [7, 8])
        let slots = routing.slots(for: .smpte422)
        XCTAssertEqual(slots.count, 10)
        XCTAssertEqual(slots[8].channel, 9)
        XCTAssertEqual(slots[8].key, 7, "HI is still stored against Table 3's slot 7")
        XCTAssertEqual(slots[8].role, .optionalChannel(label: "HI", name: "Hearing Impaired"))
        XCTAssertEqual(routing.containerChannelCount(for: .smpte422), 10)
    }

    /// A sequential layout has no reserved slots, because it has no slots the
    /// mix is not using. Nothing to declare silent, and nothing to warn about.
    func testSequentialLayoutsHaveNoReservedSlots() {
        let routing = DCPAudioRouting(soundfieldGroup: .fiveOne)
        for channel in [9, 10, 11, 12, 16] {
            XCTAssertEqual(routing.role(of: channel, profile: .smpte422), .unusedInGroup,
                           "channel \(channel)")
        }
        XCTAssertEqual(routing.role(of: 9, profile: .smpteBv21), .mandatorySilence)
    }

    // MARK: Optional channels the profile can identify

    /// Motion Data, FSK Sync and the Sign Language Video Stream are Table 3
    /// slots. Outside that container no channel number means them, so a
    /// sequential profile must not offer them.
    func testOnlyBv21OffersTheTableThreeOptionalChannels() {
        XCTAssertEqual(DCPProfile.smpteBv21.optionalAudioChannels.map(\.label),
                       ["HI", "VIN", "DBOX", "FSKSync", "SLVS"])
        for profile in [DCPProfile.smpte422, .interop] {
            XCTAssertEqual(profile.optionalAudioChannels.map(\.label), ["HI", "VIN"],
                           "\(profile)")
        }
    }

    func testATableThreeOnlyChannelIsNotWrittenBySequentialProfiles() {
        let routing = DCPAudioRouting(soundfieldGroup: .fiveOne, optionalChannels: [13])
        XCTAssertEqual(routing.slots(for: .smpte422).count, 6,
                       "a SMPTE 429 file has no thirteenth channel to put D-BOX on")
        XCTAssertEqual(routing.mainSoundConfiguration(for: .smpte422), "51/L,R,C,LFE,Ls,Rs")
        XCTAssertEqual(routing.mainSoundConfiguration(for: .smpteBv21), "51/L,R,C,LFE,Ls,Rs,DBOX")
    }

    // MARK: MCA labelling

    func testInterOpCannotBeLabelled() {
        let routing = DCPAudioRouting(soundfieldGroup: .fiveOne, useMCA: true)
        XCTAssertNil(routing.mcaConfigString(for: .interop))
        XCTAssertNil(DCPAudioRouting.exportConfig(routing: routing, profile: .interop))
        XCTAssertFalse(DCPProfile.interop.allowsMCALabelling)
        XCTAssertTrue(DCPProfile.smpte422.allowsMCALabelling)
    }

    /// RDD 52 §10.3.2 identifies an optional channel by its label, because its
    /// slot number is fixed whether the channel is present or not. ST 429-2
    /// Annex A identifies it by position, so unlabelled HI/VI-N is legal there
    /// and the sheet must not report a violation for it.
    func testOptionalChannelsOnlyDemandLabellingUnderTableThree() {
        var routing = DCPAudioRouting(soundfieldGroup: .fiveOne, optionalChannels: [7, 8],
                                      useMCA: false)
        XCTAssertTrue(routing.validate(for: .smpteBv21).contains {
            $0.contains("Multi Channel Audio Labeling framework")
        })
        XCTAssertFalse(routing.validate(for: .smpte422).contains {
            $0.contains("Multi Channel Audio Labeling framework")
        })
        routing.useMCA = true
        XCTAssertTrue(routing.validate(for: .smpteBv21).isEmpty)
    }

    // MARK: Validation

    /// The Table 3 silence rules are RDD 52's alone. Reporting them on a
    /// SMPTE 429 project would be quoting a spec the package never claimed.
    func testTableThreeSilenceRulesDoNotApplyToSequentialProfiles() {
        var routing = DCPAudioRouting(soundfieldGroup: .fiveOne)
        routing.assignments[9] = DCPChannelAssignment(sourcePath: "/tmp/x.wav")
        XCTAssertTrue(routing.validate(for: .smpteBv21).contains {
            $0.contains("shall be silent")
        })
        XCTAssertFalse(routing.validate(for: .smpte422).contains {
            $0.contains("shall be silent")
        })
        // It is still reported — as what it is on this profile: a source on a
        // channel the file will not have.
        XCTAssertTrue(routing.validate(for: .smpte422).contains {
            $0.contains("no slot 9")
        })
    }

    /// ISDCF Doc 4: the channel count of a sound track file is even. Table 3
    /// always is (sixteen); a sequential 6.1 lands on seven and gets rejected
    /// at QC for it, which is worth saying before the package is built.
    func testAnOddChannelCountIsFlaggedOnSequentialProfilesOnly() {
        let sixOne = DCPAudioRouting(soundfieldGroup: .sixOne)
        XCTAssertTrue(sixOne.validate(for: .smpte422).contains { $0.contains("odd channel count") })
        XCTAssertFalse(sixOne.validate(for: .smpteBv21).contains { $0.contains("odd channel count") })

        let padded = DCPAudioRouting(soundfieldGroup: .sixOne, optionalChannels: [7])
        XCTAssertEqual(padded.containerChannelCount(for: .smpte422), 8)
        XCTAssertFalse(padded.validate(for: .smpte422).contains { $0.contains("odd channel count") })
    }

    /// "Not Labeled" is not a value a DCP sound track file may carry, and
    /// mono/stereo have no ST 429-2 configuration of their own — so on a plain
    /// SMPTE package the labelling framework is the only thing that can
    /// describe them.
    func testStereoWithoutLabellingHasNothingToDeclare() {
        let stereo = DCPAudioRouting(soundfieldGroup: .stereo, useMCA: false)
        XCTAssertTrue(stereo.validate(for: .smpte422).contains {
            $0.contains("no ST 429-2 channel assignment")
        })
        let fiveOne = DCPAudioRouting(soundfieldGroup: .fiveOne, useMCA: false)
        XCTAssertFalse(fiveOne.validate(for: .smpte422).contains {
            $0.contains("no ST 429-2 channel assignment")
        })
        // InterOp has no framework to enable, so the advice would be useless.
        XCTAssertFalse(stereo.validate(for: .interop).contains {
            $0.contains("no ST 429-2 channel assignment")
        })
    }

    // MARK: Export reading

    func testEffectiveAssignmentFollowsTheProfile() {
        var routing = DCPAudioRouting(soundfieldGroup: .fiveOne, optionalChannels: [13])
        routing.assignments[13] = DCPChannelAssignment(sourcePath: "/tmp/dbox.wav")
        XCTAssertEqual(routing.effectiveAssignment(forChannel: 13, profile: .smpteBv21).sourcePath,
                       "/tmp/dbox.wav")
        XCTAssertEqual(routing.effectiveAssignment(forChannel: 13, profile: .smpte422), .silence,
                       "the channel is not in the container a SMPTE 429 package writes")
    }

    /// Auto-assignment places by label, and the labels a profile has depend on
    /// the container it writes. HI is common to all three; a Table 3-only
    /// channel resolves to a slot under Bv2.1 and to nothing anywhere else,
    /// rather than filling a channel the package will not contain.
    func testLabelPlacementRespectsTheProfilesOptionalChannels() {
        let routing = DCPAudioRouting(soundfieldGroup: .fiveOne, optionalChannels: [7, 13])
        XCTAssertEqual(routing.suggestedChannel(forLabel: "HI", profile: .smpteBv21), 7)
        XCTAssertEqual(routing.suggestedChannel(forLabel: "HI", profile: .smpte422), 7)
        XCTAssertEqual(routing.suggestedChannel(forLabel: "DBOX", profile: .smpteBv21), 13)
        XCTAssertNil(routing.suggestedChannel(forLabel: "DBOX", profile: .smpte422))
        XCTAssertNil(routing.suggestedChannel(forLabel: "DBOX", profile: .interop))
    }
}
