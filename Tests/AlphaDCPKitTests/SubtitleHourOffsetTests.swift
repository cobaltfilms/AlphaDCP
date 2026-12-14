import XCTest
import AlphaSubCore
import AlphaSubDCPRead
@testable import AlphaDCPKit

/// A subtitle timed against 01:00:00:00 dropped into a film that starts at
/// zero (Paul, 2026-11-10): warned about, and corrected in place.
final class SubtitleHourOffsetTests: XCTestCase {

    private func track(_ cues: [(Int, Int, Int, Int)], rate: FrameRate = .fps24, length: Int = 48) -> Track {
        var track = Track(id: UUID(), name: "FR", language: "fr")
        track.subtitles = cues.map { h, m, s, f in
            let start = Timecode(h: h, m: m, s: s, f: f, frameRate: rate)
            return Subtitle(startTime: start,
                            endTime: Timecode(totalFrames: start.totalFrames + Int64(length), frameRate: rate),
                            textBlocks: [TextBlock(plainText: "x")])
        }
        return track
    }

    func testAOneHourBaseInANinetyMinuteFilmIsFound() throws {
        let t = track([(1, 0, 2, 10), (1, 45, 0, 0), (2, 29, 0, 0)])
        let finding = try XCTUnwrap(SubtitleHourOffset.detect(in: t, filmDurationSeconds: 90 * 60))
        XCTAssertEqual(finding.hours, 1)
        XCTAssertEqual(finding.baseLabel, "01:00:00:00")
    }

    func testATenHourBaseIsFound() throws {
        let t = track([(10, 0, 5, 0), (10, 30, 0, 0)])
        XCTAssertEqual(try XCTUnwrap(SubtitleHourOffset.detect(in: t, filmDurationSeconds: 5400)).hours, 10)
    }

    /// A long film whose first line comes after the first hour is in range.
    func testALateFirstCueInALongFilmIsNotAnOffset() {
        let t = track([(1, 2, 0, 0), (1, 50, 0, 0)])
        XCTAssertNil(SubtitleHourOffset.detect(in: t, filmDurationSeconds: 2 * 3600))
    }

    func testCuesInsideTheFirstHourAreNeverAnOffset() {
        XCTAssertNil(SubtitleHourOffset.detect(in: track([(0, 0, 3, 0), (0, 59, 0, 0)]),
                                               filmDurationSeconds: 600))
        XCTAssertNil(SubtitleHourOffset.detect(in: track([]), filmDurationSeconds: nil))
    }

    /// No picture yet, so no film length: the hour is all there is to go on.
    func testWithNoFilmLengthAnHourOrMoreIsFlagged() {
        XCTAssertEqual(SubtitleHourOffset.detect(in: track([(1, 0, 4, 0)]),
                                                 filmDurationSeconds: nil)?.hours, 1)
    }

    func testRebasingKeepsMinutesSecondsAndFrames() {
        for rate in [FrameRate.fps24, .fps25, .fps23_976, .fps29_97_ndf] {
            let t = track([(1, 0, 2, 10), (1, 45, 30, 5)], rate: rate)
            let rebased = SubtitleHourOffset.rebased(t, removingHours: 1)
            XCTAssertEqual(rebased.subtitles[0].startTime,
                           Timecode(h: 0, m: 0, s: 2, f: 10, frameRate: rate), "\(rate)")
            XCTAssertEqual(rebased.subtitles[1].startTime,
                           Timecode(h: 0, m: 45, s: 30, f: 5, frameRate: rate), "\(rate)")
            XCTAssertEqual(rebased.subtitles[0].endTime.totalFrames - rebased.subtitles[0].startTime.totalFrames,
                           48, "a cue keeps its length")
            XCTAssertNil(SubtitleHourOffset.detect(in: rebased, filmDurationSeconds: 5400))
        }
    }

    func testTheFindingsStripSaysSoPlacedOnAReelOrNot() {
        let t = track([(1, 0, 2, 10), (1, 20, 0, 0)])
        var reel = DCPReel(uuid: UUID())
        reel.picture = DCPAssetRef(kind: .picture, editRateNum: 24, editRateDen: 1,
                                   intrinsicDuration: 24 * 600, duration: 24 * 600)
        let composition = DCPComposition(uuid: UUID(), standard: .smpte, title: "Film",
                                         editRateNum: 24, editRateDen: 1, reels: [reel])
        var source = DCPSubtitleSource(id: t.id, name: "FR", language: "fr",
                                       origin: .embedded(entry: "subtitles/x.json"))
        var project = DCPProject(title: "Film", compositions: [composition], subtitleSources: [source])
        XCTAssertTrue(DCPSubtitleConformance.check(project: project, tracks: [t.id: t])
            .contains { $0.kind == "timebase_offset" })

        // Placing a subtitle on a reel binds it to that reel. The warning must
        // survive that: it is the moment the subtitle becomes an hour late.
        source.binding = .reelLocal(compositionID: composition.uuid, reelIndex: 0)
        project.subtitleSources = [source]
        XCTAssertTrue(DCPSubtitleConformance.check(project: project, tracks: [t.id: t])
            .contains { $0.kind == "timebase_offset" })

        // And it goes once the cues are back where the reel is.
        let rebased = SubtitleHourOffset.rebased(t, removingHours: 1)
        XCTAssertFalse(DCPSubtitleConformance.check(project: project, tracks: [t.id: rebased])
            .contains { $0.kind == "timebase_offset" })
    }

    /// A DCP subtitle document that declares StartTime 01:00:00:00 is taken
    /// back to zero by the export through the track's own offset. Rebasing it
    /// here as well would shift it twice, to negative times.
    func testADocumentThatDeclaresItsOwnStartTimeIsNotAnOffset() {
        var t = track([(1, 0, 2, 10), (1, 20, 0, 0)])
        t.timecodeOffset = Timecode(h: 1, m: 0, s: 0, f: 0, frameRate: .fps24)
        XCTAssertNil(SubtitleHourOffset.detect(in: t, filmDurationSeconds: 5400))
    }
}
