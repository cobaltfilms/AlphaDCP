import XCTest
import AlphaSubDCPNaming
@testable import AlphaDCPKit

// MARK: - Importing a multichannel file fills the whole soundfield group
//
// Picking one 5.1 file and getting one channel is the bug this covers. The
// operator then has to pick the same file five more times and set "channel of
// source" by hand on each — six chances to transpose Ls and Rs, and nothing in
// the resulting package says you got it wrong. easyDCP fans the file out for
// you; so must we.
//
// The rule is deliberately narrow: fill forward from the slot the operator
// clicked, channel for channel, and stop at the end of either the group or the
// file. The clicked slot always takes the new file; the slots it fans into
// never displace an earlier deliberate choice.

final class AudioSpreadTests: XCTestCase {

    private func routing(_ group: DCPSoundfieldGroup) -> DCPAudioRouting {
        DCPAudioRouting(soundfieldGroup: group)
    }

    private func map(_ r: DCPAudioRouting) -> [Int: (String, Int)] {
        r.assignments.compactMapValues { a in
            a.sourcePath.map { ($0, a.channelInFile) }
        }
    }

    // MARK: The whole point

    func testASixChannelFileFillsAllSixSlotsOfA51Group() {
        var r = routing(.fiveOne)
        r.spread(file: "/tmp/mix.mxf", channels: 6, startingAt: 1)

        for (slot, source) in [1: 1, 2: 2, 3: 3, 4: 4, 5: 5, 6: 6] {
            XCTAssertEqual(r.assignments[slot]?.sourcePath, "/tmp/mix.mxf",
                           "channel \(slot) was left empty")
            XCTAssertEqual(r.assignments[slot]?.channelInFile, source,
                           "channel \(slot) reads the wrong channel of the file")
        }
    }

    /// 7.1 DS puts Lrs/Rrs on 11 and 12, not 7 and 8 — the group's own table is
    /// the order to follow, never `startingAt + n`.
    func testAnEightChannelFileFollowsTheGroupTableNotTheChannelNumbers() {
        var r = routing(.sevenOneDS)
        r.spread(file: "/tmp/71.wav", channels: 8, startingAt: 1)

        XCTAssertEqual(map(r).mapValues(\.1),
                       [1: 1, 2: 2, 3: 3, 4: 4, 5: 5, 6: 6, 11: 7, 12: 8])
        XCTAssertNil(r.assignments[7]?.sourcePath,
                     "HI is not part of the soundfield group and must stay untouched")
    }

    /// 6.1's seventh channel is Cs on slot 11.
    func testSixOneReachesSlotEleven() {
        var r = routing(.sixOne)
        r.spread(file: "/tmp/61.wav", channels: 7, startingAt: 1)
        XCTAssertEqual(map(r).mapValues(\.1), [1: 1, 2: 2, 3: 3, 4: 4, 5: 5, 6: 6, 11: 7])
    }

    // MARK: Where it stops

    func testAStereoFileIntoA51GroupFillsOnlyTwoSlots() {
        var r = routing(.fiveOne)
        r.spread(file: "/tmp/lr.wav", channels: 2, startingAt: 1)

        XCTAssertEqual(map(r).mapValues(\.1), [1: 1, 2: 2])
        XCTAssertNil(r.assignments[3]?.sourcePath,
                     "a 2.0 source must not silently claim C — the rest stays for "
                       + "the operator to fill or leave silent")
    }

    /// More channels than the group has slots: the surplus is dropped rather
    /// than spilling into the optional channels, where it would land on HI and
    /// VIN and ship a package narrating over itself.
    func testASixteenChannelFileDoesNotSpillPastTheGroup() {
        var r = routing(.fiveOne)
        r.spread(file: "/tmp/16.mxf", channels: 16, startingAt: 1)

        XCTAssertEqual(Set(map(r).keys), [1, 2, 3, 4, 5, 6])
    }

    /// Dropping a file on Ls fills Ls and Rs, not L and R. The operator chose
    /// where it starts.
    func testItStartsWhereTheOperatorClicked() {
        var r = routing(.fiveOne)
        r.spread(file: "/tmp/surrounds.wav", channels: 2, startingAt: 5)

        XCTAssertEqual(map(r).mapValues(\.1), [5: 1, 6: 2])
    }

    /// A slot outside the group — an optional channel like HI — spreads
    /// nothing. The group table is the only thing this walks.
    func testStartingOutsideTheGroupAssignsNothing() {
        var r = routing(.fiveOne)
        r.spread(file: "/tmp/hi.wav", channels: 2, startingAt: 7)

        XCTAssertTrue(map(r).isEmpty)
    }

    // MARK: What it must not overwrite

    /// Stems arrive one at a time. Importing a bed must not undo the L/R that
    /// came from a different file a minute earlier — except at the slot the
    /// operator actually clicked, which is an instruction, not a collision.
    func testItSkipsSlotsAlreadyFedByAnotherFile() {
        var r = routing(.fiveOne)
        r.spread(file: "/tmp/lr.wav", channels: 2, startingAt: 1)
        r.spread(file: "/tmp/mix.mxf", channels: 6, startingAt: 1)

        XCTAssertEqual(map(r)[1]?.0, "/tmp/mix.mxf", "the clicked slot")
        XCTAssertEqual(map(r)[2]?.0, "/tmp/lr.wav", "R must survive the fan-out")
        XCTAssertEqual(map(r)[3]?.0, "/tmp/mix.mxf")
    }

    /// …but the source channel still advances across the slots it skipped, or
    /// the six-channel mix would feed its C into LFE and shift the whole bed.
    func testSkippedSlotsStillConsumeTheirSourceChannel() {
        var r = routing(.fiveOne)
        r.spread(file: "/tmp/lr.wav", channels: 2, startingAt: 1)
        r.spread(file: "/tmp/mix.mxf", channels: 6, startingAt: 1)

        XCTAssertEqual(map(r).mapValues(\.1), [1: 1, 2: 2, 3: 3, 4: 4, 5: 5, 6: 6],
                       "channel N of the mix must reach slot N even when earlier "
                         + "slots were already taken")
    }

    /// Re-importing the SAME file does overwrite: that is a correction, not a
    /// collision.
    func testReimportingTheSameFileRewritesItsOwnSlots() {
        var r = routing(.fiveOne)
        r.spread(file: "/tmp/mix.mxf", channels: 6, startingAt: 1)
        r.spread(file: "/tmp/mix.mxf", channels: 2, startingAt: 3)

        XCTAssertEqual(map(r)[3]?.1, 1)
        XCTAssertEqual(map(r)[4]?.1, 2)
    }

    /// The clicked slot is always written, even if another file holds it —
    /// otherwise "assign this file here" would do nothing at all, which is the
    /// one outcome the operator can neither see nor explain.
    func testTheClickedSlotIsAlwaysOverwritten() {
        var r = routing(.fiveOne)
        r.spread(file: "/tmp/first.wav", channels: 6, startingAt: 1)
        r.spread(file: "/tmp/second.wav", channels: 1, startingAt: 3)

        XCTAssertEqual(map(r)[3]?.0, "/tmp/second.wav")
    }

    /// An explicit silence is as deliberate as a file. Someone who muted the
    /// LFE on purpose does not expect the next import to un-mute it — and if
    /// they do want it back, clicking that slot is one gesture away.
    func testAnExplicitSilenceIsNotOverwritten() {
        var r = routing(.fiveOne)
        r.assignments[4] = DCPChannelAssignment(isSilence: true)
        r.spread(file: "/tmp/mix.mxf", channels: 6, startingAt: 1)

        XCTAssertEqual(r.assignments[4]?.isSilence, true)
        XCTAssertNil(r.assignments[4]?.sourcePath)
        XCTAssertEqual(map(r)[5]?.1, 5, "and the bed below it must not shift up")
    }

    /// Clicking the silenced slot itself does replace it.
    func testClickingASilencedSlotReplacesIt() {
        var r = routing(.fiveOne)
        r.assignments[4] = DCPChannelAssignment(isSilence: true)
        r.spread(file: "/tmp/lfe.wav", channels: 1, startingAt: 4)

        XCTAssertEqual(r.assignments[4]?.isSilence, false)
        XCTAssertEqual(r.assignments[4]?.sourcePath, "/tmp/lfe.wav")
    }

    // MARK: Metadata

    /// `validate()` flags a channelInFile outside the source's channel count,
    /// so the count has to be recorded or a correct routing reports as broken.
    func testItRecordsTheSourceChannelCount() throws {
        // A real file, because `validate()` checks the source still exists —
        // and the point here is that a fanned-out routing validates clean.
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("spread-\(UUID().uuidString).wav")
        try Data([0]).write(to: file)
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }

        var r = routing(.fiveOne)
        r.spread(file: file.path, channels: 6, startingAt: 1) { a, _ in
            a.sourceSampleRateHz = 48_000
        }

        for slot in [1, 2, 3, 4, 5, 6] {
            XCTAssertEqual(r.assignments[slot]?.sourceChannelCount, 6)
        }
        XCTAssertTrue(r.validate(for: .smpteBv21).isEmpty, "\(r.validate(for: .smpteBv21))")
    }

    func testTheCallerCanStampPerSlotMetadata() {
        var r = routing(.fiveOne)
        r.spread(file: "/tmp/mix.mxf", channels: 6, startingAt: 1) { a, _ in
            a.bitDepth = 24
            a.sourceSampleRateHz = 48_000
        }

        XCTAssertEqual(r.assignments[6]?.bitDepth, 24)
        XCTAssertEqual(r.assignments[6]?.sourceSampleRateHz, 48_000)
    }

    // MARK: Mono

    /// Mono's single channel is C on slot 3, and a mono file dropped there
    /// fills exactly one slot.
    func testMono() {
        var r = routing(.mono)
        r.spread(file: "/tmp/c.wav", channels: 1, startingAt: 3)
        XCTAssertEqual(map(r).mapValues(\.1), [3: 1])
    }
}

// MARK: - Auto-assign reads the container, not just the filename
//
// The sound essence of an existing DCP is called `AUDIO_<uuid>.mxf`. There is
// no `_L`, no `.5.1.`, nothing for the filename hints to match — so every one
// of them came back as "could not place", on the one import path where the
// channel layout is knowable for certain.

extension AudioSpreadTests {

    private func url(_ name: String) -> URL { URL(fileURLWithPath: "/tmp/\(name)") }

    func testAnUnnamedSixChannelFileIsFannedAcrossTheGroup() {
        var r = routing(.fiveOne)
        let leftovers = r.autoAssign(files: [url("AUDIO_8c84cdc3.mxf")], profile: .smpteBv21) { _ in 6 }

        XCTAssertTrue(leftovers.isEmpty, "\(leftovers)")
        XCTAssertEqual(map(r).mapValues(\.1), [1: 1, 2: 2, 3: 3, 4: 4, 5: 5, 6: 6])
    }

    /// The container wins over the label. A file someone called `mix_L.wav`
    /// that turns out to hold six channels is a six-channel bed.
    func testTheChannelCountOverridesTheFilenameHint() {
        var r = routing(.fiveOne)
        _ = r.autoAssign(files: [url("mix_L.wav")], profile: .smpteBv21) { _ in 6 }

        XCTAssertEqual(Set(map(r).keys), [1, 2, 3, 4, 5, 6])
    }

    /// Mono files still go by name — that is what the hints are for.
    func testMonoStemsStillFollowTheirSuffix() {
        var r = routing(.fiveOne)
        let leftovers = r.autoAssign(files: [url("reel1_C.wav"), url("reel1_LFE.wav")], profile: .smpteBv21) { _ in 1 }

        XCTAssertTrue(leftovers.isEmpty)
        XCTAssertEqual(map(r)[3]?.0, "/tmp/reel1_C.wav")
        XCTAssertEqual(map(r)[4]?.0, "/tmp/reel1_LFE.wav")
    }

    /// No probe available (a format we cannot read) behaves exactly as before.
    func testWithoutAProbeItFallsBackToTheFilenameHints() {
        var r = routing(.fiveOne)
        XCTAssertEqual(r.autoAssign(files: [url("AUDIO_8c84cdc3.mxf")], profile: .smpteBv21).count, 1)
        XCTAssertTrue(map(r).isEmpty)
    }

    /// A bed that would land on top of existing work is reported, not guessed
    /// at: there is no clicked slot here to read an intent from.
    func testABedIsNotPlacedOverAPartlyFilledGroup() {
        var r = routing(.fiveOne)
        r.spread(file: "/tmp/lr.wav", channels: 2, startingAt: 1)
        let leftovers = r.autoAssign(files: [url("bed.mxf")], profile: .smpteBv21) { _ in 6 }

        XCTAssertEqual(leftovers.map(\.lastPathComponent), ["bed.mxf"])
        XCTAssertEqual(map(r)[1]?.0, "/tmp/lr.wav")
    }
}
