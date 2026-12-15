import XCTest
import AlphaSubDCPRead
@testable import AlphaDCPKit

/// What the Composition pane's CPL tabs read (GitHub issue cobaltfilms/AlphaDCP#21):
/// the language codes of the CPL's name, else of its content, then whatever
/// else in the names tells the project's CPLs apart.
final class CPLTabLabelTests: XCTestCase {

    // MARK: Fixtures

    private let frenchTrack = UUID()
    private let dutchTrack = UUID()

    private func trackLanguage(_ id: UUID) -> String? {
        switch id {
        case frenchTrack: return "fr"
        case dutchTrack: return "nl-BE"
        default: return nil
        }
    }

    private func asset(_ kind: DCPAssetKind, language: String? = nil,
                       track: UUID? = nil) -> DCPAssetRef {
        var ref = DCPAssetRef(uuid: UUID(), kind: kind, editRateNum: 24, editRateDen: 1,
                              intrinsicDuration: 240, entryPoint: 0, duration: 240)
        ref.language = language
        ref.sourceTrackID = track
        return ref
    }

    private func cpl(_ title: String, sound: String? = nil, subtitleTrack: UUID? = nil,
                     subtitleTag: String? = nil, explicit: String? = nil) -> DCPComposition {
        var reel = DCPReel(uuid: UUID())
        reel.picture = asset(.picture)
        if let sound { reel.sound = asset(.sound, language: sound) }
        if subtitleTrack != nil || subtitleTag != nil {
            reel.subtitle = asset(.subtitle, language: subtitleTag, track: subtitleTrack)
        }
        var composition = DCPComposition(standard: .smpte, title: title, reels: [reel])
        composition.language = explicit
        return composition
    }

    private func texts(_ compositions: [DCPComposition]) -> [String] {
        CPLTabLabel.labels(for: compositions, trackLanguage: trackLanguage).map(\.text)
    }

    private func name(language: String = "EN-FR", territory: String = "BE",
                      audio: String = "51", aspect: String = "S-239",
                      type: String = "FTR", package: String = "VF") -> String {
        "AQuietSea_\(type)_\(aspect)_\(language)_\(territory)_\(audio)_2K_XYZ_20261214_DEMO_SMPTE_\(package)"
    }

    // MARK: One CPL

    func testOneCPL() {
        let cases: [(String, DCPComposition, String, UInt)] = [
            // The name wins over what the reels hold: this is the bug report.
            ("name over content", cpl(name(language: "EN-NL"), sound: "fr", subtitleTrack: frenchTrack),
             "EN-NL", #line),
            ("name with no subtitles", cpl(name(language: "EN-XX")), "EN-XX", #line),
            // As written: in DCNC the case is information.
            ("lower-case name", cpl(name(language: "en-fr")), "en-fr", #line),
            ("burned-in subtitles", cpl(name(language: "EN-fr")), "EN-fr", #line),
            // Forms the shared parser does not take, found here.
            ("closed captions", cpl(name(language: "EN-EN-CCAP", territory: "US-PG")),
             "EN-EN-CCAP", #line),
            ("three languages", cpl(name(language: "FR-EN-NL")), "FR-EN-NL", #line),
            ("two subtitle languages", cpl(name(language: "EN-FR+NL")), "EN-FR+NL", #line),
            // A territory-rating is not a language, however it is lettered:
            // with no language field, the content speaks.
            ("no language field, lettered rating",
             cpl("AQuietSea_FTR_F_BE-AL_51_2K_XYZ_20261214_DEMO_SMPTE_OV",
                 sound: "nl", subtitleTrack: frenchTrack), "NL-FR", #line),
            ("no language field, nothing held",
             cpl("AQuietSea_FTR_F_US-PG_51_2K_XYZ_20261214_DEMO_SMPTE_OV"), "CPL 1", #line),
            // A name with no language field falls back to the content.
            ("no language field", cpl("AQuietSea_FTR_S-239_51_2K_XYZ_20261214_DEMO_SMPTE_OV",
                                      sound: "en", subtitleTrack: frenchTrack), "EN-FR", #line),
            // Not a DCNC name at all.
            // Through the DCNC table, as the export names it: en-GB is EGB,
            // nl-BE Flemish (VLS).
            ("plain title, both from content", cpl("CPL 1", sound: "en-GB", subtitleTrack: dutchTrack),
             "EGB-VLS", #line),
            ("asset's own tag", cpl("Feature", sound: "de", subtitleTag: "it"), "DE-IT", #line),
            ("explicit subtitle choice", cpl("Feature", sound: "en", subtitleTrack: frenchTrack,
                                             explicit: "NL"), "EN-NL", #line),
            ("sound, no subtitles", cpl("Feature", sound: "en"), "EN-XX", #line),
            // No audio language known: the subtitle code alone, never "XX-FR".
            ("subtitles only", cpl("Feature", subtitleTrack: frenchTrack), "FR", #line),
            ("explicit XX, nothing else", cpl("Feature", explicit: "XX"), "CPL 1", #line),
            ("nothing known", cpl("Feature"), "CPL 1", #line),
            ("half-typed name", cpl("AQuietSea_FTR", subtitleTrack: frenchTrack), "FR", #line),
        ]
        for (label, composition, expected, line) in cases {
            XCTAssertEqual(texts([composition]), [expected], label, line: line)
        }
    }

    // MARK: Fields that differ

    func testFieldsThatDifferAreAppended() {
        let cases: [(String, [String], [String], UInt)] = [
            ("only the languages differ",
             [name(language: "EN-FR"), name(language: "EN-NL")],
             ["EN-FR", "EN-NL"], #line),
            ("the sound differs",
             [name(audio: "71"), name(language: "EN-NL", audio: "51")],
             ["EN-FR · 7.1", "EN-NL · 5.1"], #line),
            ("atmos",
             [name(audio: "71-Atmos"), name(audio: "51")],
             ["EN-FR · 7.1 ATMOS", "EN-FR · 5.1"], #line),
            ("aspect and package",
             [name(aspect: "S-239", package: "OV"), name(aspect: "F-185", package: "VF")],
             ["EN-FR · S-239 · OV", "EN-FR · F-185 · VF"], #line),
            ("territory",
             [name(territory: "BE"), name(territory: "FR-12")],
             ["EN-FR · BE", "EN-FR · FR-12"], #line),
            // The rating after a captions field is still the territory's.
            ("territory after a captions field",
             [name(language: "EN-EN-CCAP", territory: "US-PG"),
              name(language: "EN-EN-CCAP", territory: "US-R")],
             ["EN-EN-CCAP · US-PG", "EN-EN-CCAP · US-R"], #line),
            // With no language field, a lettered rating is read as territory.
            ("lettered rating, no language field",
             ["AQuietSea_FTR_F_BE-AL_51_2K_XYZ_20261214_DEMO_SMPTE_OV",
              "AQuietSea_FTR_F_BE-KT_51_2K_XYZ_20261214_DEMO_SMPTE_OV"],
             ["BE-AL", "BE-KT"], #line),
            ("2D / 3D",
             [name(type: "FTR-2D"), name(type: "FTR-3D")],
             ["EN-FR · 2D", "EN-FR · 3D"], #line),
            ("a field one name lacks",
             [name(), "AQuietSea_FTR_S-239_EN-NL_51_2K_XYZ_20261214_DEMO_SMPTE_VF"],
             ["EN-FR · BE", "EN-NL"], #line),
            // A CPL with a plain title takes no part: its blanks are not a
            // difference, so the others do not grow a "5.1".
            ("a plain title among names",
             [name(language: "EN-FR"), name(language: "EN-NL"), "CPL 3"],
             ["EN-FR", "EN-NL", "CPL 3"], #line),
            // The date, studio and facility are not versions.
            ("different dates",
             ["AQuietSea_FTR_S-239_EN-FR_BE_51_2K_XYZ_20261214_DEMO_SMPTE_VF",
              "AQuietSea_FTR_S-239_EN-NL_BE_51_2K_XYZ_20261201_DEMO_SMPTE_VF"],
             ["EN-FR", "EN-NL"], #line),
        ]
        for (label, titles, expected, line) in cases {
            XCTAssertEqual(texts(titles.map { cpl($0) }), expected, label, line: line)
        }
    }

    // MARK: Duplicates

    /// Every tab carries its number, so tabs reading the same stay apart
    /// and "CPL 2" in an export warning is found at a glance.
    func testEveryTabCarriesItsNumber() {
        let cases: [(String, [DCPComposition], [String], UInt)] = [
            ("two identical names", [cpl(name()), cpl(name()), cpl(name(language: "EN-NL"))],
             ["1 · EN-FR", "2 · EN-FR", "3 · EN-NL"], #line),
            ("same content, plain titles",
             [cpl("ExampleFilm", sound: "en", subtitleTrack: frenchTrack),
              cpl("ExampleFilm copy", sound: "en", subtitleTrack: frenchTrack)],
             ["1 · EN-FR", "2 · EN-FR"], #line),
            // Nothing known: the number is the text, not drawn twice.
            ("nothing known twice", [cpl("A"), cpl("B")], ["CPL 1", "CPL 2"], #line),
            // Burned-in beside closed subtitles: two versions, two labels.
            ("case tells them apart", [cpl(name(language: "EN-fr")), cpl(name(language: "EN-FR"))],
             ["1 · EN-fr", "2 · EN-FR"], #line),
            ("differing fields", [cpl(name(audio: "71")), cpl("Feature"), cpl(name(audio: "51"))],
             ["1 · EN-FR · 7.1", "CPL 2", "3 · EN-FR · 5.1"], #line),
        ]
        for (label, compositions, expected, line) in cases {
            let labels = CPLTabLabel.labels(for: compositions, trackLanguage: trackLanguage)
            XCTAssertEqual(labels.map(\.display), expected, label, line: line)
            XCTAssertEqual(labels.map(\.ordinal), Array(1...compositions.count), label, line: line)
        }
        let labels = CPLTabLabel.labels(for: [cpl(name()), cpl("Feature")], trackLanguage: trackLanguage)
        XCTAssertTrue(labels[0].showsOrdinal)
        XCTAssertFalse(labels[1].showsOrdinal, "\"CPL 2\" already says it")
    }

    // MARK: Tooltip and display

    func testTheTooltipCarriesTheWholeName() {
        let title = name()
        let labels = CPLTabLabel.labels(for: [cpl("ExampleFilm"), cpl(title)], trackLanguage: trackLanguage)
        XCTAssertEqual(labels[1].help, "CPL 2 — \(title)")
        XCTAssertEqual(labels[0].help, "CPL 1 — ExampleFilm")
        XCTAssertEqual(CPLTabLabel.labels(for: [cpl("")], trackLanguage: trackLanguage)[0].help, "CPL 1")
    }

    /// AlphaShared's rule: CCAP, OCAP and OPNCAP close the field; SL is
    /// Slovenian, not a suffix; XX stands alone for "no subtitles".
    func testWhatCountsAsALanguageField() {
        for field in ["EN-FR", "en-fr", "EN-fr", "EN-XX", "XX-FR", "FR-EN-NL", "EN-FR+NL",
                      "EN-EN-CCAP", "EN-XX-OCAP", "FR-NL-SL", "EN-FR-OPNCAP"] {
            XCTAssertTrue(CPLTabLabel.isLanguageField(field), field)
        }
        for field in ["US-PG", "BE-AL", "FR-12", "S-239", "51-ATMOS", "FTR-2D", "EN", "EN-CCAP",
                      "EN-FR-NL-DE", "EN-", "-FR", "EN-FR+", "QQ-FR", "VF-2", "SMPTE",
                      "EN-FR-NL-SL", "EN-FR+XX", "EN-XX-FR"] {
            XCTAssertFalse(CPLTabLabel.isLanguageField(field), field)
        }
    }

    func testTheSoundReadsAsChannels() {
        XCTAssertEqual(CPLTabLabel.audioDisplay("51"), "5.1")
        XCTAssertEqual(CPLTabLabel.audioDisplay("71-ATMOS"), "7.1 ATMOS")
        XCTAssertEqual(CPLTabLabel.audioDisplay("51-HI-VI"), "5.1 HI-VI")
        XCTAssertEqual(CPLTabLabel.audioDisplay("MOS"), "MOS")
    }

    /// The label follows the name: renaming the language field changes it.
    func testTheLabelFollowsTheName() {
        var composition = cpl(name(language: "EN-FR"), sound: "en", subtitleTrack: frenchTrack)
        XCTAssertEqual(texts([composition]), ["EN-FR"])
        composition.title = name(language: "EN-NL")
        XCTAssertEqual(texts([composition]), ["EN-NL"])
        composition.title = "AQuietSea"
        XCTAssertEqual(texts([composition]), ["EN-FR"], "back to the content once the name says nothing")
    }

    // MARK: A copy not named yet

    /// A subtitle file stating no language in the CPL: the copy of an
    /// "EN-EN" CPL read "EN".
    func testACopyNotNamedYetReadsTheSubtitleLanguageItsNameWasCopiedFrom() {
        var original = cpl(name(language: "EN-EN"), sound: "en")
        original.reels[0].subtitle = asset(.subtitle)
        original.titleLanguage = "EN"
        var copy = original
        copy.uuid = UUID()
        copy.title = DCPPackageName.unnamedCPLTitle(2)
        XCTAssertEqual(texts([original, copy]).map { $0.components(separatedBy: " · ").first },
                       ["EN-EN", "EN-EN"])

        // Named since: its own name is read, never the old claim.
        var named = copy
        named.title = "Something else"
        XCTAssertEqual(texts([original, named])[1], "EN")
        // A content language still wins over the old name's.
        var stated = copy
        stated.reels[0].subtitle = asset(.subtitle, language: "fr")
        XCTAssertEqual(texts([original, stated])[1].components(separatedBy: " · ").first, "EN-FR")
    }
}
