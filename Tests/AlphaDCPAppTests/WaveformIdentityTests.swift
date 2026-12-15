import XCTest
import AlphaSubDCPRead
import AlphaSubWaveform
@testable import AlphaDCPApp

/// A duplicated CPL carries the same sound as its source, so it must not
/// send the timeline back to analysing the whole feature (#35).
@MainActor
final class WaveformIdentityTests: XCTestCase {

    private func composition(sound: DCPAssetRef?) -> DCPComposition {
        let reel = DCPReel(sound: sound)
        return DCPComposition(standard: .smpte, title: "Example", reels: [reel])
    }

    private func soundRef(_ path: String) -> DCPAssetRef {
        DCPAssetRef(kind: .sound, editRateNum: 24, intrinsicDuration: 240,
                    duration: 240, filePath: path)
    }

    func testADuplicateHasTheSameWaveformIdentity() {
        let source = composition(sound: soundRef("sound_reel1.mxf"))
        // What Duplicate CPL does: a new id, new reel ids, the same media.
        var copy = source
        copy.uuid = UUID()
        copy.title = "Example copy"
        for r in copy.reels.indices { copy.reels[r].uuid = UUID() }

        XCTAssertEqual(TimelineWaveformStore.identity(of: copy),
                       TimelineWaveformStore.identity(of: source))
    }

    func testAnotherSoundIsAnotherIdentity() {
        let source = composition(sound: soundRef("sound_reel1.mxf"))
        var other = source
        other.reels[0].sound = soundRef("sound_reel1_v2.mxf")
        XCTAssertNotEqual(TimelineWaveformStore.identity(of: other),
                          TimelineWaveformStore.identity(of: source))

        var retimed = source
        retimed.reels[0].sound?.duration = 200
        XCTAssertNotEqual(TimelineWaveformStore.identity(of: retimed),
                          TimelineWaveformStore.identity(of: source))
    }

    func testTheCacheKeepsTheMostRecentAnalyses() {
        func peaks(_ n: Int) -> MultiChannelPeaks {
            MultiChannelPeaks(channelCount: n, sampleRate: 48_000, duration: 1,
                              bucketsPerSecond: 1, peaks: Array(repeating: [0], count: n),
                              rms: Array(repeating: [0], count: n))
        }
        var cache = WaveformPeaksCache(capacity: 2)
        cache.store(peaks(1), for: "a")
        cache.store(peaks(2), for: "b")
        XCTAssertEqual(cache.peaks(for: "a")?.channelCount, 1)
        cache.store(peaks(3), for: "c")
        XCTAssertNil(cache.peaks(for: "a"), "the oldest goes first")
        XCTAssertEqual(cache.peaks(for: "b")?.channelCount, 2)
        XCTAssertEqual(cache.peaks(for: "c")?.channelCount, 3)
        // Storing a key again refreshes it rather than duplicating it.
        cache.store(peaks(4), for: "b")
        XCTAssertEqual(cache.keys, ["c", "b"])
        XCTAssertEqual(cache.peaks(for: "b")?.channelCount, 4)
    }
}
