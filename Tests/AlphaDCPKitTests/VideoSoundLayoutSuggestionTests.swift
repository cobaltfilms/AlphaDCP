import XCTest
import AlphaSubDCPNaming
@testable import AlphaDCPKit

/// What Import Video proposes for a video's own sound.
final class VideoSoundLayoutSuggestionTests: XCTestCase {

    private func suggestion(_ tracks: [Int]) -> DCPSoundfieldGroup? {
        DCPVideoAudio.Layout(channelsPerTrack: tracks).suggestedSoundfieldGroup
    }

    /// The report (2026-11-23): a ProRes master with a 5.1 track and its
    /// stereo downmix was offered as 7.1 DS, downmix in the rear surrounds.
    func testAFiveOneTrackWithAStereoTrackIsFiveOne() {
        XCTAssertEqual(suggestion([6, 2]), .fiveOne)
        XCTAssertEqual(suggestion([6, 2, 2]), .fiveOne)
        XCTAssertEqual(suggestion([8, 2]), .sevenOneDS)
    }

    /// Found in the checks of 2026-12-30: two real clips in seven carry the
    /// stereo track first, and were proposed as stereo with the 5.1 unused.
    func testAFiveOneTrackAfterAStereoTrackIsStillTheMix() {
        XCTAssertEqual(suggestion([2, 6]), .fiveOne)
        XCTAssertEqual(suggestion([2, 2, 6]), .fiveOne)
        XCTAssertEqual(suggestion([2, 8]), .sevenOneDS)
        XCTAssertEqual(suggestion([2, 1]), .stereo, "no track of six or more: the first one")
    }

    /// A track of ten, twelve or sixteen channels is no layout that can be
    /// named: it does not decide, and the first track does, as it always
    /// did. (Taken as "the mix", it left the sheet on 5.1 with the stereo
    /// track on left and right and four channels of the big one beside them.)
    func testATrackThatIsNoKnownLayoutDoesNotDecide() {
        XCTAssertEqual(suggestion([2, 16]), .stereo)
        XCTAssertEqual(suggestion([2, 10]), .stereo)
        XCTAssertEqual(suggestion([2, 12, 6]), .fiveOne, "the 5.1 behind it still does")
    }

    private func map(_ tracks: [Int], _ group: DCPSoundfieldGroup, _ profile: DCPProfile = .smpteBv21) -> [Int: Int] {
        DCPVideoAudio.Layout(channelsPerTrack: tracks).proposedChannelMap(for: group, profile: profile)
    }

    /// The map the sheet opens with: the layout's n-th channel reads the
    /// n-th channel of its track. Keys are the track file's channels.
    func testTheLayoutsChannelsTakeTheirTracksChannelsInOrder() {
        XCTAssertEqual(map([6], .fiveOne), [1: 1, 2: 2, 3: 3, 4: 4, 5: 5, 6: 6])
        XCTAssertEqual(map([2], .stereo), [1: 1, 2: 2])
        XCTAssertEqual(map([2, 6], .fiveOne), [1: 3, 2: 4, 3: 5, 4: 6, 5: 7, 6: 8],
                       "the 5.1 track of “stereo, then 5.1”")
        XCTAssertEqual(map([6, 2], .stereo), [1: 7, 2: 8], "the downmix")
        XCTAssertEqual(map([1, 1, 1, 1, 1, 1], .fiveOne), [1: 1, 2: 2, 3: 3, 4: 4, 5: 5, 6: 6])
        XCTAssertEqual(map([], .fiveOne), [:])
    }

    /// Bv2.1 writes sixteen channels: mono's centre is the third and the
    /// rear pair of 7.1 the eleventh and twelfth. Counted by those places, a
    /// mono video came in with no sound at all and a 7.1 one without its
    /// rear surrounds.
    func testChannelsThatSitFurtherInTheTrackFileAreStillFilled() {
        XCTAssertEqual(map([1], .mono), [3: 1])
        XCTAssertEqual(map([1, 2], .mono), [3: 1])
        XCTAssertEqual(map([8], .sevenOneDS), [1: 1, 2: 2, 3: 3, 4: 4, 5: 5, 6: 6, 11: 7, 12: 8])
        XCTAssertEqual(map([2, 8], .sevenOneDS), [1: 3, 2: 4, 3: 5, 4: 6, 5: 7, 6: 8, 11: 9, 12: 10])
        XCTAssertEqual(map([7], .sixOne), [1: 1, 2: 2, 3: 3, 4: 4, 5: 5, 6: 6, 11: 7])
        // A layout wider than the track: as far as the track goes.
        XCTAssertEqual(map([2], .fiveOne), [1: 1, 2: 2])
    }

    /// A profile that writes only the layout's channels keys them the same.
    func testTheMapIsTheSameWhateverTheProfile() {
        for profile in DCPProfile.allCases {
            XCTAssertEqual(map([1], .mono, profile), [3: 1], "\(profile)")
            XCTAssertEqual(map([2, 6], .fiveOne, profile), [1: 3, 2: 4, 3: 5, 4: 6, 5: 7, 6: 8], "\(profile)")
            XCTAssertEqual(map([8], .sevenOneDS, profile),
                           [1: 1, 2: 2, 3: 3, 4: 4, 5: 5, 6: 6, 11: 7, 12: 8], "\(profile)")
        }
    }

    private func span(_ tracks: [Int], _ group: DCPSoundfieldGroup) -> [Int] {
        let span = DCPVideoAudio.Layout(channelsPerTrack: tracks).channelSpan(for: group)
        return [span.first, span.count]
    }

    /// The channels a layout is read from are those of the track that is
    /// that layout, not the first ones of the file.
    func testALayoutIsReadFromTheTrackThatIsThatLayout() {
        XCTAssertEqual(span([2, 6], .fiveOne), [2, 6], "channels 3 to 8")
        XCTAssertEqual(span([2, 6], .stereo), [0, 2])
        XCTAssertEqual(span([6, 2], .fiveOne), [0, 6])
        XCTAssertEqual(span([6, 2], .stereo), [6, 2], "the downmix, not the 5.1's left and right")
        XCTAssertEqual(span([6, 2], .sevenOneDS), [0, 8], "no such track: from the start, as before")
    }

    func testOneMixSplitOverItsTracksIsReadFromTheStart() {
        XCTAssertEqual(span([6], .fiveOne), [0, 6])
        XCTAssertEqual(span([1, 1, 1, 1, 1, 1], .fiveOne), [0, 6])
        XCTAssertEqual(span([2, 2, 2], .stereo), [0, 6], "the layout chosen takes what it has slots for")
        XCTAssertEqual(span([], .fiveOne), [0, 0])
    }

    func testOneInterleavedTrackGoesByItsChannelCount() {
        XCTAssertEqual(suggestion([6]), .fiveOne)
        XCTAssertEqual(suggestion([8]), .sevenOneDS)
        XCTAssertEqual(suggestion([2]), .stereo)
    }

    func testAMixSplitIntoMonoTracksOrPairsAddsUp() {
        XCTAssertEqual(suggestion([1, 1, 1, 1, 1, 1]), .fiveOne)
        XCTAssertEqual(suggestion([2, 2, 2]), .fiveOne)
        XCTAssertEqual(suggestion([2, 2, 2, 2]), .sevenOneDS)
    }

    func testNoTrackSuggestsNothing() {
        XCTAssertNil(suggestion([]))
    }
}
