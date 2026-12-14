import XCTest
import AlphaSubCore
import AlphaSubDCPNaming
import AlphaSubDCPRead
@testable import AlphaDCPKit

// MARK: - Subtitle conformance findings, at import rather than after delivery
//
// The package that provoked this shipped, and easyDCP then said:
//
//   "Timed Text Spots shall have a minimum duration of 15 frames and a gap of
//    at least two frames inbetween each other."
//   Spotnumber "18" / "19" / "45" has a duration of less then 15 frames.
//
// Everything needed to say that was in the cues at the moment they were
// imported. These tests hold the line that we say it then.

final class DCPSubtitleConformanceTests: XCTestCase {

    // MARK: Fixtures

    private func cue(_ start: Int, _ end: Int, _ text: String = "Bonjour",
                     rate: FrameRate = .fps24) -> Subtitle {
        Subtitle(startTime: Timecode(totalFrames: Int64(start), frameRate: rate),
                 endTime: Timecode(totalFrames: Int64(end), frameRate: rate),
                 textBlocks: [TextBlock(plainText: text)])
    }

    /// A project with one composition-time subtitle source carrying `cues`.
    private func project(_ cues: [Subtitle],
                         standard: DCPStandard = .smpte,
                         editRateNum: Int = 24)
        -> (DCPProject, [UUID: Track], UUID) {
        let id = UUID()
        var track = Track(id: id, name: "FR", language: LanguageCode("fr"))
        track.frameRate = cues.first?.startTime.frameRate ?? .fps24
        track.subtitles = cues

        let picture = DCPAssetRef(uuid: UUID(), kind: .picture,
                                  editRateNum: editRateNum,
                                  intrinsicDuration: 14400, duration: 14400)
        let composition = DCPComposition(uuid: UUID(), standard: standard,
                                         title: "Probe",
                                         reels: [DCPReel(picture: picture)])
        let source = DCPSubtitleSource(id: id, name: "FR", language: "fr",
                                       origin: .embedded(entry: "s.json"),
                                       cachedCueCount: cues.count,
                                       compositionID: composition.uuid)
        let project = DCPProject(title: "Probe", standard: standard,
                                 compositions: [composition],
                                 subtitleSources: [source])
        return (project, [id: track], id)
    }

    private func kinds(_ issues: [DCPSubtitleConformance.Issue]) -> Set<String> {
        Set(issues.map(\.kind))
    }

    // MARK: The reported defect

    /// 14 frames at 24 fps — one frame under. This is the finding easyDCP
    /// produced after the DCP was built.
    func testAShortSpotIsFlagged() {
        let (p, t, _) = project([cue(0, 14)])
        let issues = DCPSubtitleConformance.check(project: p, tracks: t)

        XCTAssertTrue(kinds(issues).contains("cueTooShort"), "\(issues.map(\.title))")
        XCTAssertEqual(issues.first?.cueNumbers, [1],
                       "the finding must name the spot, the way easyDCP names it")
    }

    /// Exactly 15 frames conforms. An off-by-one here would flag correct
    /// packages, which is the fastest way to teach someone to ignore the strip.
    func testExactlyFifteenFramesIsClean() {
        let (p, t, _) = project([cue(0, 15)])
        XCTAssertFalse(kinds(DCPSubtitleConformance.check(project: p, tracks: t))
                        .contains("cueTooShort"))
    }

    /// The other half of the same easyDCP sentence, and the half that was
    /// never checked at all: `minGapFrames` was declared for Netflix only, so
    /// no DCP export has ever been measured against it.
    func testAOneFrameGapIsFlagged() {
        let (p, t, _) = project([cue(0, 48), cue(49, 96)])
        let issues = DCPSubtitleConformance.check(project: p, tracks: t)

        XCTAssertTrue(kinds(issues).contains("gapTooSmall"), "\(issues.map(\.title))")
    }

    func testATwoFrameGapIsClean() {
        let (p, t, _) = project([cue(0, 48), cue(50, 96)])
        XCTAssertFalse(kinds(DCPSubtitleConformance.check(project: p, tracks: t))
                        .contains("gapTooSmall"))
    }

    /// Butted cues used to be waved through here on the theory that zero gap is
    /// not a small gap. It is the smallest one there is: the same frame ends
    /// one cue and starts the next, and easyDCP's sentence asks for "a gap of
    /// at least two frames inbetween each other" without carving out zero.
    func testButtedCuesAreFlagged() {
        let (p, t, _) = project([cue(0, 48), cue(48, 96)])
        XCTAssertTrue(kinds(DCPSubtitleConformance.check(project: p, tracks: t))
                        .contains("gapTooSmall"))
    }

    func testAConformantTrackProducesNothing() {
        let (p, t, _) = project([cue(0, 48), cue(60, 108), cue(120, 168)])
        XCTAssertEqual(DCPSubtitleConformance.check(project: p, tracks: t).count, 0)
    }

    // MARK: Which spec applies

    /// The package standard decides, not the file the cues came from. An SRT
    /// dropped into a SMPTE project will be written as ST 428-7 and has to
    /// meet ST 428-7's constraints — SRT has no spec here at all, so judging
    /// by origin means judging by nothing.
    func testTheStandardChoosesTheSpec() {
        XCTAssertEqual(DCPSubtitleConformance.formatID(for: .smpte), .dcp_smpte)
        XCTAssertEqual(DCPSubtitleConformance.formatID(for: .interop), .dcp_interop)
    }

    func testInterOpIsCheckedToo() {
        let (p, t, _) = project([cue(0, 10)], standard: .interop)
        XCTAssertTrue(kinds(DCPSubtitleConformance.check(project: p, tracks: t))
                        .contains("cueTooShort"))
    }

    // MARK: Frame rate

    /// 15 frames is 0.600 s at 25 fps and 0.625 s at 24 fps. A cue of 0.61 s
    /// conforms in one composition and not in the other, so the rate the
    /// PACKAGE runs at has to win over the rate the file was authored at —
    /// otherwise the strip and the export disagree about the same track.
    func testTheCompositionRateIsUsedNotTheFileRate() {
        // 16 frames at 25 fps = 0.64 s. Authored at 25, delivered at 24, that
        // is 15.36 frames — still conformant.
        let cues = [cue(0, 16, rate: .fps25)]
        let (p24, t24, _) = project(cues, editRateNum: 24)
        XCTAssertFalse(kinds(DCPSubtitleConformance.check(project: p24, tracks: t24))
                        .contains("cueTooShort"))

        // 14 frames at 25 fps = 0.56 s → 13.4 frames at 24. Short either way.
        let (pShort, tShort, _) = project([cue(0, 14, rate: .fps25)], editRateNum: 24)
        XCTAssertTrue(kinds(DCPSubtitleConformance.check(project: pShort, tracks: tShort))
                        .contains("cueTooShort"))
    }

    /// Retiming for measurement must not move the cue in wall-clock time.
    func testRetimingPreservesWallClockTiming() {
        let cues = [cue(50, 100, rate: .fps25)]   // 2.000 s → 4.000 s
        let (p, t, _) = project(cues, editRateNum: 24)
        _ = DCPSubtitleConformance.check(project: p, tracks: t)

        // The check is pure — the caller's track is untouched.
        XCTAssertEqual(t.values.first?.subtitles.first?.startTime.frameRate, .fps25)
        XCTAssertEqual(t.values.first?.subtitles.first?.startTime.seconds ?? 0, 2.0, accuracy: 0.001)
    }

    // MARK: Identity — the finding has to be actionable

    func testEachIssueNamesItsSource() {
        let (p, t, id) = project([cue(0, 5)])
        let issue = DCPSubtitleConformance.check(project: p, tracks: t).first

        XCTAssertEqual(issue?.sourceID, id)
        XCTAssertEqual(issue?.sourceName, "FR")
        XCTAssertEqual(issue?.compositionID, p.compositions.first?.uuid,
                       "clicking the finding has to be able to select something")
    }

    func testAnIssueCarriesAFix() {
        let (p, t, _) = project([cue(0, 5)])
        let issue = DCPSubtitleConformance.check(project: p, tracks: t).first
        XCTAssertFalse(issue?.fix.isEmpty ?? true,
                       "a finding without a remedy is just a complaint")
    }

    // MARK: Volume

    /// A 2,000-cue track authored to no spec can produce thousands of issues.
    /// "1,847 warnings" tells the operator less than "20, and 1,827 more".
    func testOutputIsCappedPerSourceAndSaysSo() {
        let cues = (0..<200).map { cue($0 * 100, $0 * 100 + 5) }
        let (p, t, _) = project(cues)
        let issues = DCPSubtitleConformance.check(project: p, tracks: t,
                                                  maxIssuesPerSource: 20)

        XCTAssertEqual(issues.count, 21, "20 issues plus the truncation note")
        XCTAssertEqual(issues.last?.kind, "truncated")
        XCTAssertTrue(issues.last?.title.contains("180") == true, "\(issues.last?.title ?? "")")
    }

    /// The cap is per source, so a second track's problems are never hidden by
    /// the first track's volume.
    func testTheCapIsPerSourceNotOverall() {
        let (p1, t1, _) = project((0..<50).map { cue($0 * 100, $0 * 100 + 5) })
        var p = p1
        var t = t1

        let secondID = UUID()
        var second = Track(id: secondID, name: "NL", language: LanguageCode("nl"))
        second.frameRate = .fps24
        second.subtitles = [cue(0, 5)]
        t[secondID] = second
        p.subtitleSources.append(DCPSubtitleSource(
            id: secondID, name: "NL", language: "nl",
            origin: .embedded(entry: "n.json"), cachedCueCount: 1,
            compositionID: p.compositions.first?.uuid))

        let issues = DCPSubtitleConformance.check(project: p, tracks: t,
                                                  maxIssuesPerSource: 5)
        XCTAssertTrue(issues.contains { $0.sourceID == secondID },
                      "the second track's finding must survive the first's volume")
    }

    // MARK: Nothing to say

    func testASourceWithNoLoadedTrackIsSkipped() {
        let (p, _, _) = project([cue(0, 5)])
        XCTAssertTrue(DCPSubtitleConformance.check(project: p, tracks: [:]).isEmpty,
                      "a source whose cues are not loaded cannot be judged")
    }

    func testAnEmptyTrackIsSkipped() {
        let (p, t, id) = project([])
        var tracks = t
        tracks[id]?.subtitles = []
        XCTAssertTrue(DCPSubtitleConformance.check(project: p, tracks: tracks).isEmpty)
    }
}
