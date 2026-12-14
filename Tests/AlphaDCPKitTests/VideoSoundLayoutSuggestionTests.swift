import XCTest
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
        XCTAssertEqual(suggestion([2, 6]), .stereo, "the first track is the mix")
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
