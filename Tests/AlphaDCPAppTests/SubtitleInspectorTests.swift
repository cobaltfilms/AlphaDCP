import XCTest
import SwiftUI
import AlphaSubCore
@testable import AlphaDCPApp

/// The subtitle inspector's row-building and search/sort — extracted from the
/// view body as `static` functions so they are testable without a running app.
final class SubtitleInspectorTests: XCTestCase {

    private func cue(_ text: String, start: Double, end: Double) -> Subtitle {
        Subtitle(startTime: Timecode.fromSeconds(start, frameRate: .fps24),
                 endTime: Timecode.fromSeconds(end, frameRate: .fps24),
                 textBlocks: [TextBlock(plainText: text)])
    }

    private func row(_ text: String, timeIn: Double) -> SubtitleInspector.Row {
        SubtitleInspector.Row(id: UUID(), spotNumber: 1, hasSpotNumber: false,
                              text: text, fullText: text, plainText: text,
                              durationSeconds: 1, timeInSeconds: timeIn,
                              timeOutSeconds: timeIn + 1, seekSeconds: timeIn,
                              durationString: "", timeInString: "", timeOutString: "")
    }

    // MARK: Row building

    /// Time columns are pre-rendered as SMPTE HH:MM:SS:FF on the composition's
    /// frame grid, not formatted by hand.
    func testMakeRowsRendersSMPTEStringsAtFrameRate() {
        let rows = SubtitleInspector.makeRows(cues: [cue("Hello", start: 1.0, end: 2.5)],
                                              frameRate: .fps24)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].timeInString, "00:00:01:00")
        XCTAssertEqual(rows[0].timeOutString, "00:00:02:12")
        XCTAssertEqual(rows[0].durationString, "00:00:01:12")
        XCTAssertEqual(rows[0].timeInSeconds, 1.0, accuracy: 0.001)
        XCTAssertEqual(rows[0].timeOutSeconds, 2.5, accuracy: 0.001)
    }

    /// Multi-line cues get a visible separator in the single-line cell while
    /// the tooltip keeps the original line breaks.
    func testMakeRowsJoinsMultilineTextForDisplay() {
        let rows = SubtitleInspector.makeRows(
            cues: [cue("Line one\nLine two", start: 0, end: 2)], frameRate: .fps24)
        XCTAssertEqual(rows[0].text, "Line one ⏎ Line two")
        XCTAssertEqual(rows[0].fullText, "Line one\nLine two")
    }

    // MARK: Filtering

    /// Search is case- AND diacritic-insensitive (localizedStandardContains).
    func testFilterIsCaseAndDiacriticInsensitive() {
        let rows = [row("Café au lait", timeIn: 0), row("Espresso", timeIn: 2)]
        let result = SubtitleInspector.filterAndSort(
            rows: rows, searchText: "CAFE",
            sortOrder: [KeyPathComparator(\SubtitleInspector.Row.timeInSeconds)])
        XCTAssertEqual(result.map(\.fullText), ["Café au lait"])
    }

    /// A whitespace-only query is no query at all — everything shows.
    func testWhitespaceQueryReturnsAllRows() {
        let rows = [row("One", timeIn: 0), row("Two", timeIn: 2)]
        let result = SubtitleInspector.filterAndSort(
            rows: rows, searchText: "   ",
            sortOrder: [KeyPathComparator(\SubtitleInspector.Row.timeInSeconds)])
        XCTAssertEqual(result.count, 2)
    }

    // MARK: Sorting

    /// Sorting rides on the raw Double seconds, so it stays correct past the
    /// one-hour mark — where a string sort would not.
    func testSortUsesRawSecondsNotRenderedString() {
        let rows = [row("Late", timeIn: 3605), row("Early", timeIn: 600)]
        let ascending = SubtitleInspector.filterAndSort(
            rows: rows, searchText: "",
            sortOrder: [KeyPathComparator(\SubtitleInspector.Row.timeInSeconds)])
        XCTAssertEqual(ascending.map(\.fullText), ["Early", "Late"])
    }

    /// The table's sort order is honoured in both directions.
    func testSortDescendingByTimeIn() {
        let rows = [row("A", timeIn: 1), row("B", timeIn: 5), row("C", timeIn: 3)]
        let result = SubtitleInspector.filterAndSort(
            rows: rows, searchText: "",
            sortOrder: [KeyPathComparator(\SubtitleInspector.Row.timeInSeconds, order: .reverse)])
        XCTAssertEqual(result.map(\.fullText), ["B", "C", "A"])
    }

    // MARK: Reel-local cues seek to composition time

    /// A DCP subtitle asset is reel-local: ST 428-7 makes every reel's
    /// StartTime zero. Reel 2's cue reading 00:00:46:00 is at 00:00:56:00 in a
    /// composition whose reel 1 runs ten seconds.
    ///
    /// The inspector used to seek to the raw value, so clicking that line put
    /// the playhead one whole reel early with a picture that had nothing to do
    /// with it — while the overlay and the timeline, which both go through
    /// `SubtitleTimebase`, had it right.
    func testAReelLocalRowSeeksOneReelLater() {
        let rows = SubtitleInspector.makeRows(cues: [cue("Été", start: 46, end: 54.33)],
                                              frameRate: .fps24,
                                              compositionOffset: 10)
        XCTAssertEqual(rows[0].seekSeconds, 56, accuracy: 0.001)
    }

    /// …and the row still SHOWS the asset's own time. That is what the XML
    /// contains and what AlphaSUB lists; rewriting it to composition time
    /// would make the two apps disagree about the same file.
    func testTheDisplayedTimeStaysTheAssetsOwn() {
        let rows = SubtitleInspector.makeRows(cues: [cue("Été", start: 46, end: 54.33)],
                                              frameRate: .fps24,
                                              compositionOffset: 10)
        XCTAssertEqual(rows[0].timeInString, "00:00:46:00")
        XCTAssertEqual(rows[0].timeInSeconds, 46, accuracy: 0.001)
    }

    /// No offset — a composition-time asset, or reel 1 — is unchanged, so the
    /// case that already worked keeps working.
    func testNoOffsetLeavesTheSeekOnTheCueTime() {
        let rows = SubtitleInspector.makeRows(cues: [cue("Hello", start: 12, end: 14)],
                                              frameRate: .fps24)
        XCTAssertEqual(rows[0].seekSeconds, 12, accuracy: 0.001)
    }

    /// Sorting is by the asset's own time, so the list order matches the
    /// numbers the operator is reading.
    func testRowsStillSortByTheDisplayedTime() {
        let rows = SubtitleInspector.makeRows(
            cues: [cue("b", start: 20, end: 21), cue("a", start: 5, end: 6)],
            frameRate: .fps24, compositionOffset: 10)
        XCTAssertEqual(rows.map(\.timeInSeconds).sorted(), [5, 20])
        XCTAssertEqual(rows.map(\.seekSeconds).sorted(), [15, 30])
    }

    // MARK: Region numbers and inline styling

    /// A lab reports a problem by subtitle region number, so the inspector
    /// shows the cue's own `SpotNumber` — not its position in the track.
    func testRowsCarryTheCuesOwnSpotNumber() {
        var numbered = cue("to ask you to keep your promise.", start: 1, end: 2)
        numbered.spotNumber = 327
        let rows = SubtitleInspector.makeRows(cues: [numbered], frameRate: .fps24)
        XCTAssertEqual(rows[0].spotNumber, 327)
        XCTAssertTrue(rows[0].hasSpotNumber)
    }

    /// A source with no numbering of its own falls back to position, and says
    /// so — a fallback must not be mistaken for the file's own numbering.
    func testUnnumberedCuesFallBackToPosition() {
        let rows = SubtitleInspector.makeRows(
            cues: [cue("A", start: 1, end: 2), cue("B", start: 3, end: 4)],
            frameRate: .fps24)
        XCTAssertEqual(rows.map(\.spotNumber), [1, 2])
        XCTAssertFalse(rows[0].hasSpotNumber)
    }

    /// One italicised word is invisible in a table that draws a single font,
    /// so the styling is shown as tags.
    func testInlineStylingIsShownAsTags() {
        let styled = Subtitle(
            startTime: Timecode.fromSeconds(1, frameRate: .fps24),
            endTime: Timecode.fromSeconds(2, frameRate: .fps24),
            textBlocks: [TextBlock(segments: [
                TextSegment(text: "to ask you to keep ", style: []),
                TextSegment(text: "your", style: .italic),
                TextSegment(text: " promise.", style: []),
            ])])
        let rows = SubtitleInspector.makeRows(cues: [styled], frameRate: .fps24)
        XCTAssertEqual(rows[0].text, "to ask you to keep <i>your</i> promise.")
    }

    /// Searching runs on the text, not on the tags: a phrase that spans an
    /// italicised word still matches.
    func testSearchIgnoresTheTags() {
        let styled = SubtitleInspector.Row(
            id: UUID(), spotNumber: 327, hasSpotNumber: true,
            text: "to ask you to keep <i>your</i> promise.",
            fullText: "to ask you to keep <i>your</i> promise.",
            plainText: "to ask you to keep your promise.",
            durationSeconds: 1, timeInSeconds: 1, timeOutSeconds: 2, seekSeconds: 1,
            durationString: "", timeInString: "", timeOutString: "")
        let hits = SubtitleInspector.filterAndSort(rows: [styled], searchText: "keep your",
                                                   sortOrder: [KeyPathComparator(\SubtitleInspector.Row.timeInSeconds)])
        XCTAssertEqual(hits.count, 1)
    }
}
