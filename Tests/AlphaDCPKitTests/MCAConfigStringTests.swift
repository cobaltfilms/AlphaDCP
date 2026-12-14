import XCTest
import AlphaSubDCPNaming
@testable import AlphaDCPKit

// MARK: - The MCA configuration string
//
// RDD 52 §10.3.1 requires ChannelAssignment = Configuration 4 (Wild Track
// Format), and Config 4 means "the channel layout is described by MCA labels".
// We were claiming Config 4 and supplying no labels, so easyDCP failed every
// composition with "MCA Framework Labeling is required".
//
// Every expectation below was verified against the vendored asdcplib's own
// `ASDCP_MCAConfigParser` before being written down — the syntax is not
// inferred from the spec, it is what the library actually accepts.

final class MCAConfigStringTests: XCTestCase {

    private func routing(_ group: DCPSoundfieldGroup,
                         optional: Set<Int> = [],
                         useMCA: Bool = true) -> DCPAudioRouting {
        DCPAudioRouting(soundfieldGroup: group, optionalChannels: optional, useMCA: useMCA)
    }

    // MARK: The forms the parser accepts

    func testFiveOne() {
        XCTAssertEqual(routing(.fiveOne).mcaConfigString(for: .smpteBv21), "51(L,R,C,LFE,Ls,Rs)")
    }

    func testSevenOneDS() {
        XCTAssertEqual(routing(.sevenOneDS).mcaConfigString(for: .smpteBv21),
                       "71(L,R,C,LFE,Lss,Rss,Lrs,Rrs)")
    }

    func testSevenOneSDDS() {
        XCTAssertEqual(routing(.sevenOneSDDS).mcaConfigString(for: .smpteBv21),
                       "SDS(L,R,C,LFE,Ls,Rs,Lc,Rc)")
    }

    func testSixOne() {
        XCTAssertEqual(routing(.sixOne).mcaConfigString(for: .smpteBv21), "61(L,R,C,LFE,Ls,Rs,Cs)")
    }

    func testMono() {
        XCTAssertEqual(routing(.mono).mcaConfigString(for: .smpteBv21), "M(C)")
    }

    /// The one layout the library cannot label as a group: `20(L,R)` does not
    /// parse. The channels are still labelled; the group is not.
    func testStereoFallsBackToABareChannelList() {
        XCTAssertEqual(routing(.stereo).mcaConfigString(for: .smpteBv21), "L,R")
        XCTAssertFalse(routing(.stereo).mcaLabellingIsComplete(for: .smpteBv21),
                       "a 2.0 routing cannot carry a soundfield group here, and the "
                         + "export has to say so rather than ship it quietly")
    }

    // MARK: Optional channels

    func testOptionalChannelsAreAppended() {
        XCTAssertEqual(routing(.fiveOne, optional: [7, 8]).mcaConfigString(for: .smpteBv21),
                       "51(L,R,C,LFE,Ls,Rs),HI,VIN")
    }

    /// Channel-number order, not set order: two exports of one project must
    /// produce the same labelling rather than whatever the set iterates today.
    func testOptionalChannelsAreOrderedByChannelNumber() {
        let a = routing(.fiveOne, optional: [15, 7, 13]).mcaConfigString(for: .smpteBv21)
        let b = routing(.fiveOne, optional: [13, 15, 7]).mcaConfigString(for: .smpteBv21)
        XCTAssertEqual(a, "51(L,R,C,LFE,Ls,Rs),HI,DBOX,SLVS")
        XCTAssertEqual(a, b)
    }

    func testEveryOptionalChannelHasASymbol() {
        let all = Set(DCPAudioRouting.optionalChannelTable.map(\.channel))
        let s = routing(.fiveOne, optional: all).mcaConfigString(for: .smpteBv21) ?? ""
        for entry in DCPAudioRouting.optionalChannelTable {
            XCTAssertTrue(s.contains(entry.label), "\(entry.label) missing from \(s)")
        }
    }

    // MARK: Switched off

    /// The framework is optional in the model. Off must mean no string at all,
    /// not an empty one — the writer uses nil to decide whether to claim
    /// Config 4, and "" would claim it with nothing behind it.
    func testDisablingMCAProducesNoString() {
        XCTAssertNil(routing(.fiveOne, useMCA: false).mcaConfigString(for: .smpteBv21))
        XCTAssertFalse(routing(.fiveOne, useMCA: false).mcaLabellingIsComplete(for: .smpteBv21))
    }

    // MARK: What the export asks the writer for
    //
    // A 7.1 delivery shipped as ST 429-2 Configuration 5 with no MCA labels:
    // legal, and easyDCP passes it, but ClairMeta warns on every assignment
    // that is not Configuration 4 because ISDCF Doc 4 wants labels on new work.
    // The labelling code existed and was never asked for — `exportConfig`
    // returned nil for anything that was not Bv2.1, so a project with no audio
    // routing fell through to "derive a configuration from the channel count".

    /// **The b11 regression.** A plain ST 429-2 project with no audio routing —
    /// which is most of them, and was the shipped 7.1 package — asked for
    /// labelling through an "auto-optional" sentinel, got Configuration 4
    /// alongside the labels, and easyDCP failed all four compositions with
    /// "Audio Channel Format (Wild Track Format) not supported with MCA
    /// Framework". That pairing is RDD 52:2020 §10.3.1, and its footnote 4
    /// says it "is not specified in the current version of ST 429-2".
    ///
    /// Nothing to label means nothing to declare: the file keeps the Annex A
    /// configuration of its layout, which is what it did before b11.
    func testAPlainSMPTEProjectIsNotLabelledUnlessItAsks() {
        XCTAssertNil(DCPAudioRouting.exportConfig(routing: nil, profile: .smpte422))
        XCTAssertNil(DCPAudioRouting.exportConfig(routing: routing(.sevenOneDS, useMCA: false),
                                                  profile: .smpte422))
    }

    /// And when it does ask, it declares Configuration 6 — the ST 429-2 Annex
    /// A.2.2 MCA assignment (Table A.8) — never Configuration 4.
    func testTheChannelAssignmentFollowsTheProfileNotTheLabelling() {
        XCTAssertEqual(DCPAudioRouting.channelAssignmentConfig(
            routing: routing(.sevenOneDS), profile: .smpte422, labelled: true), .mca)
        XCTAssertEqual(DCPAudioRouting.channelAssignmentConfig(
            routing: routing(.sevenOneDS), profile: .smpteBv21, labelled: true), .wildTrack)
        // Unlabelled, the layout's own configuration — 7.1 DS and 7.1 SDDS are
        // both eight channels and only the routing can tell them apart.
        XCTAssertEqual(DCPAudioRouting.channelAssignmentConfig(
            routing: routing(.sevenOneSDDS), profile: .smpte422, labelled: false),
                       .sevenOneSDDS)
        XCTAssertNil(DCPAudioRouting.channelAssignmentConfig(
            routing: nil, profile: .smpte422, labelled: false),
                     "no routing: the writer derives it from the channel count")
    }

    /// InterOp never does: ST 377-4 is a SMPTE framework, and an InterOp track
    /// file uses the MXF-Interop label set.
    func testInterOpIsNeverLabelled() {
        XCTAssertNil(DCPAudioRouting.exportConfig(routing: nil, profile: .interop))
    }

    /// …and a routing does not change that. The profile test used to come
    /// after the explicit string, so an InterOp project with a routing — every
    /// routing is created with `useMCA` on — labelled its sound MXF anyway.
    func testInterOpIsNeverLabelledEvenWithARouting() {
        XCTAssertNil(DCPAudioRouting.exportConfig(routing: routing(.fiveOne),
                                                  profile: .interop))
        XCTAssertNil(routing(.fiveOne).mcaConfigString(for: .interop))
        XCTAssertFalse(routing(.fiveOne).mcaLabellingIsComplete(for: .interop))
    }

    /// Bv2.1 keeps the STRICT sentinel. Its labelling is mandatory, so a silent
    /// downgrade to the degrading one would ship the unlabelled file all over
    /// again — the exact defect three earlier attempts shipped.
    func testBv21KeepsTheStrictSentinel() {
        XCTAssertEqual(DCPAudioRouting.exportConfig(routing: nil, profile: .smpteBv21),
                       "auto")
    }

    /// An explicit routing still wins over either sentinel — and on a plain
    /// ST 429-2 package it is the ONLY thing that turns labelling on.
    func testAnExplicitRoutingWinsOverTheSentinel() {
        XCTAssertEqual(DCPAudioRouting.exportConfig(routing: routing(.sevenOneDS),
                                                    profile: .smpte422),
                       "71(L,R,C,LFE,Lss,Rss,Lrs,Rrs)")
    }

    /// Bv2.1 labels whatever the routing says, because RDD 52 §10.3.2 requires
    /// it — a routing with the framework switched off cannot opt out of it.
    func testBv21LabelsEvenWhenTheRoutingSaysNo() {
        XCTAssertEqual(DCPAudioRouting.exportConfig(routing: routing(.fiveOne, useMCA: false),
                                                    profile: .smpteBv21),
                       "auto")
    }

    /// The optional channels a profile cannot identify stay out of the string.
    /// A SMPTE 429 file has no thirteenth channel to put D-BOX on.
    func testSequentialProfilesOnlyLabelTheirOwnOptionalChannels() {
        XCTAssertEqual(routing(.fiveOne, optional: [7, 8, 13]).mcaConfigString(for: .smpte422),
                       "51(L,R,C,LFE,Ls,Rs),HI,VIN")
    }

    // MARK: Shape

    /// The channel list must match the group's own table, so the labels in the
    /// MXF and the CPL's MainSoundConfiguration describe the same layout.
    func testTheChannelListMatchesTheGroupTable() {
        for group in DCPSoundfieldGroup.allCases {
            let expected = group.channels.map(\.label)
            let s = routing(group).mcaConfigString(for: .smpteBv21) ?? ""
            let inner = s.contains("(")
                ? String(s.drop(while: { $0 != "(" }).dropFirst().prefix(while: { $0 != ")" }))
                : s
            XCTAssertEqual(inner.split(separator: ",").map(String.init), expected,
                           "\(group.rawValue): \(s)")
        }
    }

    // MARK: Wild Track Format as an explicit choice

    /// DaVinci Resolve defaults to Wild Track Format and easyDCP writes it, so
    /// it is offered — but as a CHOICE, because 1.0.0b11 shipped Configuration
    /// 4 as an unconditional default and easyDCP 4.3.4 rejected the result.
    /// Automatic must therefore still mean exactly what it meant before.
    func testAutomaticIsUnchangedFromTheOldBehaviour() {
        XCTAssertEqual(DCPAudioRouting.channelAssignmentConfig(
            routing: routing(.sevenOneDS), profile: .smpte422,
            labelled: true, assignment: .automatic), .mca)
        XCTAssertEqual(DCPAudioRouting.channelAssignmentConfig(
            routing: routing(.sevenOneSDDS), profile: .smpte422,
            labelled: false, assignment: .automatic), .sevenOneSDDS)
        XCTAssertNil(DCPAudioRouting.channelAssignmentConfig(
            routing: nil, profile: .smpte422, labelled: false, assignment: .automatic))
    }

    /// Chosen, it wins on plain ST 429-2 whether or not the file is labelled —
    /// which is the point: it is what ClairMeta's
    /// `check_sound_cpl_channel_assignments` demands, and it errors on
    /// Configurations 1, 2, 3 and 5 alike.
    func testWildTrackIsWrittenWhenChosen() {
        for labelled in [true, false] {
            XCTAssertEqual(DCPAudioRouting.channelAssignmentConfig(
                routing: routing(.fiveOne), profile: .smpte422,
                labelled: labelled, assignment: .wildTrack), .wildTrack,
                "labelled=\(labelled)")
        }
        // …and with no routing at all, which is the common case: a package
        // imported and re-exported has none.
        XCTAssertEqual(DCPAudioRouting.channelAssignmentConfig(
            routing: nil, profile: .smpte422,
            labelled: false, assignment: .wildTrack), .wildTrack)
    }

    /// Bv2.1 is not a choice — RDD 52 §10.3.1 states Configuration 4 outright —
    /// so the setting cannot talk it out of it.
    func testBv21IgnoresTheSettingAndStaysOnConfiguration4() {
        for assignment in [DCPSoundChannelAssignment.automatic, .wildTrack] {
            XCTAssertEqual(DCPAudioRouting.channelAssignmentConfig(
                routing: routing(.fiveOne), profile: .smpteBv21,
                labelled: true, assignment: assignment), .wildTrack,
                "assignment=\(assignment)")
        }
    }

    /// A fresh project has made no choice — which is a different state from
    /// having chosen `.automatic`, and the whole profile-aware default rests
    /// on the two being distinguishable.
    func testAFreshProjectHasMadeNoChoice() {
        XCTAssertNil(DCPPackagingOptions().soundChannelAssignmentChoice)
        XCTAssertNil(DCPPackagingOptions().soundChannelAssignmentRaw)
    }

    /// A SMPTE project nobody has configured declares Wild Track.
    ///
    /// It used to declare the layout's own Annex A configuration — 1 for 5.1,
    /// which is what ST 429-2 says — and ClairMeta flagged every such package:
    /// `check_sound_cpl_channel_assignments` errors on any assignment in its
    /// table (keys 1–5) that is not 4, citing RDD 52 §10.3.1 for every DCP
    /// rather than only for Bv2.1. Wild Track is also what Resolve and easyDCP
    /// write.
    func testASmpteProjectDefaultsToWildTrack() {
        XCTAssertEqual(DCPProject(title: "Film", standard: .smpte, profile: .smpte422)
            .effectiveSoundChannelAssignment, .wildTrack)
    }

    /// InterOp is left where it was: ST 377-4 and the RDD 52 reading behind
    /// this both post-date it.
    func testInterOpKeepsTheLayoutConfiguration() {
        XCTAssertEqual(DCPProject(title: "Film", standard: .interop, profile: .interop)
            .effectiveSoundChannelAssignment, .automatic)
    }

    /// The default must not overrule the operator. A lab that asks for the
    /// layout's own configuration can still have it.
    func testAnExplicitChoiceSurvivesOnSmpte() {
        var project = DCPProject(title: "Film", standard: .smpte, profile: .smpte422)
        project.packaging.soundChannelAssignment = .automatic
        XCTAssertEqual(project.effectiveSoundChannelAssignment, .automatic)
    }

    /// Projects saved before the setting existed have no key for it. A
    /// non-optional with a default still throws keyNotFound, so this is
    /// decoded through an optional — and it must land on "no choice made",
    /// so those projects pick up the profile default like any other.
    func testALegacyProjectDecodesAsNoChoice() throws {
        // Built by encoding a project that DID choose and then deleting the
        // key, rather than by hand: a hand-written fixture only proves the
        // struct decodes the keys the author happened to remember, and every
        // other stored field stays non-optional and required.
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(
            with: try JSONEncoder().encode(
                DCPPackagingOptions(soundChannelAssignment: .automatic))) as? [String: Any])
        XCTAssertNotNil(fields.removeValue(forKey: "soundChannelAssignmentRaw"),
                        "the setting must be encoded under this key for the removal to mean anything")

        let legacy = try JSONSerialization.data(withJSONObject: fields)
        let decoded = try JSONDecoder().decode(DCPPackagingOptions.self, from: legacy)
        XCTAssertNil(decoded.soundChannelAssignmentChoice)

        var project = DCPProject(title: "Film", standard: .smpte, profile: .smpte422)
        project.packaging = decoded
        XCTAssertEqual(project.effectiveSoundChannelAssignment, .wildTrack)
    }
}
