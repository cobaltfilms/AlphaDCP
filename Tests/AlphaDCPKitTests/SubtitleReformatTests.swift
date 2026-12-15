import XCTest
import AlphaSubCore
import AlphaSubFormats
@testable import AlphaDCPKit

/// The Reformat tab promises an operator two things at once: that what is
/// ticked reaches the delivered package, and that what is not ticked stays
/// exactly as it is. Both are easy to get wrong while every model-level
/// assertion passes — a DCP cue is positioned by its lines, so moving the cue
/// or the track default moves nothing; alignment and horizontal position are
/// one value at export; a track colour does not show through runs that state
/// their own.
///
/// So the tests that matter here do not look at the model. They run the
/// reformatted track through the real `DCPSMPTEExporter` and
/// `DCPInterOpExporter` and read the `<Text>` attributes that come out.
final class SubtitleReformatTests: XCTestCase {

    // MARK: Fixtures

    private func time(_ frames: Int) -> Timecode {
        Timecode(totalFrames: Int64(frames), frameRate: .fps24)
    }

    /// Cues in the order given, two seconds apart, so no fixture has to think
    /// about timing.
    private func track(_ cues: [Subtitle], metadata: [String: String] = [:]) -> Track {
        var timed = cues
        for i in timed.indices {
            timed[i].startTime = time(i * 48)
            timed[i].endTime = time(i * 48 + 36)
        }
        return Track(name: "Feature", language: "fr", subtitles: timed, metadata: metadata)
    }

    private func line(_ text: String = "Une ligne", at percent: Double? = nil,
                      horizontal: HorizontalPosition? = nil, colour: TextColor? = nil) -> TextBlock {
        TextBlock(segments: [TextSegment(text: text, color: colour)],
                  verticalPosition: percent.map { .percentage($0) },
                  horizontalPosition: horizontal)
    }

    private func cue(_ blocks: [TextBlock], vertical: VerticalPosition = .safeArea(.bottom),
                     horizontal: HorizontalPosition = .centered, alignment: TextAlignment = .center,
                     custom: Bool = false) -> Subtitle {
        // `isAI` is spelled out so the current initialiser is chosen rather
        // than the deprecated overload without it.
        Subtitle(startTime: time(0), endTime: time(1), textBlocks: blocks,
                 verticalPosition: vertical, horizontalPosition: horizontal, alignment: alignment,
                 useCustomPosition: custom, isAI: false)
    }

    /// A cue the way a DCP states it: one position per line, top line first.
    private func stack(_ percents: [Double], horizontal: HorizontalPosition = .centered,
                       alignment: TextAlignment = .center) -> Subtitle {
        cue(percents.map { line(at: $0) }, vertical: .percentage(percents.min() ?? 8),
            horizontal: horizontal, alignment: alignment, custom: true)
    }

    /// A cue with no line positions, the way an SRT or the AlphaSUB hand-off
    /// delivers it.
    private func hung(lines: Int = 1, vertical: VerticalPosition = .safeArea(.bottom),
                      horizontal: HorizontalPosition = .centered, alignment: TextAlignment = .center,
                      custom: Bool = false) -> Subtitle {
        cue((0..<lines).map { _ in line() }, vertical: vertical,
            horizontal: horizontal, alignment: alignment, custom: custom)
    }

    private let raised = 8, top = 9, speaker = 10

    /// A feature as the SMPTE reader delivers it — written by the real
    /// exporter and read back by the real importer, so the blocks, the cue
    /// values, `useCustomPosition` and the track defaults are what an imported
    /// package actually has, not what a test imagines.
    ///
    /// Six two-line cues at 14/8, two one-line cues at 8, then the deliberate
    /// ones: a cue raised over a burned-in credit (36/30), a top cue (90/84)
    /// and a speaker placed on the left (`Halign="left" Hposition="10"`).
    private func film() throws -> Track {
        var cues = Array(repeating: stack([14, 8]), count: 6)
        cues += [stack([8]), stack([8])]
        cues.append(stack([36, 30]))
        cues.append(stack([90, 84]))
        cues.append(stack([8], horizontal: .percentage(10), alignment: .left))
        return try importedFromSMPTE(track(cues))
    }

    private func importedFromSMPTE(_ source: Track) throws -> Track {
        let data = try DCPSMPTEExporter.export([source])
        return try XCTUnwrap(try DCPSMPTEImporter.import(data).first)
    }

    /// An SRT-like track: nothing positions a line, the cues follow the track,
    /// and the track states nothing. One cue raised by hand.
    private func plainTrack() -> Track {
        track([hung(), hung(lines: 2), hung(), hung(lines: 2),
               hung(vertical: .percentage(30), custom: true)])
    }

    // MARK: Reading what an exporter wrote

    private struct WrittenLine: Equatable {
        var valign: String
        var vposition: String
        var halign: String
        var hposition: String
    }

    /// The `<Text>` attributes of every cue, in order. The two dialects spell
    /// them differently (`Vposition` / `VPosition`), so names are matched
    /// without case.
    private func writtenLines(_ data: Data) -> [[WrittenLine]] {
        let xml = String(decoding: data, as: UTF8.self)
        return xml.components(separatedBy: "<Subtitle ").dropFirst().map { cue in
            cue.components(separatedBy: "<Text ").dropFirst().map { text in
                let attributes = text.prefix(while: { $0 != ">" }).lowercased()
                func value(_ name: String) -> String {
                    guard let start = attributes.range(of: "\(name)=\"") else { return "" }
                    return String(attributes[start.upperBound...].prefix(while: { $0 != "\"" }))
                }
                return WrittenLine(valign: value("valign"), vposition: value("vposition"),
                                   halign: value("halign"), hposition: value("hposition"))
            }
        }
    }

    private func smpte(_ track: Track) throws -> [[WrittenLine]] {
        writtenLines(try DCPSMPTEExporter.export([track]))
    }

    private func interop(_ track: Track) throws -> [[WrittenLine]] {
        writtenLines(try DCPInterOpExporter.export([track]))
    }

    private func bothDialects(_ track: Track) throws -> [(name: String, cues: [[WrittenLine]])] {
        [("SMPTE", try smpte(track)), ("InterOp", try interop(track))]
    }

    /// The promise made to every cue a position reformat does not address:
    /// both exporters write it exactly as they did. Read from the XML, in
    /// each dialect — they do not place a teletext row or a line shift alike,
    /// so one passing says nothing about the other.
    private func assertWrittenAsBefore(_ after: Track, _ before: Track, cues indices: some Sequence<Int>,
                                       file: StaticString = #filePath, line: UInt = #line) throws {
        for (was, now) in zip(try bothDialects(before), try bothDialects(after)) {
            for i in indices {
                XCTAssertEqual(now.cues[i], was.cues[i], "\(now.name): cue \(i) was not addressed",
                               file: file, line: line)
            }
        }
    }

    /// An SRT through the real importer, with the two `{\an8}` cues an
    /// operator meets in practice: three subtitles at the bottom, then a
    /// title and a two-line title at the top of the picture.
    private func srtWithTopCues() throws -> Track {
        let srt = """
        1
        00:00:01,000 --> 00:00:02,000
        Une ligne

        2
        00:00:03,000 --> 00:00:04,000
        Première ligne
        Seconde ligne

        3
        00:00:05,000 --> 00:00:06,000
        Encore une

        4
        00:00:07,000 --> 00:00:08,000
        {\\an8}Un titre en haut

        5
        00:00:09,000 --> 00:00:10,000
        {\\an8}Un titre en haut
        sur deux lignes

        """
        return try XCTUnwrap(try SRTImporter.import(Data(srt.utf8)).first)
    }

    private func apply(_ reformat: SubtitleReformat, to track: Track) -> Track {
        reformat.applying(to: track, reference: SubtitleReformat.survey(of: [track]))
    }

    // MARK: - Nothing ticked

    /// The default state of the tab. A reformat with nothing ticked must be a
    /// no-op down to the metadata dictionary — in particular it must not leave
    /// `track_default_*` keys on a track that never had any, which the default
    /// setters do the moment they are called.
    func testNothingTickedLeavesTheTrackExactlyAsItWas() throws {
        let reformat = SubtitleReformat()
        XCTAssertTrue(reformat.isEmpty)

        for before in [try film(), plainTrack()] {
            let after = apply(reformat, to: before)
            XCTAssertEqual(after.subtitles, before.subtitles)
            XCTAssertEqual(after.metadata, before.metadata)
            XCTAssertEqual(after.id, before.id)
        }
        XCTAssertFalse(apply(reformat, to: plainTrack()).metadata.keys.contains { $0.hasPrefix("track_default_") },
                       "a track that states no default must not gain one for nothing")
        XCTAssertTrue(reformat.impact(on: [try film()]).changesNothing)
    }

    /// The three "also…" boxes qualify a characteristic. Ticked on their own
    /// they must not make the form look as if it had something to apply.
    func testTheAlsoBoxesOnTheirOwnReformatNothing() throws {
        var reformat = SubtitleReformat()
        reformat.recoloursWordsWithOwnColour = true
        reformat.movesCuesPlacedElsewhereVertically = true
        reformat.movesCuesPlacedElsewhereHorizontally = true
        XCTAssertTrue(reformat.isEmpty)

        let before = try film()
        let after = apply(reformat, to: before)
        XCTAssertEqual(after.subtitles, before.subtitles)
        XCTAssertEqual(after.metadata, before.metadata)
    }

    // MARK: - Style keys

    /// Hostile spellings, as in `DCPSubtitleStyleTests`: the exporter's bare
    /// "1.5", a lowercase colour, a capitalised effect — plus keys a reformat
    /// has no business with.
    private let imported: [String: String] = [
        "dcp_font_size": "42",
        "dcp_font_weight": "Bold",
        "dcp_font_aspect": "1.0",
        "dcp_font_color": "fff2f2f2",
        "dcp_font_effect": "Border",
        "dcp_font_effectColor": "ff000000",
        "dcp_font_effectSize": "1.5",
        "dcp_font_id": "Arial",
        "dcp_font_uri": "Arial.ttf",
        "dcp_font_urn": "urn:uuid:d86e5ebf-1111-2222-3333-444455556666",
        "dcp_line_height": "1.20",
        "dcp_reel_local": "1",
        "track_locked": "true",
    ]

    /// Ticking one row must not tidy up its neighbours: metadata values reach
    /// the XML verbatim, so "1.5" turning into "1.50" changes a package the
    /// operator only asked to resize.
    func testAnUntickedStyleKeyKeepsItsStoredStringByteForByte() {
        var reformat = SubtitleReformat()
        reformat.fontSize = 36
        let after = apply(reformat, to: track([hung()], metadata: imported))

        var expected = imported
        expected["dcp_font_size"] = "36"
        XCTAssertEqual(after.metadata, expected)
        XCTAssertEqual(after.metadata["dcp_font_effectSize"], "1.5", "\"1.5\" must stay \"1.5\"")
    }

    /// Ticking a row to impose the value it already shows is the tab's normal
    /// gesture. Compared as values — numbers as numbers, colours as colours,
    /// the effect and weight without case — it must rewrite nothing.
    func testATickedKeyThatAlreadyHasTheValueIsNotRewritten() {
        var reformat = SubtitleReformat()
        reformat.fontSize = 42
        reformat.bold = true
        reformat.aspectAdjust = 1.0
        reformat.colorAARRGGBB = "FFF2F2F2"
        reformat.effect = .border
        reformat.effectColorAARRGGBB = "FF000000"
        reformat.effectSize = 1.5

        let before = track([hung()], metadata: imported)
        XCTAssertEqual(apply(reformat, to: before).metadata, imported)
        XCTAssertTrue(reformat.impact(on: [before]).changesNothing)
    }

    /// A value that really changes is written the way the settings sheet
    /// writes it (`%.2f`, uppercase AARRGGBB, lowercase effect), so a package
    /// cannot tell which of the two dialogs set it.
    func testATickedKeyWithADifferentValueIsWrittenAsTheSheetWritesIt() {
        var reformat = SubtitleReformat()
        reformat.fontSize = 36
        reformat.bold = false
        reformat.aspectAdjust = 0.9
        reformat.colorAARRGGBB = "ffffff00"
        reformat.effect = .shadow
        reformat.effectColorAARRGGBB = "#202020"
        reformat.effectSize = 2

        let after = apply(reformat, to: track([hung()], metadata: imported)).metadata
        XCTAssertEqual(after["dcp_font_size"], "36")
        XCTAssertEqual(after["dcp_font_weight"], "normal")
        XCTAssertEqual(after["dcp_font_aspect"], "0.90")
        XCTAssertEqual(after["dcp_font_color"], "FFFFFF00")
        XCTAssertEqual(after["dcp_font_effect"], "shadow")
        XCTAssertEqual(after["dcp_font_effectColor"], "FF202020")
        XCTAssertEqual(after["dcp_font_effectSize"], "2.00")
    }

    /// Omission is not the default: the exporters' fallbacks depend on export
    /// options, so a ticked key the track does not state is written even when
    /// the value asked for is the one the exporter would have used.
    func testATickedKeyTheTrackDoesNotStateIsAlwaysWritten() {
        var reformat = SubtitleReformat()
        reformat.fontSize = 40
        reformat.bold = false
        reformat.aspectAdjust = 1
        reformat.colorAARRGGBB = "FFF2F2F2"
        reformat.effect = .border
        reformat.effectColorAARRGGBB = "FF000000"
        reformat.effectSize = 1.5

        let before = track([hung()])
        XCTAssertEqual(apply(reformat, to: before).metadata, [
            "dcp_font_size": "40",
            "dcp_font_weight": "normal",
            "dcp_font_aspect": "1.00",
            "dcp_font_color": "FFF2F2F2",
            "dcp_font_effect": "border",
            "dcp_font_effectColor": "FF000000",
            "dcp_font_effectSize": "1.50",
        ])
        XCTAssertFalse(reformat.impact(on: [before]).changesNothing)
    }

    /// The lock, the reel binding and the font file are other features'
    /// state. Every characteristic at once, position included, must leave
    /// them alone.
    func testKeysTheReformatDoesNotOwnAreNeverTouched() {
        var reformat = SubtitleReformat()
        reformat.fontSize = 36
        reformat.bold = false
        reformat.aspectAdjust = 0.9
        reformat.colorAARRGGBB = "FFFFFF00"
        reformat.effect = .shadow
        reformat.effectColorAARRGGBB = "FF202020"
        reformat.effectSize = 2
        reformat.verticalPosition = 12
        reformat.horizontal = .init(anchor: .left, offset: 5)

        let after = apply(reformat, to: track([hung()], metadata: imported)).metadata
        for key in ["dcp_font_id", "dcp_font_uri", "dcp_font_urn", "dcp_line_height", "dcp_reel_local", "track_locked"] {
            XCTAssertEqual(after[key], imported[key], "\(key) must not be consumed or altered")
        }
    }

    /// `DCPSubtitleStyle.canonicalHex` writes through what it cannot read. A
    /// half-typed hex field must not reach a `<Font Color>` that way.
    func testAColourThatIsNotAColourIsNotWritten() {
        var reformat = SubtitleReformat()
        reformat.colorAARRGGBB = "FFF2"
        reformat.effectColorAARRGGBB = "not-a-colour"
        let before = track([hung()], metadata: imported)
        XCTAssertEqual(apply(reformat, to: before).metadata, imported)
    }

    /// `<Font Color>` carries the alpha: "80FFFFFF" is a half-transparent
    /// white, and both exporters write the key verbatim. Compared as RGB
    /// alone it was "already" the opaque white picked in the tab — nothing
    /// was written, the form said the settings already applied, and the
    /// package still shipped `Color="80FFFFFF"`.
    func testAColourThatDiffersOnlyByItsAlphaIsRewritten() throws {
        var reformat = SubtitleReformat()
        reformat.colorAARRGGBB = "FFFFFFFF"
        reformat.effectColorAARRGGBB = "FF000000"

        let before = track([hung()], metadata: ["dcp_font_color": "80FFFFFF", "dcp_font_effectColor": "00000000"])
        let after = apply(reformat, to: before)
        XCTAssertEqual(after.metadata["dcp_font_color"], "FFFFFFFF")
        XCTAssertEqual(after.metadata["dcp_font_effectColor"], "FF000000")

        let impact = reformat.impact(on: [before])
        XCTAssertFalse(impact.changesNothing)
        XCTAssertEqual(impact.styleChanges, [
            .init(key: "dcp_font_color", from: "80FFFFFF", to: "FFFFFFFF"),
            .init(key: "dcp_font_effectColor", from: "00000000", to: "FF000000"),
        ])

        let xml = String(decoding: try DCPSMPTEExporter.export([after]), as: UTF8.self)
        XCTAssertTrue(xml.contains("Color=\"FFFFFFFF\""))
        XCTAssertFalse(xml.contains("80FFFFFF"))
    }

    /// The other half of the same comparison: a spelling is not a value. Six
    /// digits, a `#`, lowercase or stray spaces around the opaque colour
    /// asked for must be left byte for byte, as every unticked key is.
    func testAColourThatDiffersOnlyByItsSpellingIsNotRewritten() {
        var reformat = SubtitleReformat()
        reformat.colorAARRGGBB = "FFF2F2F2"
        reformat.effectColorAARRGGBB = "FF000000"

        for (colour, effectColour) in [("F2F2F2", "000000"), ("#fff2f2f2", "#ff000000"), (" FFF2F2F2 ", "ff000000")] {
            let stored = ["dcp_font_color": colour, "dcp_font_effectColor": effectColour]
            let before = track([hung()], metadata: stored)
            XCTAssertEqual(apply(reformat, to: before).metadata, stored, colour)
            XCTAssertTrue(reformat.impact(on: [before]).changesNothing, colour)
        }
    }

    // MARK: - Colour inside the cues

    private let white = TextColor(r: 0xFF, g: 0xFF, b: 0xFF)
    private let yellow = TextColor(r: 0xFF, g: 0xFF, b: 0x00)

    /// A file that states the colour inside each `<Subtitle>`: every run
    /// carries the track's white, and one word is yellow on purpose.
    private func colouredTrack() -> Track {
        track([
            cue([line("Tout en blanc", colour: white)]),
            cue([TextBlock(segments: [TextSegment(text: "Un mot ", color: white),
                                      TextSegment(text: "jaune", color: yellow)])]),
            cue([line("Sans couleur")]),
        ], metadata: ["dcp_font_color": "FFFFFFFF"])
    }

    private func colours(_ track: Track) -> [[TextColor?]] {
        track.subtitles.map { $0.textBlocks.flatMap { $0.segments.map(\.color) } }
    }

    /// The reported shape of the bug this prevents: the track colour changes,
    /// the dialog says done, and the film is still white because every run
    /// repeats the old colour. Those runs are released; the yellow word is a
    /// word someone coloured and stays.
    func testRunsRepeatingTheOldColourAreReleasedAndOwnColoursAreKept() throws {
        var reformat = SubtitleReformat()
        reformat.colorAARRGGBB = "FF00FF00"
        let after = apply(reformat, to: colouredTrack())

        XCTAssertEqual(after.metadata["dcp_font_color"], "FF00FF00")
        XCTAssertEqual(colours(after), [[nil], [nil, yellow], [nil]])

        let xml = String(decoding: try DCPSMPTEExporter.export([after]), as: UTF8.self)
        XCTAssertFalse(xml.contains("Color=\"FFFFFFFF\""), "no run may still ask for the old white")
        XCTAssertTrue(xml.contains("<Font Color=\"FFFFFF00\">jaune</Font>"))
    }

    func testOwnColoursAreReleasedOnlyWhenTheOperatorAsks() {
        var reformat = SubtitleReformat()
        reformat.colorAARRGGBB = "FF00FF00"
        reformat.recoloursWordsWithOwnColour = true
        let before = colouredTrack()

        XCTAssertEqual(colours(apply(reformat, to: before)), [[nil], [nil, nil], [nil]])
        XCTAssertEqual(reformat.impact(on: [before]).cuesRecoloured, 1,
                       "one cue has a word in its own colour; the two white ones only repeat the track")
    }

    /// Colour and a position ticked together, which is how a house style is
    /// imposed. The position step used to take each cue's lines from the
    /// track as it was before the colour step, and so put back the runs that
    /// step had just released: the track font turned green, every run still
    /// said white, the dry run announced a colour change and the package
    /// shipped the old colour. Either tick alone worked.
    func testAColourAndAPositionTickedTogetherBothReachThePackage() throws {
        for tick in ["vertical", "horizontal", "both"] {
            var reformat = SubtitleReformat()
            reformat.colorAARRGGBB = "FF00FF00"
            if tick != "horizontal" { reformat.verticalPosition = 12 }
            if tick != "vertical" { reformat.horizontal = .init(anchor: .left, offset: 10) }
            let before = colouredTrack()
            let after = apply(reformat, to: before)

            XCTAssertEqual(after.metadata["dcp_font_color"], "FF00FF00", tick)
            XCTAssertEqual(colours(after), [[nil], [nil, yellow], [nil]],
                           "\(tick): the runs repeating the old white stay released when a position is ticked too")
            if tick != "horizontal" {
                XCTAssertEqual(after.subtitles.map(\.verticalPosition),
                               Array(repeating: .percentage(12), count: before.subtitles.count),
                               "\(tick): and the height is still applied")
            }
            if tick != "vertical" {
                XCTAssertEqual(after.subtitles.map(\.alignment),
                               Array(repeating: .left, count: before.subtitles.count),
                               "\(tick): and the placement is still applied")
            }

            for (name, data) in [("SMPTE", try DCPSMPTEExporter.export([after])),
                                 ("InterOp", try DCPInterOpExporter.export([after]))] {
                let xml = String(decoding: data, as: UTF8.self)
                XCTAssertFalse(xml.contains("Color=\"FFFFFFFF\""),
                               "\(tick), \(name): no run may still ask for the old white")
                XCTAssertTrue(xml.contains("Color=\"FFFFFF00\""),
                              "\(tick), \(name): the word someone coloured keeps its yellow")
            }
        }
    }

    /// `Subtitle.hasColor` says two cues here "have colours". Reporting that
    /// would tell an operator that every cue of a white film has coloured
    /// words.
    func testTheSurveyCountsOnlyWordsInAColourOfTheirOwn() {
        let track = colouredTrack()
        XCTAssertEqual(track.subtitles.filter(\.hasColor).count, 2)
        XCTAssertEqual(SubtitleReformat.survey(of: [track]).cuesWithOwnColouredWords, 1)
    }

    /// Asking for the colour the track already has must not strip the runs
    /// that repeat it: the output would be the same and the track would count
    /// as changed — which, for a package file, means taken over for nothing.
    func testAskingForTheColourTheTrackAlreadyHasChangesNothing() {
        var reformat = SubtitleReformat()
        reformat.colorAARRGGBB = "ffffffff"
        let before = colouredTrack()
        let after = apply(reformat, to: before)
        XCTAssertEqual(after.subtitles, before.subtitles)
        XCTAssertEqual(after.metadata, before.metadata)
        XCTAssertTrue(reformat.impact(on: [before]).changesNothing)
    }

    // MARK: - Survey

    func testTheSurveyReadsTheFilmTheWayAnOperatorWould() throws {
        let survey = SubtitleReformat.survey(of: [try film()])
        XCTAssertEqual(survey.trackCount, 1)
        XCTAssertEqual(survey.cueCount, 11)
        XCTAssertEqual(survey.bandPosition, 8.0)
        XCTAssertEqual(survey.cuesOnBand, 9, "the left-hand speaker is at 8 % too: the band is about height only")
        XCTAssertEqual(survey.cuesElsewhere, 2)
        XCTAssertEqual(survey.cuesAnchoredTopOrCentre, 1)
        XCTAssertEqual(survey.majorityPlacement, .init(anchor: .center, offset: 0))
        XCTAssertEqual(survey.cuesOnMajorityPlacement, 10)
        XCTAssertEqual(survey.cuesPlacedOtherwise, 1)
        XCTAssertEqual(survey.lineSpacing, 6.0)
    }

    /// What "now" means per key: the stored string when every track agrees,
    /// the EXPORTER's value when none states it (40, not the sheet's 42), and
    /// the list when they differ.
    func testStyleStatesPoolOverTheTracksOfTheScope() {
        let a = track([hung()], metadata: ["dcp_font_size": "42", "dcp_font_effectSize": "1.5",
                                           "dcp_font_color": "FFFFFFFF"])
        let b = track([hung()], metadata: ["dcp_font_size": "36", "dcp_font_effectSize": "1.5"])
        let survey = SubtitleReformat.survey(of: [a, b])

        XCTAssertEqual(survey.size, .differs(["42", "36"]))
        XCTAssertEqual(survey.effectSize, .stated("1.5"))
        XCTAssertEqual(survey.weight, .notStated(exportedAs: "normal"))
        XCTAssertEqual(survey.aspect, .notStated(exportedAs: "1.00"))
        XCTAssertEqual(survey.effect, .notStated(exportedAs: "border"))
        XCTAssertEqual(survey.effectColour, .notStated(exportedAs: "FF000000"))
        XCTAssertEqual(survey.colour, .differs(["FFFFFFFF", "FFF2F2F2"]),
                       "a track that states nothing is shown as what the exporter writes for it")
        XCTAssertEqual(survey.size.shownValue, "42")

        let nothing = SubtitleReformat.survey(of: [])
        XCTAssertEqual(nothing.size, .notStated(exportedAs: "40"))
        XCTAssertEqual(nothing.colour, .notStated(exportedAs: "FFF2F2F2"))
        XCTAssertEqual(nothing.effectSize, .notStated(exportedAs: "1.5"))
        XCTAssertEqual(nothing, SubtitleReformat.Survey())
    }

    /// The existing Subtitle Formatting sheet moves the track default and
    /// nothing else, so on a DCP import the default then says 10 while every
    /// line is still written at 8. Reading "now" from the default would show
    /// 10, and a reformat to 10 would be declared a no-op while the whole
    /// film is in fact at 8.
    func testTheSurveyReadsTheLinesNotTheTrackDefault() throws {
        var track = try film()
        track.defaultVerticalPosition = .percentage(10)

        let survey = SubtitleReformat.survey(of: [track])
        XCTAssertEqual(survey.bandPosition, 8.0)
        XCTAssertEqual(survey.cuesOnBand, 9)

        var reformat = SubtitleReformat()
        reformat.verticalPosition = 10
        let impact = reformat.impact(on: [track])
        XCTAssertFalse(impact.changesNothing)
        XCTAssertEqual(impact.cuesMovedVertically, 9)
        XCTAssertEqual(try smpte(apply(reformat, to: track))[0].map(\.vposition), ["16.0", "10.0"])
    }

    /// A short reel whose only cue is a raised credit has a majority of its
    /// own — the credit. The band is the film's, so the reel is surveyed with
    /// the film and its one cue is left where the author put it.
    func testTheBandIsPooledOverTheScopeNotTakenPerTrack() throws {
        let film = try film()
        let lastReel = try importedFromSMPTE(track([stack([36, 30])]))
        XCTAssertEqual(SubtitleReformat.survey(of: [lastReel]).bandPosition, 30.0)

        let pooled = SubtitleReformat.survey(of: [film, lastReel])
        XCTAssertEqual(pooled.bandPosition, 8.0)
        XCTAssertEqual(pooled.cuesOnBand, 9)
        XCTAssertEqual(pooled.cuesElsewhere, 3)

        var reformat = SubtitleReformat()
        reformat.verticalPosition = 10
        let after = reformat.applying(to: lastReel, reference: pooled)
        XCTAssertEqual(try smpte(after)[0].map(\.vposition), ["36.0", "30.0"])
        try assertWrittenAsBefore(after, lastReel, cues: [0])
        // Not one line of the reel moves, so the reel itself must come back
        // as it was. Its default used to be rewritten to 10 all the same,
        // which made it a changed track: counted as reformatted, and — when
        // the reel ships the imported package's own file — taken over to be
        // written again from its cues, for nothing.
        XCTAssertEqual(after.subtitles, lastReel.subtitles)
        XCTAssertEqual(after.metadata, lastReel.metadata)

        let impact = reformat.impact(on: [film, lastReel])
        XCTAssertEqual(impact.cuesMovedVertically, 9)
        XCTAssertEqual(impact.tracksChanged, 1, "only the film changes")
        XCTAssertEqual(impact.cuesInChangedTracks, 11)
    }

    /// The same for the placement across the picture: a reel holding only a
    /// speaker placed on the left has no cue where the film's cues are, so a
    /// horizontal reformat of the film must hand it back untouched — and a
    /// reformat of both characteristics must move its height (it IS on the
    /// band) without rewriting the track's horizontal default, which no cue
    /// of it was asked to leave.
    func testATrackWithNoCueOnTheMajorityPlacementKeepsItsHorizontalDefault() throws {
        let film = try film()
        let speakerReel = try importedFromSMPTE(track([stack([8], horizontal: .percentage(10), alignment: .left),
                                                       stack([8], horizontal: .percentage(10), alignment: .left)]))
        let pooled = SubtitleReformat.survey(of: [film, speakerReel])
        XCTAssertEqual(pooled.majorityPlacement, .init(anchor: .center, offset: 0))

        var reformat = SubtitleReformat()
        reformat.horizontal = .init(anchor: .left, offset: 5)
        let sideways = reformat.applying(to: speakerReel, reference: pooled)
        XCTAssertEqual(sideways.subtitles, speakerReel.subtitles)
        XCTAssertEqual(sideways.metadata, speakerReel.metadata)
        let impact = reformat.impact(on: [film, speakerReel])
        XCTAssertEqual(impact.tracksChanged, 1, "only the film changes")
        XCTAssertEqual(impact.cuesMovedHorizontally, 10)

        reformat.verticalPosition = 10
        let both = reformat.applying(to: speakerReel, reference: pooled)
        XCTAssertEqual(both.defaultVerticalPosition, .percentage(10))
        XCTAssertEqual(both.defaultHorizontalPosition, speakerReel.defaultHorizontalPosition)
        XCTAssertEqual(both.defaultAlignment, speakerReel.defaultAlignment)
        for (dialect, cues) in try bothDialects(both) {
            XCTAssertTrue(cues.joined().allSatisfy {
                $0.vposition == "10.0" && $0.halign == "left" && $0.hposition == "10.0"
            }, dialect)
        }
    }

    // MARK: - Vertical: export agreement

    /// The heart of it. After a vertical reformat the cues on the band are
    /// written at the new height with the file's own 6 % between lines (not
    /// the exporter's 7), and the cues placed by hand are written exactly as
    /// before — in both dialects.
    func testAVerticalReformatIsWhatBothExportersWrite() throws {
        let before = try film()
        var reformat = SubtitleReformat()
        reformat.verticalPosition = 10
        let after = apply(reformat, to: before)

        let was = try smpte(before)
        for (dialect, cues) in try bothDialects(after) {
            XCTAssertEqual(cues.count, 11, dialect)
            for i in 0..<6 {
                XCTAssertEqual(cues[i].map(\.vposition), ["16.0", "10.0"], "\(dialect) cue \(i)")
            }
            XCTAssertEqual(cues[6].map(\.vposition), ["10.0"], dialect)
            XCTAssertEqual(cues[7].map(\.vposition), ["10.0"], dialect)
            XCTAssertEqual(cues[speaker].map(\.vposition), ["10.0"], dialect)
            XCTAssertEqual(cues[raised].map(\.vposition), ["36.0", "30.0"], "\(dialect): the raised cue stays")
            XCTAssertEqual(cues[top].map(\.vposition), ["90.0", "84.0"], "\(dialect): the top cue stays")
            XCTAssertTrue(cues.joined().allSatisfy { $0.valign == "bottom" }, dialect)
            // Height only: nothing moved sideways.
            XCTAssertEqual(cues.map { $0.map(\.halign) }, was.map { $0.map(\.halign) }, dialect)
            XCTAssertEqual(cues.map { $0.map(\.hposition) }, was.map { $0.map(\.hposition) }, dialect)
        }
    }

    /// "Also move the cues placed elsewhere". A raised cue keeps its own
    /// spacing and comes down; a top cue has no bottom line to shift from and
    /// is stacked afresh with the spacing the film uses.
    func testCuesPlacedElsewhereMoveOnlyWhenTheOperatorAsks() throws {
        let before = try film()
        var reformat = SubtitleReformat()
        reformat.verticalPosition = 10
        reformat.movesCuesPlacedElsewhereVertically = true
        let after = apply(reformat, to: before)

        for (dialect, cues) in try bothDialects(after) {
            XCTAssertEqual(cues[raised].map(\.vposition), ["16.0", "10.0"], dialect)
            XCTAssertEqual(cues[top].map(\.vposition), ["16.0", "10.0"], dialect)
        }
        XCTAssertEqual(reformat.impact(on: [before]).cuesMovedVertically, 11)
        XCTAssertTrue(after.subtitles.allSatisfy { !$0.useCustomPosition || $0.alignment == .left },
                      "every cue now on the track's layout follows the track; only the left-hand speaker is custom")
    }

    /// A stack whose lines are all above the middle was written `Valign="top"`.
    /// It must never be read as "the band", even when it is the only kind of
    /// cue in scope — otherwise a reformat drags a top-of-picture title to
    /// the bottom by default.
    func testATopCueIsNeverTheBand() throws {
        let titles = try importedFromSMPTE(track([stack([90, 84]), stack([90, 84]), stack([90])]))
        let survey = SubtitleReformat.survey(of: [titles])
        XCTAssertNil(survey.bandPosition)
        XCTAssertEqual(survey.cuesOnBand, 0)
        XCTAssertEqual(survey.cuesElsewhere, 3)
        XCTAssertEqual(survey.cuesAnchoredTopOrCentre, 3)

        var reformat = SubtitleReformat()
        reformat.verticalPosition = 10
        let after = apply(reformat, to: titles)
        try assertWrittenAsBefore(after, titles, cues: titles.subtitles.indices)
        // With no cue to move there is nothing to apply: the track default
        // (84, adopted from the titles themselves) used to be rewritten to
        // 10, which enabled the button for a reformat that moves nothing.
        XCTAssertEqual(after.subtitles, titles.subtitles)
        XCTAssertEqual(after.metadata, titles.metadata)
        XCTAssertEqual(reformat.impact(on: [titles]).cuesMovedVertically, 0)
        XCTAssertTrue(reformat.impact(on: [titles]).changesNothing)

        // The same when the titles are "safe area, top" cues, as an SRT
        // makes them: nothing on a band, so nothing happens.
        let hungTitles = track([hung(vertical: .safeArea(.top), custom: true),
                                hung(lines: 2, vertical: .safeArea(.top), custom: true)])
        let hungAfter = apply(reformat, to: hungTitles)
        XCTAssertEqual(hungAfter.subtitles, hungTitles.subtitles)
        XCTAssertEqual(hungAfter.metadata, hungTitles.metadata)
        XCTAssertTrue(reformat.impact(on: [hungTitles]).changesNothing)
    }

    /// A top title and a bottom subtitle in one `<Subtitle>` — `Valign="top"
    /// Vposition="10"` over `Valign="bottom" Vposition="8"` — reads back as
    /// lines at 90 and 8. Its lowest line is on the band, but the cue is not:
    /// shifted as a whole, the title went from 90 to 102 on a reformat to
    /// 20 %, which the exporter writes on the picture's top edge.
    func testACueWithALineInEachHalfIsNotOnTheBand() throws {
        let before = try importedFromSMPTE(track([stack([14, 8]), stack([14, 8]), stack([8]), stack([90, 8])]))
        let split = 3
        XCTAssertEqual(try smpte(before)[split].map(\.vposition), ["90.0", "8.0"])

        let survey = SubtitleReformat.survey(of: [before])
        XCTAssertEqual(survey.bandPosition, 8.0)
        XCTAssertEqual(survey.cuesOnBand, 3)
        XCTAssertEqual(survey.cuesElsewhere, 1)
        XCTAssertEqual(survey.cuesAnchoredTopOrCentre, 1)
        XCTAssertNil(SubtitleReformat.placement(of: before.subtitles[split], in: before).vertical,
                     "no single height describes it")

        var reformat = SubtitleReformat()
        reformat.verticalPosition = 20
        let after = apply(reformat, to: before)
        try assertWrittenAsBefore(after, before, cues: [split])
        for (dialect, cues) in try bothDialects(after) {
            XCTAssertEqual(cues[0].map(\.vposition), ["26.0", "20.0"], dialect)
            XCTAssertEqual(cues[2].map(\.vposition), ["20.0"], dialect)
            XCTAssertEqual(cues[split].map(\.vposition), ["90.0", "8.0"], dialect)
        }
        XCTAssertEqual(reformat.impact(on: [before]).cuesMovedVertically, 3)

        // Brought down only on request, and then as one cue, stacked with
        // the film's own spacing.
        reformat.movesCuesPlacedElsewhereVertically = true
        for (dialect, cues) in try bothDialects(apply(reformat, to: before)) {
            XCTAssertEqual(cues[split].map(\.vposition), ["26.0", "20.0"], dialect)
        }
        XCTAssertEqual(reformat.impact(on: [before]).cuesMovedVertically, 4)
    }

    /// Asking for the height the film already has, on a freshly imported
    /// package, must change nothing at all — not even stored fields nobody
    /// can see. Otherwise the button is enabled for a no-op and a package
    /// file is taken over for it.
    func testAskingForThePositionTheFilmAlreadyHasChangesNothing() throws {
        let before = try film()
        var reformat = SubtitleReformat()
        reformat.verticalPosition = 8
        reformat.horizontal = .init(anchor: .center, offset: 0)

        let after = apply(reformat, to: before)
        XCTAssertEqual(after.subtitles, before.subtitles)
        XCTAssertEqual(after.metadata, before.metadata)
        XCTAssertTrue(reformat.impact(on: [before]).changesNothing)
    }

    /// The value is stored as a `%.1f` string on the track and compared with
    /// the cues to decide which are custom; SMPTE refuses a `Vposition` under
    /// 1 and the preview flips above 50. So it is quantised and bounded once,
    /// before it is written anywhere.
    func testTheVerticalValueIsRoundedToOneDecimalAndKeptInTheLowerHalf() throws {
        for (asked, written) in [(8.26, "8.3"), (0.2, "1.0"), (73.0, "50.0")] {
            var reformat = SubtitleReformat()
            reformat.verticalPosition = asked
            let after = apply(reformat, to: plainTrack())
            XCTAssertEqual(try smpte(after)[0].map(\.vposition), [written], "asked \(asked)")
            XCTAssertEqual(after.metadata["track_default_vpos_pct"], written)
            XCTAssertFalse(after.subtitles[0].useCustomPosition,
                           "the cue and the default must hold the same number")
        }
    }

    // MARK: - Vertical: cues without line positions

    /// An SRT-like track. There is nothing to shift, so only the cue value
    /// and the track default change; the exporter stacks the lines by its own
    /// line height. The cue raised by hand stays raised and stays custom.
    func testCuesWithoutLinePositionsMoveByTheirCueValue() throws {
        let before = plainTrack()
        let survey = SubtitleReformat.survey(of: [before])
        XCTAssertEqual(survey.bandPosition, 8.0, "a track that states nothing is exported at 8 %")
        XCTAssertEqual(survey.cuesOnBand, 4)
        XCTAssertEqual(survey.cuesElsewhere, 1)

        var reformat = SubtitleReformat()
        reformat.verticalPosition = 10
        let after = apply(reformat, to: before)

        XCTAssertEqual(after.defaultVerticalPosition, .percentage(10))
        for i in 0..<4 {
            XCTAssertEqual(after.subtitles[i].verticalPosition, .percentage(10))
            XCTAssertFalse(after.subtitles[i].useCustomPosition)
            XCTAssertEqual(after.subtitles[i].textBlocks, before.subtitles[i].textBlocks)
        }
        XCTAssertEqual(after.subtitles[4], before.subtitles[4])

        for (dialect, cues) in try bothDialects(after) {
            XCTAssertEqual(cues[0].map(\.vposition), ["10.0"], dialect)
            XCTAssertEqual(cues[1].map(\.vposition), ["17.0", "10.0"], dialect)
            XCTAssertEqual(cues[4].map(\.vposition), ["30.0"], dialect)
        }
        XCTAssertEqual(reformat.impact(on: [before]).cuesMovedVertically, 4)
    }

    /// A cue that says "safe area, bottom" or "line shift" has no number of
    /// its own: the exporters write it at the track base, which is the track
    /// default. Were the default to move for the cues on the band, a cue that
    /// was not addressed would be dragged along — and no stored value puts it
    /// back: a three-line cue's stack rests on the base (26/19/12, its last
    /// line at 12), and a two-line line shift changes in SMPTE alone. So the
    /// default stays, and the cues that move carry the new height themselves.
    /// (The three-line cue was written 12/12/12, every line on the base, until
    /// AlphaShared's line-stacking fix; that was the fault.)
    func testACueWrittenAtTheTrackBaseKeepsTheBaseWhereItWas() throws {
        var before = track(Array(repeating: hung(vertical: .percentage(8), custom: true), count: 4)
                           + [hung(vertical: .safeArea(.bottom), custom: true),
                              hung(lines: 3, vertical: .safeArea(.bottom), custom: true),
                              hung(lines: 2, vertical: .lineShift(1), custom: true)])
        before.defaultVerticalPosition = .percentage(12)
        XCTAssertEqual(try smpte(before)[4...].map { $0.map(\.vposition) },
                       [["12.0"], ["26.0", "19.0", "12.0"], ["12.0", "12.0"]])
        XCTAssertEqual(try interop(before)[6].map(\.vposition), ["19.0", "12.0"],
                       "the two dialects do not stack a line shift alike")

        var reformat = SubtitleReformat()
        reformat.verticalPosition = 10
        let after = apply(reformat, to: before)

        try assertWrittenAsBefore(after, before, cues: 4...6)
        for (dialect, cues) in try bothDialects(after) {
            XCTAssertEqual(cues[..<4].map { $0.map(\.vposition) }, [["10.0"], ["10.0"], ["10.0"], ["10.0"]], dialect)
        }
        XCTAssertEqual(after.defaultVerticalPosition, .percentage(12))
        XCTAssertEqual(Array(after.subtitles[4...]), Array(before.subtitles[4...]), "the cues themselves are not rewritten")
        XCTAssertEqual(reformat.impact(on: [before]).cuesMovedVertically, 4)

        // Asked to move them too, nothing is left to protect: the default
        // follows and every cue is on the track's layout.
        reformat.movesCuesPlacedElsewhereVertically = true
        let all = apply(reformat, to: before)
        XCTAssertEqual(all.defaultVerticalPosition, .percentage(10))
        XCTAssertTrue(all.subtitles.allSatisfy { !$0.useCustomPosition })
        for (dialect, cues) in try bothDialects(all) {
            XCTAssertTrue(cues.allSatisfy { $0.last?.vposition == "10.0" }, dialect)
        }
        XCTAssertEqual(reformat.impact(on: [before]).cuesMovedVertically, 7)
    }

    /// An SRT `{\an8}` cue is "safe area, top": written `Valign="top"` at the
    /// track base — the top margin IS the bottom margin in this model. A
    /// vertical reformat used to move the default and so wrote every top
    /// title 10 % down from the top instead of 8, with "Also move the cues
    /// placed elsewhere" unticked and the dry run counting them as cues that
    /// "move to 10 %". They are not addressed, so they must not move: the
    /// track keeps its base, and only the three cues on the band are counted.
    func testATopCueFromAnSRTStaysAtItsMarginWhenTheBandMoves() throws {
        let before = try srtWithTopCues()
        let title = WrittenLine(valign: "top", vposition: "8.0", halign: "center", hposition: "0.0")
        let secondLine = WrittenLine(valign: "top", vposition: "15.0", halign: "center", hposition: "0.0")
        for (dialect, cues) in try bothDialects(before) {
            XCTAssertEqual(cues[3], [title], dialect)
            XCTAssertEqual(cues[4], [title, secondLine], dialect)
        }
        let survey = SubtitleReformat.survey(of: [before])
        XCTAssertEqual(survey.bandPosition, 8.0)
        XCTAssertEqual(survey.cuesOnBand, 3)
        XCTAssertEqual(survey.cuesAnchoredTopOrCentre, 2)

        var reformat = SubtitleReformat()
        reformat.verticalPosition = 10
        let after = apply(reformat, to: before)

        try assertWrittenAsBefore(after, before, cues: [3, 4])
        for (dialect, cues) in try bothDialects(after) {
            XCTAssertEqual(cues[0].map(\.vposition), ["10.0"], dialect)
            XCTAssertEqual(cues[1].map(\.vposition), ["17.0", "10.0"], dialect)
            XCTAssertEqual(cues[2].map(\.vposition), ["10.0"], dialect)
            XCTAssertEqual(cues[3], [title], "\(dialect): the top title stays 8 % from the top")
            XCTAssertEqual(cues[4], [title, secondLine], dialect)
        }
        XCTAssertEqual(after.metadata, before.metadata, "the track default is the top margin: it must not move")
        XCTAssertEqual(Array(after.subtitles[3...]), Array(before.subtitles[3...]))
        XCTAssertEqual(reformat.impact(on: [before]).cuesMovedVertically, 3,
                       "the number shown beside \"cues move to 10%\" is the cues on the band")

        // Ticking "Also move the cues placed elsewhere" is what brings a top
        // title down — and then the default follows, as nothing reads it.
        reformat.movesCuesPlacedElsewhereVertically = true
        let all = apply(reformat, to: before)
        XCTAssertEqual(all.defaultVerticalPosition, .percentage(10))
        for (dialect, cues) in try bothDialects(all) {
            XCTAssertEqual(cues[3].map(\.valign), ["bottom"], dialect)
            XCTAssertEqual(cues[3].map(\.vposition), ["10.0"], dialect)
            XCTAssertEqual(cues[4].map(\.vposition), ["17.0", "10.0"], dialect)
        }
        XCTAssertEqual(reformat.impact(on: [before]).cuesMovedVertically, 5)
    }

    /// A teletext row (every cue of an EBU STL import) is written by both
    /// dialects on the preview's row grid, hung from the row's top; a block
    /// with no room under its row is moved up to end on the track's bottom
    /// margin — the base. (Before AlphaShared's row fix SMPTE wrote the row
    /// number and InterOp the base, and a vertical reformat moved every row
    /// cue of an InterOp package with the default while the dry run said no
    /// cue moved.) A row cue is not on the band, so it must stay where each
    /// dialect writes it — and as a block on the margin reads the base, the
    /// base stays too.
    func testARowCueStaysWhereEachDialectWritesIt() throws {
        var before = track([hung(), hung(lines: 2), hung(),
                            hung(vertical: .row(20), custom: true),
                            hung(lines: 2, vertical: .row(20), custom: true)])
        before.defaultVerticalPosition = .percentage(8)
        // Row 20: one line fits under it; two do not, and end on the 8 % margin.
        for (dialect, cues) in try bothDialects(before) {
            XCTAssertEqual(cues[3...].map { $0.map(\.valign) }, [["top"], ["top", "top"]], dialect)
            XCTAssertEqual(cues[3...].map { $0.map(\.vposition) }, [["79.2"], ["78.0", "85.0"]], dialect)
        }

        let survey = SubtitleReformat.survey(of: [before])
        XCTAssertEqual(survey.cuesOnBand, 3)
        XCTAssertEqual(survey.cuesElsewhere, 2)

        var reformat = SubtitleReformat()
        reformat.verticalPosition = 12
        let after = apply(reformat, to: before)

        try assertWrittenAsBefore(after, before, cues: [3, 4])
        XCTAssertEqual(try interop(after)[3...].map { $0.map(\.vposition) }, [["79.2"], ["78.0", "85.0"]])
        for (dialect, cues) in try bothDialects(after) {
            XCTAssertEqual(cues[..<3].map { $0.map(\.vposition) }, [["12.0"], ["19.0", "12.0"], ["12.0"]], dialect)
        }
        XCTAssertEqual(after.defaultVerticalPosition, .percentage(8),
                       "the two-line row block ends on the base: moving it would move the block")
        XCTAssertEqual(Array(after.subtitles[3...]), Array(before.subtitles[3...]))
        XCTAssertEqual(reformat.impact(on: [before]).cuesMovedVertically, 3)

        // A track of row cues only has no band: nothing is addressed, so
        // nothing changes — the default included.
        var stl = track([hung(vertical: .row(20), custom: true), hung(lines: 2, vertical: .row(21), custom: true)])
        stl.defaultVerticalPosition = .percentage(8)
        XCTAssertNil(SubtitleReformat.survey(of: [stl]).bandPosition)
        let untouched = apply(reformat, to: stl)
        XCTAssertEqual(untouched.subtitles, stl.subtitles)
        XCTAssertEqual(untouched.metadata, stl.metadata)
        XCTAssertTrue(reformat.impact(on: [stl]).changesNothing)

        // On request they become ordinary cues, at the same height in both
        // dialects, and every one of them is counted.
        reformat.movesCuesPlacedElsewhereVertically = true
        for (dialect, cues) in try bothDialects(apply(reformat, to: stl)) {
            XCTAssertEqual(cues.map { $0.map(\.vposition) }, [["12.0"], ["19.0", "12.0"]], dialect)
        }
        XCTAssertEqual(reformat.impact(on: [stl]).cuesMovedVertically, 2)
    }

    /// The count is of cues that move in the SMPTE document or in the InterOp
    /// one: the reformat is not told which of the two the project delivers.
    /// A cue stored under 1 % is where they part — SMPTE refuses the value
    /// and already writes 1.0, InterOp writes 0.4. Brought to 1 %, it moves
    /// in an InterOp package only, and read by the SMPTE rules alone the dry
    /// run announced a reformat in which no cue moves.
    func testACueThatMovesInOneDialectOnlyIsCountedAsMoved() throws {
        let low = track([hung(vertical: .percentage(0.4), custom: true),
                         hung(vertical: .percentage(0.4), custom: true)])
        var reformat = SubtitleReformat()
        reformat.verticalPosition = 1
        let raised = apply(reformat, to: low)
        XCTAssertEqual(try smpte(raised), try smpte(low))
        XCTAssertEqual(try interop(low).map { $0.map(\.vposition) }, [["0.4"], ["0.4"]])
        XCTAssertEqual(try interop(raised).map { $0.map(\.vposition) }, [["1.0"], ["1.0"]])
        XCTAssertEqual(reformat.impact(on: [low]).cuesMovedVertically, 2)

        // The other way round: two-line cues at a line shift, which InterOp
        // already writes stacked on the 8 % base and SMPTE writes with both
        // lines at the base. Asked to go to 8 %, they stay put in InterOp and
        // are stacked in SMPTE. (Rows were this case until both dialects
        // wrote them on the row grid.)
        var shifted = track([hung(lines: 2, vertical: .lineShift(1), custom: true),
                             hung(lines: 2, vertical: .lineShift(1), custom: true)])
        shifted.defaultVerticalPosition = .percentage(8)
        XCTAssertEqual(try interop(shifted).map { $0.map(\.vposition) }, [["15.0", "8.0"], ["15.0", "8.0"]])
        XCTAssertEqual(try smpte(shifted).map { $0.map(\.vposition) }, [["8.0", "8.0"], ["8.0", "8.0"]])
        reformat.verticalPosition = 8
        reformat.movesCuesPlacedElsewhereVertically = true
        let after = apply(reformat, to: shifted)
        XCTAssertEqual(try interop(after), try interop(shifted))
        XCTAssertNotEqual(try smpte(after), try smpte(shifted))
        XCTAssertEqual(reformat.impact(on: [shifted]).cuesMovedVertically, 2)
    }

    // MARK: - Vertical: nothing exported changes

    /// The Subtitle Formatting sheet moves the track default and no line: a
    /// package whose every `<Text>` is at 8 % comes to have a default of 10,
    /// which its cues follow without being exported anywhere else. Asked for
    /// 8 %, such a track gets its default back, and that is the whole change.
    /// But with an InterOp `VAlign="top"` line that states no `VPosition` —
    /// written at the track base — the default is held, and then nothing at
    /// all is left to change: no line moves in either dialect and no metadata
    /// is written. The cues on the band were rewritten all the same, their
    /// height turned from the default's 10 into a custom 8, so the track
    /// counted as changed with no cue moved: the footer announced "only the
    /// track's default position is rewritten" about the one thing left alone,
    /// the button was on, and pressing it took a package file over to write
    /// the same lines again.
    func testCuesAlreadyAtTheHeightAskedAreNotRewrittenWhenTheDefaultIsHeld() throws {
        // Lines at 8 %, on cues that follow the default.
        let onBand = [cue([line(at: 14), line(at: 8)], vertical: .percentage(8)),
                      cue([line(at: 8)], vertical: .percentage(8)),
                      cue([line(at: 14), line(at: 8)], vertical: .percentage(8))]
        let topTitle = cue([TextBlock(segments: [TextSegment(text: "Titre")], verticalPosition: .safeArea(.top))],
                           custom: true)
        var before = track(onBand + [topTitle])
        before.defaultVerticalPosition = .percentage(10)
        let survey = SubtitleReformat.survey(of: [before])
        XCTAssertEqual(survey.bandPosition, 8.0, "the premise: the band is where the lines are, not the default")
        XCTAssertEqual(survey.cuesOnBand, 3)
        for (dialect, cues) in try bothDialects(before) {
            XCTAssertEqual(cues[3], [WrittenLine(valign: "top", vposition: "10.0", halign: "center", hposition: "0.0")],
                           "\(dialect): the premise — the top title is written at the track base")
        }

        var reformat = SubtitleReformat()
        reformat.verticalPosition = 8
        let after = apply(reformat, to: before)

        XCTAssertEqual(try smpte(after), try smpte(before))
        XCTAssertEqual(try interop(after), try interop(before))
        XCTAssertEqual(after.metadata, before.metadata, "the default is the top title's margin: it is held")
        XCTAssertEqual(after.subtitles, before.subtitles, "no line moves, so no cue is rewritten")
        let impact = reformat.impact(on: [before])
        XCTAssertEqual(impact.tracksChanged, 0)
        XCTAssertEqual(impact.cuesMovedVertically, 0)
        XCTAssertTrue(impact.changesNothing)

        // The same with another setting ticked beside the height: the track
        // changes for that setting, and its cues are still placed as stored.
        reformat.fontSize = 37
        let resized = apply(reformat, to: before)
        XCTAssertEqual(resized.metadata[DCPSubtitleStyle.Key.size], "37")
        XCTAssertEqual(resized.subtitles, before.subtitles)
        XCTAssertEqual(resized.defaultVerticalPosition, .percentage(10))
        let sizeOnly = reformat.impact(on: [before])
        XCTAssertEqual(sizeOnly.tracksChanged, 1)
        XCTAssertEqual(sizeOnly.cuesMovedVertically, 0)

        // Without the top title nothing is written at the base: the default
        // comes back to where the lines are, and that is a change — the one
        // the footer's "only the track's default position" is about.
        reformat.fontSize = nil
        var free = track(onBand)
        free.defaultVerticalPosition = .percentage(10)
        let broughtBack = apply(reformat, to: free)
        XCTAssertEqual(broughtBack.defaultVerticalPosition, .percentage(8))
        XCTAssertEqual(try smpte(broughtBack), try smpte(free))
        XCTAssertEqual(try interop(broughtBack), try interop(free))
        let defaultOnly = reformat.impact(on: [free])
        XCTAssertEqual(defaultOnly.tracksChanged, 1)
        XCTAssertEqual(defaultOnly.cuesMovedVertically, 0)
    }

    /// The same promise for a cue the reformat stacks afresh. A cue with only
    /// some of its lines positioned is given a position on every line when it
    /// is addressed — and where that lands each line exactly where both
    /// exporters already wrote it, on a track whose default does not move, the
    /// package is the same to the last attribute. Rewriting the cue then made
    /// a "changed" track on which nothing changes, with the same false footer
    /// and the same file taken over. At another height it is stacked afresh
    /// and counted, as before.
    func testACueStackedAfreshWhereItIsAlreadyWrittenIsNotRewritten() throws {
        // Only the lower line is positioned: the exporters stack the other
        // one line height above the cue's own value.
        let half = cue([line(), line(at: 8)], vertical: .percentage(8), custom: true)
        var before = track([half, half])
        before.defaultVerticalPosition = .percentage(8)
        for (dialect, cues) in try bothDialects(before) {
            XCTAssertEqual(cues.map { $0.map(\.vposition) }, [["15.0", "8.0"], ["15.0", "8.0"]], dialect)
        }
        XCTAssertNil(SubtitleReformat.survey(of: [before]).bandPosition,
                     "the premise: half-positioned cues are no band, so only the box reaches them")

        var reformat = SubtitleReformat()
        reformat.verticalPosition = 8
        reformat.movesCuesPlacedElsewhereVertically = true
        let after = apply(reformat, to: before)
        XCTAssertEqual(after.subtitles, before.subtitles)
        XCTAssertEqual(after.metadata, before.metadata)
        XCTAssertTrue(reformat.impact(on: [before]).changesNothing)

        reformat.verticalPosition = 10
        let moved = apply(reformat, to: before)
        for (dialect, cues) in try bothDialects(moved) {
            XCTAssertEqual(cues.map { $0.map(\.vposition) }, [["17.0", "10.0"], ["17.0", "10.0"]], dialect)
        }
        XCTAssertTrue(moved.subtitles.allSatisfy { SubtitleReformat.shape(of: $0) == .perLine })
        XCTAssertEqual(reformat.impact(on: [before]).cuesMovedVertically, 2)
    }

    // MARK: - Every cue shape

    /// One cue of every shape the readers and the hand-off can deliver.
    private func zoo() -> Track {
        var cues: [Subtitle] = []
        cues.append(stack([14, 8]))                                             // 0 per line, bottom
        cues.append(stack([14, 8]))                                             // 1
        cues.append(stack([90, 84]))                                            // 2 per line, top
        cues.append(hung())                                                     // 3 hung, follows the track
        cues.append(hung(lines: 2))                                             // 4
        cues.append(hung(lines: 3))                                             // 5
        cues.append(hung(lines: 2, vertical: .percentage(20), custom: true))    // 6 hung, own percentage
        cues.append(hung(lines: 2, vertical: .safeArea(.top), custom: true))    // 7
        cues.append(hung(lines: 2, vertical: .safeArea(.center), custom: true)) // 8
        cues.append(hung(vertical: .row(5), custom: true))                      // 9
        cues.append(hung(lines: 2, vertical: .lineShift(2), custom: true))      // 10
        // 11: only the first line positioned (an AlphaSUB edit of one line)
        cues.append(cue([line(at: 20), line()], vertical: .percentage(12), custom: true))
        // 12: a line placed sideways only
        cues.append(cue([line(horizontal: .percentage(30)), line()], vertical: .percentage(8), custom: true))
        // 13: lines with an anchor and no number, as the InterOp reader makes them
        cues.append(cue([TextBlock(segments: [TextSegment(text: "Haut")], verticalPosition: .safeArea(.top)),
                         TextBlock(segments: [TextSegment(text: "Bas")], verticalPosition: .safeArea(.bottom))],
                        custom: true))
        // 14: a bilingual cue, two lines per language
        cues.append(cue([26.0, 20, 14, 8].enumerated().map { i, percent in
            TextBlock(segments: [TextSegment(text: "Ligne \(i)")],
                      language: i < 2 ? "fr" : "nl",
                      verticalPosition: .percentage(percent))
        }, vertical: .percentage(8), custom: true))
        cues.append(hung(horizontal: .leftAligned, alignment: .left, custom: true))   // 15 flush left
        cues.append(hung(horizontal: .centered, alignment: .left, custom: true))      // 16 a pair no dialog writes
        return track(cues)
    }

    private func texts(_ lines: [[DCPWrittenPlacement.Line]]) -> [[WrittenLine]] {
        lines.map { $0.map { WrittenLine(valign: $0.valign, vposition: $0.vposition,
                                         halign: $0.halign, hposition: $0.hposition) } }
    }

    private func predicted(_ track: Track, dialect: DCPWrittenPlacement.Dialect = .smpte) -> [[WrittenLine]] {
        texts(track.subtitles.map { DCPWrittenPlacement.lines(of: $0, in: track, dialect: dialect) })
    }

    /// The dry run counts moved cues from AlphaShared's `DCPWrittenPlacement`,
    /// the function both exporters call (it replaced a Kit copy of their
    /// rules, which drifted when the writer began stacking three-line cues).
    /// Still held against each real exporter's XML for every cue shape, with
    /// and without a track default, in both dialects: what the tab promises
    /// is what the package shows.
    func testThePredictedLinesAreTheLinesEachExporterWrites() throws {
        var withDefault = zoo()
        withDefault.defaultVerticalPosition = .percentage(11)
        withDefault.defaultHorizontalPosition = .percentage(60)
        // Below 1 %: SMPTE refuses the value and writes 1.0, InterOp writes it.
        let underOne = track([hung(vertical: .percentage(0.4), custom: true), stack([7, 0.4])])

        for track in [zoo(), withDefault, try film(), plainTrack(), try srtWithTopCues(), underOne] {
            XCTAssertEqual(predicted(track, dialect: .smpte), try smpte(track), "SMPTE")
            XCTAssertEqual(predicted(track, dialect: .interop), try interop(track), "InterOp")
        }
        XCTAssertNotEqual(try smpte(zoo()), try interop(zoo()), "the zoo holds the shapes the two write differently")
    }

    /// With every box ticked the whole zoo is brought to one layout. Whatever
    /// shape a cue came in, both exporters must then write the same lines —
    /// each other's and the prediction's — and no cue may be left with only
    /// some of its lines positioned, the state in which the exporter and the
    /// preview stop agreeing.
    func testEveryCueShapeEndsWhereTheReformatSaysInBothDialects() throws {
        let before = zoo()
        var reformat = SubtitleReformat()
        reformat.verticalPosition = 10
        reformat.movesCuesPlacedElsewhereVertically = true
        reformat.horizontal = .init(anchor: .center, offset: 0)
        reformat.movesCuesPlacedElsewhereHorizontally = true
        let after = apply(reformat, to: before)

        let expected = predicted(after)
        for (dialect, cues) in try bothDialects(after) {
            XCTAssertEqual(cues, expected, dialect)
            for (i, cue) in cues.enumerated() {
                XCTAssertEqual(cue.last?.vposition, "10.0", "\(dialect) cue \(i): lowest line")
                XCTAssertTrue(cue.allSatisfy { $0.valign == "bottom" && $0.halign == "center" && $0.hposition == "0.0" },
                              "\(dialect) cue \(i)")
            }
        }
        // The file's spacing where the cue had one, the survey's (6 %) where
        // it is stacked afresh, the exporter's (7 %) where it only hangs.
        let lines = try smpte(after).map { $0.map(\.vposition) }
        XCTAssertEqual(lines[0], ["16.0", "10.0"])
        XCTAssertEqual(lines[2], ["16.0", "10.0"])
        XCTAssertEqual(lines[5], ["24.0", "17.0", "10.0"])
        XCTAssertEqual(lines[11], ["16.0", "10.0"])
        XCTAssertEqual(lines[13], ["16.0", "10.0"])
        XCTAssertEqual(lines[14], ["28.0", "22.0", "16.0", "10.0"])

        for (i, cue) in after.subtitles.enumerated() {
            XCTAssertNotEqual(SubtitleReformat.shape(of: cue), .mixed, "cue \(i)")
            XCTAssertFalse(cue.useCustomPosition, "cue \(i) is on the track's layout")
            XCTAssertEqual(cue.textBlocks.map(\.language), before.subtitles[i].textBlocks.map(\.language))
        }
    }

    /// The default case on the zoo: only the cues on the band move. Every
    /// other cue must be written exactly as before by BOTH exporters — the
    /// "safe area, top" cue and line, which SMPTE-only checks used to list as
    /// an exception, and the row cue, which InterOp moved unseen. Three cues
    /// here are written at the track base, so the base stays: the track gains
    /// no default, and the cues on the band carry the new height themselves.
    func testCuesThatAreNotTargetedAreWrittenExactlyAsBefore() throws {
        let before = zoo()
        let survey = SubtitleReformat.survey(of: [before])
        XCTAssertEqual(survey.bandPosition, 8.0)

        var reformat = SubtitleReformat()
        reformat.verticalPosition = 10
        let after = reformat.applying(to: before, reference: survey)

        // A line shift is, like "safe area, bottom", written at the base: it
        // is at 8 % and on the band.
        let onBand: Set<Int> = [0, 1, 3, 4, 5, 10, 14, 15, 16]
        XCTAssertEqual(survey.cuesOnBand, onBand.count)
        try assertWrittenAsBefore(after, before, cues: before.subtitles.indices.filter { !onBand.contains($0) })
        for (dialect, cues) in try bothDialects(after) {
            for i in onBand {
                XCTAssertEqual(cues[i].last?.vposition, "10.0", "\(dialect): cue \(i) is on the band")
            }
        }
        // Cue 7 hangs from the top and cue 13 has a top line and a "safe
        // area, bottom" line: each is written at the base. Cue 9 is a
        // teletext row, written on the row grid in both dialects — compared
        // with the export of the track before the reformat, not a literal.
        XCTAssertEqual(try smpte(after)[13], [WrittenLine(valign: "top", vposition: "8.0", halign: "center", hposition: "0.0"),
                                              WrittenLine(valign: "bottom", vposition: "8.0", halign: "center", hposition: "0.0")])
        XCTAssertEqual(try interop(after)[9], try interop(before)[9])
        XCTAssertEqual(try smpte(after)[9], try smpte(before)[9])
        XCTAssertEqual(after.metadata, before.metadata, "the base is not moved, and no default is added")
        for i in [7, 9, 13] {
            XCTAssertEqual(after.subtitles[i], before.subtitles[i], "cue \(i) is not rewritten")
        }
        XCTAssertEqual(reformat.impact(on: [before]).cuesMovedVertically, onBand.count)

        for (i, cue) in after.subtitles.enumerated() {
            // Never produced: a cue that was not half-positioned must not
            // become so.
            if SubtitleReformat.shape(of: before.subtitles[i]) != .mixed {
                XCTAssertNotEqual(SubtitleReformat.shape(of: cue), .mixed, "cue \(i)")
            }
        }
    }

    /// Reformat is a button an operator presses twice. The second press must
    /// find nothing to do — whatever was ticked, and whether or not the track
    /// default could follow the first time — or the button stays enabled on a
    /// film that already has the settings, and a package file is taken over
    /// for a rewrite that changes no line.
    func testReformattingTwiceChangesNothingTheSecondTime() throws {
        var band = SubtitleReformat()
        band.verticalPosition = 10
        band.horizontal = .init(anchor: .center, offset: 0)
        var everything = band
        everything.movesCuesPlacedElsewhereVertically = true
        everything.movesCuesPlacedElsewhereHorizontally = true
        everything.horizontal = .init(anchor: .left, offset: 5)

        for (name, before) in [("zoo", zoo()), ("film", try film()), ("plain", plainTrack()),
                               ("srt", try srtWithTopCues())] {
            for (which, reformat) in [("band", band), ("everything", everything)] {
                let once = apply(reformat, to: before)
                XCTAssertFalse(reformat.impact(on: [before]).changesNothing, "\(name), \(which)")
                let twice = apply(reformat, to: once)
                XCTAssertEqual(twice.subtitles, once.subtitles, "\(name), \(which)")
                XCTAssertEqual(twice.metadata, once.metadata, "\(name), \(which)")
                XCTAssertTrue(reformat.impact(on: [once]).changesNothing, "\(name), \(which)")
            }
        }
    }

    /// A horizontal reformat clears line horizontals and never adds a line
    /// position, so it cannot leave a cue half-positioned that was not — and
    /// a cue whose only line position was sideways comes out hung.
    func testAHorizontalReformatNeverLeavesACueHalfPositioned() {
        let before = zoo()
        var reformat = SubtitleReformat()
        reformat.horizontal = .init(anchor: .left, offset: 5)
        reformat.movesCuesPlacedElsewhereHorizontally = true
        let after = apply(reformat, to: before)

        XCTAssertEqual(SubtitleReformat.shape(of: before.subtitles[12]), .mixed)
        XCTAssertEqual(SubtitleReformat.shape(of: after.subtitles[12]), .hung)
        for (i, cue) in after.subtitles.enumerated() where SubtitleReformat.shape(of: before.subtitles[i]) != .mixed {
            XCTAssertNotEqual(SubtitleReformat.shape(of: cue), .mixed, "cue \(i)")
        }
        XCTAssertTrue(after.subtitles.allSatisfy { $0.textBlocks.allSatisfy { $0.horizontalPosition == nil } })
    }

    // MARK: - Horizontal

    /// The six canonical pairs, and the proof that they are canonical: the
    /// exporter's public `DCPHorizontal.attributes` turns each back into the
    /// anchor and offset it was made from.
    func testAPlacementIsStoredAsThePairTheExporterReadsBack() {
        typealias Placement = SubtitleReformat.HorizontalPlacement
        XCTAssertTrue(Placement(anchor: .center, offset: 0).modelPair == (.centered, .center))
        XCTAssertTrue(Placement(anchor: .center, offset: 10).modelPair == (.percentage(60), .center))
        XCTAssertTrue(Placement(anchor: .center, offset: -10).modelPair == (.percentage(40), .center))
        XCTAssertTrue(Placement(anchor: .left, offset: 0).modelPair == (.leftAligned, .left))
        XCTAssertTrue(Placement(anchor: .left, offset: 10).modelPair == (.percentage(10), .left))
        XCTAssertTrue(Placement(anchor: .right, offset: 0).modelPair == (.rightAligned, .right))
        XCTAssertTrue(Placement(anchor: .right, offset: 10).modelPair == (.percentage(90), .right))

        for anchor in SubtitleReformat.Anchor.allCases {
            for offset in [0.0, 10.0, 12.3] {
                let pair = Placement(anchor: anchor, offset: offset).modelPair
                let written = DCPHorizontal.attributes(horizontal: pair.horizontal, alignment: pair.alignment)
                XCTAssertEqual(written.halign, anchor.rawValue)
                XCTAssertEqual(String(format: "%.1f", written.hposition), String(format: "%.1f", offset))
            }
        }
    }

    /// Alignment and position are written together or not at all. The
    /// majority of the film moves to the left margin; the speaker someone
    /// placed at `Halign="left" Hposition="10"` keeps that place; nothing
    /// changes height.
    func testAHorizontalReformatIsWhatBothExportersWrite() throws {
        let before = try film()
        var reformat = SubtitleReformat()
        reformat.horizontal = .init(anchor: .left, offset: 5)
        let after = apply(reformat, to: before)

        let was = try smpte(before)
        for (dialect, cues) in try bothDialects(after) {
            for i in 0..<10 {
                XCTAssertTrue(cues[i].allSatisfy { $0.halign == "left" && $0.hposition == "5.0" }, "\(dialect) cue \(i)")
            }
            XCTAssertTrue(cues[speaker].allSatisfy { $0.halign == "left" && $0.hposition == "10.0" },
                          "\(dialect): the speaker placed by hand stays")
            XCTAssertEqual(cues.map { $0.map(\.vposition) }, was.map { $0.map(\.vposition) }, dialect)
            XCTAssertEqual(cues.map { $0.map(\.valign) }, was.map { $0.map(\.valign) }, dialect)
        }

        XCTAssertEqual(after.defaultHorizontalPosition, .percentage(5))
        XCTAssertEqual(after.defaultAlignment, .left)
        for i in 0..<10 {
            XCTAssertTrue(after.subtitles[i].textBlocks.allSatisfy { $0.horizontalPosition == nil },
                          "a line horizontal left behind is combined with the NEW alignment at export")
            XCTAssertEqual(after.subtitles[i].horizontalPosition, .percentage(5))
            XCTAssertEqual(after.subtitles[i].alignment, .left)
        }
        XCTAssertEqual(after.subtitles[speaker].textBlocks, before.subtitles[speaker].textBlocks)
        XCTAssertTrue(after.subtitles[speaker].useCustomPosition)

        let impact = reformat.impact(on: [before])
        XCTAssertEqual(impact.cuesMovedHorizontally, 10)
        XCTAssertEqual(impact.cuesMovedVertically, 0)
    }

    func testSpeakerCuesMoveOnlyWhenTheOperatorAsks() throws {
        let before = try film()
        var reformat = SubtitleReformat()
        reformat.horizontal = .init(anchor: .right, offset: 0)
        reformat.movesCuesPlacedElsewhereHorizontally = true
        let after = apply(reformat, to: before)

        for (dialect, cues) in try bothDialects(after) {
            XCTAssertTrue(cues.joined().allSatisfy { $0.halign == "right" && $0.hposition == "0.0" }, dialect)
        }
        XCTAssertEqual(after.defaultHorizontalPosition, .rightAligned)
        XCTAssertEqual(reformat.impact(on: [before]).cuesMovedHorizontally, 11)
    }

    /// Both at once, on cues that follow the track: the two characteristics
    /// are decided independently per cue and the result is still one layout.
    func testHeightAndPlacementTogether() throws {
        let before = plainTrack()
        var reformat = SubtitleReformat()
        reformat.verticalPosition = 12
        reformat.horizontal = .init(anchor: .center, offset: -20)
        let after = apply(reformat, to: before)

        for (dialect, cues) in try bothDialects(after) {
            XCTAssertEqual(cues[0], [WrittenLine(valign: "bottom", vposition: "12.0", halign: "center", hposition: "-20.0")], dialect)
            XCTAssertEqual(cues[4], [WrittenLine(valign: "bottom", vposition: "30.0", halign: "center", hposition: "-20.0")],
                           "\(dialect): raised by hand, but centred like the others — so it moves sideways only")
        }
    }

    // MARK: - Impact

    func testTheDryRunNamesEachStyleKeyThatChanges() throws {
        var reformat = SubtitleReformat()
        reformat.fontSize = 44
        reformat.effectSize = 1.5      // the film already says "1.5"
        reformat.aspectAdjust = 1      // not stated: written, though the exporter already used it

        let impact = reformat.impact(on: [try film()])
        XCTAssertEqual(impact.styleChanges, [
            .init(key: "dcp_font_size", from: "40", to: "44"),
            .init(key: "dcp_font_aspect", from: "1.00", to: "1.00"),
        ])
        XCTAssertEqual(impact.tracksChanged, 1)
        XCTAssertEqual(impact.cuesInChangedTracks, 11)
        XCTAssertEqual(impact.cuesMovedVertically, 0)
        XCTAssertEqual(impact.cuesMovedHorizontally, 0)
        XCTAssertEqual(impact.cuesRecoloured, 0)
    }

    /// Over several tracks: only the tracks that change are counted, and
    /// "from" is left out when they do not start from the same value.
    func testTheDryRunCountsOnlyTheTracksThatChange() {
        let a = track([hung(), hung()], metadata: ["dcp_font_size": "42"])
        let b = track([hung()], metadata: ["dcp_font_size": "36"])
        let c = track([hung(), hung(), hung()], metadata: ["dcp_font_size": "44"])

        var reformat = SubtitleReformat()
        reformat.fontSize = 44
        let impact = reformat.impact(on: [a, b, c])
        XCTAssertEqual(impact.tracksChanged, 2)
        XCTAssertEqual(impact.cuesInChangedTracks, 3)
        XCTAssertEqual(impact.styleChanges, [.init(key: "dcp_font_size", from: nil, to: "44")])

        reformat.fontSize = 36
        XCTAssertEqual(reformat.impact(on: [a, c]).styleChanges.first?.from, nil)
        XCTAssertEqual(reformat.impact(on: [a, b]).styleChanges, [.init(key: "dcp_font_size", from: "42", to: "36")])
    }

    /// The confirmation names the cues that move only because "Also move the
    /// cues placed elsewhere" is ticked. On an SRT with top titles the cues
    /// on the band are STORED differently with the box than without it —
    /// custom positions while the default has to stay for the titles, the
    /// track's own layout once it can follow — though both exporters write
    /// them at the same place. Counted on the stored cues, all five were
    /// "placed apart from the others"; two are.
    func testOnlyTheCuesPlacedElsewhereAreCountedAsMovedOnRequest() throws {
        let srt = try srtWithTopCues()
        var reformat = SubtitleReformat()
        reformat.verticalPosition = 10
        XCTAssertEqual(reformat.cuesPlacedElsewhereMoved(in: [srt]), 0, "the box is not ticked")

        var withTheBox = reformat
        withTheBox.movesCuesPlacedElsewhereVertically = true
        XCTAssertNotEqual(apply(withTheBox, to: srt).subtitles[0], apply(reformat, to: srt).subtitles[0],
                          "the premise: the same place, stored differently")
        XCTAssertEqual(try smpte(apply(withTheBox, to: srt))[0], try smpte(apply(reformat, to: srt))[0])
        XCTAssertEqual(withTheBox.cuesPlacedElsewhereMoved(in: [srt]), 2)

        // On the film: the raised credit and the top cue; and, once the
        // placement across the picture is asked for too, the speaker.
        let film = try film()
        XCTAssertEqual(withTheBox.cuesPlacedElsewhereMoved(in: [film]), 2)
        withTheBox.horizontal = .init(anchor: .center, offset: 0)
        XCTAssertEqual(withTheBox.cuesPlacedElsewhereMoved(in: [film]), 2, "the horizontal box is not ticked")
        withTheBox.movesCuesPlacedElsewhereHorizontally = true
        XCTAssertEqual(withTheBox.cuesPlacedElsewhereMoved(in: [film, srt]), 5)

        // A box qualifies a characteristic; alone it moves nothing.
        var boxesOnly = SubtitleReformat()
        boxesOnly.movesCuesPlacedElsewhereVertically = true
        boxesOnly.movesCuesPlacedElsewhereHorizontally = true
        XCTAssertEqual(boxesOnly.cuesPlacedElsewhereMoved(in: [film]), 0)
    }

    // MARK: - One cue

    /// "Use the Cue at the Playhead" fills the fields from where a cue's
    /// lines really are. A top cue has no value the Vertical field can hold.
    func testThePlacementOfOneCueIsWhereItsLinesResolve() throws {
        let film = try film()
        func placement(_ index: Int) -> (vertical: Double?, horizontal: SubtitleReformat.HorizontalPlacement?) {
            SubtitleReformat.placement(of: film.subtitles[index], in: film)
        }
        XCTAssertEqual(placement(0).vertical, 8.0)
        XCTAssertEqual(placement(0).horizontal, .init(anchor: .center, offset: 0))
        XCTAssertEqual(placement(raised).vertical, 30.0)
        XCTAssertNil(placement(top).vertical)
        XCTAssertEqual(placement(speaker).vertical, 8.0)
        XCTAssertEqual(placement(speaker).horizontal, .init(anchor: .left, offset: 10))

        let plain = plainTrack()
        XCTAssertEqual(SubtitleReformat.placement(of: plain.subtitles[0], in: plain).vertical, 8.0)
        XCTAssertEqual(SubtitleReformat.placement(of: plain.subtitles[4], in: plain).vertical, 30.0)

        // Two lines placed differently: no single placement to offer.
        let split = cue([line(at: 14, horizontal: .percentage(20)), line(at: 8)],
                        vertical: .percentage(8), custom: true)
        XCTAssertNil(SubtitleReformat.placement(of: split, in: track([split])).horizontal)
    }

    // MARK: - What is never touched

    /// Timing, text, spot numbers, language, italics and the cue order belong
    /// to the author. Every characteristic and every flag at once must leave
    /// them alone.
    func testTimingTextAndRunStylesAreNeverTouched() throws {
        var before = try film()
        before.subtitles[0].textBlocks[0].segments = [TextSegment(text: "Un mot ", style: []),
                                                      TextSegment(text: "penché", style: [.italic, .bold, .underline])]
        var reformat = SubtitleReformat()
        reformat.fontSize = 36
        reformat.bold = false
        reformat.colorAARRGGBB = "FFFFFF00"
        reformat.recoloursWordsWithOwnColour = true
        reformat.verticalPosition = 12
        reformat.movesCuesPlacedElsewhereVertically = true
        reformat.horizontal = .init(anchor: .left, offset: 5)
        reformat.movesCuesPlacedElsewhereHorizontally = true
        let after = apply(reformat, to: before)

        XCTAssertEqual(after.id, before.id)
        XCTAssertEqual(after.name, before.name)
        XCTAssertEqual(after.language, before.language)
        XCTAssertEqual(after.subtitles.map(\.id), before.subtitles.map(\.id))
        XCTAssertEqual(after.subtitles.map(\.startTime), before.subtitles.map(\.startTime))
        XCTAssertEqual(after.subtitles.map(\.endTime), before.subtitles.map(\.endTime))
        XCTAssertEqual(after.subtitles.map(\.spotNumber), before.subtitles.map(\.spotNumber))
        XCTAssertEqual(after.subtitles.map(\.plainText), before.subtitles.map(\.plainText))
        XCTAssertEqual(after.subtitles.map { $0.textBlocks.map { $0.segments.map(\.style) } },
                       before.subtitles.map { $0.textBlocks.map { $0.segments.map(\.style) } })
    }
}
