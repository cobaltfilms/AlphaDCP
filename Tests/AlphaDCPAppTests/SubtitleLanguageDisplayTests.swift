import XCTest
import AlphaSubCore
import AlphaSubDCPRead
import AlphaDCPKit
@testable import AlphaDCPApp

/// What the reel editor and the Metadata tab say about a CPL's subtitle
/// language (#6, #43).
@MainActor
final class SubtitleLanguageDisplayTests: XCTestCase {

    /// `AlphaDCPDocument` holds its model `unowned`.
    private var model: AlphaDCPModel!

    override func tearDown() {
        model = nil
        super.tearDown()
    }

    /// #6: on Auto the reel editor's picker names the language it found —
    /// "Auto (from tracks): FR" — and it is the one the name is built with
    /// (`DCPComposition.subtitleDCNC`), whatever the CPL is set to.
    func testAutoNamesTheLanguageItFound() {
        model = AlphaDCPModel()
        model.createProject(title: "ExampleFilm", profile: .smpteBv21, fps: 24)
        let document = model.document!
        let trackID = document.addPreparedSubtitleTrack(
            Track(name: "Subtitles", language: LanguageCode("fr")))
        var composition = DCPComposition(standard: .smpte, title: "ExampleFilm")
        var reel = DCPReel()
        reel.subtitle = .projectSubtitle(trackID: trackID, editRateNum: 24, duration: 240)
        composition.reels = [reel]
        document.dcpCompositions = [composition]

        let editor = ReelEditorModel(initial: document.dcpCompositions, document: document)
        XCTAssertEqual(editor.cplLanguage, "auto")
        XCTAssertEqual(editor.autoSubtitleDCNC, "FR")
        // An explicit choice names the CPL, but Auto still says what it would find.
        editor.cplLanguage = "NL"
        XCTAssertEqual(editor.autoSubtitleDCNC, "FR")
        XCTAssertEqual(editor.composition.subtitleDCNC { _ in "fr" }, "NL")
    }

    /// #43: one language token is laid out against the trailing edge, not in
    /// the middle of the width it was offered.
    func testTokensTakeOnlyTheWidthTheyNeed() {
        let rows = TokenFlowLayout.rows(for: [CGSize(width: 80, height: 20)],
                                        maxWidth: 260, spacing: 4)
        XCTAssertEqual(rows, [.init(indices: [0], width: 80, height: 20)])

        let wrapped = TokenFlowLayout.rows(for: Array(repeating: CGSize(width: 100, height: 20), count: 3),
                                           maxWidth: 260, spacing: 4)
        XCTAssertEqual(wrapped.map(\.indices), [[0, 1], [2]])
        XCTAssertEqual(wrapped.map(\.width), [204, 100])
    }
}

/// The Metadata tab reads the sound file and the
/// subtitle files in tasks keyed by what they read, and keeps a result only
/// while its key is current. These pin the keys.
@MainActor
final class MetadataEditorKeyTests: XCTestCase {

    func testTwoCompositionsOnOneSoundFileAreDifferentProbes() {
        XCTAssertNotEqual(CPLMetadataEditor.SoundKey(compositionID: UUID(), path: "/essence/snd.mxf"),
                          CPLMetadataEditor.SoundKey(compositionID: UUID(), path: "/essence/snd.mxf"))
    }

    func testATrackLanguageChangeAsksAgain() {
        let composition = DCPComposition(standard: .smpte, title: "ExampleFilm")
        let id = UUID()
        func key(_ language: String) -> CPLMetadataEditor.LanguageKey {
            CPLMetadataEditor.LanguageKey(composition: composition, standard: .smpte, sources: [],
                                          metadata: DCPCPLMetadata(), trackLanguages: [id: language])
        }
        XCTAssertEqual(key("fr"), key("fr"))
        XCTAssertNotEqual(key("fr"), key("nl"))
    }
}
