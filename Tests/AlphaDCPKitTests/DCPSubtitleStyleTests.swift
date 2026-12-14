import XCTest
import AlphaSubCore
@testable import AlphaDCPKit

/// These are byte-identity tests, not behaviour tests.
///
/// `DCPSubtitleStyle` sits between the project model and the unchanged
/// `DCPSMPTEFormat` / `DCPInterOpFormat` exporters, which emit metadata values
/// **verbatim** into the XML. So any reformatting here — `1.5` becoming `1.50`,
/// a lowercase hex becoming uppercase, a key being dropped as "default" —
/// changes shipped packages. Those are exactly the failures that surface at a
/// film lab rather than in CI, so they get pinned here.
final class DCPSubtitleStyleTests: XCTestCase {

    private func track(_ metadata: [String: String]) -> Track {
        var t = Track(name: "Test")
        t.metadata = metadata
        return t
    }

    /// Values chosen to be *hostile*: the sheet's `%.2f` spelling, the
    /// exporter's bare spelling, a lowercase hex, a 6-digit hex.
    private let realistic: [String: String] = [
        "dcp_font_id": "Arial",
        "dcp_font_urn": "urn:uuid:d86e5ebf-1111-2222-3333-444455556666",
        "dcp_font_uri": "Arial.ttf",
        "dcp_font_color": "FFF2F2F2",
        "dcp_font_size": "42",
        "dcp_font_weight": "normal",
        "dcp_font_effect": "border",
        "dcp_font_effectColor": "FF000000",
        "dcp_font_effectSize": "1.50",
        "dcp_font_aspect": "1.00",
        "dcp_line_height": "1.20",
        "dcp_namespace": "http://www.smpte-ra.org/schemas/428-7/2014/DCST",
        "dcp_language_raw": "fr-FR",
        "dcp_reel_id": "urn:uuid:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
        "dcp_start_time": "00:00:00:000",
    ]

    // MARK: The gate

    func testExtractThenApplyIsByteIdentical() {
        let original = track(realistic)
        let style = DCPSubtitleStyle.extract(from: original)
        let result = style.applied(to: track([:]))
        XCTAssertEqual(result.metadata, realistic,
                       "round-tripping through DCPSubtitleStyle must not alter a single byte")
    }

    /// The specific trap: the exporter's absent-fallback for effectSize is the
    /// literal "1.5", while the settings sheet writes "1.50". Both are valid
    /// inputs and each must survive as itself.
    func testNumericSpellingsSurviveExactly() {
        for spelling in ["1.5", "1.50", "1.500", "2", "0.75"] {
            let style = DCPSubtitleStyle.extract(from: track(["dcp_font_effectSize": spelling]))
            let out = style.applied(to: track([:]))
            XCTAssertEqual(out.metadata["dcp_font_effectSize"], spelling,
                           "\(spelling) must not be reformatted on round-trip")
        }
    }

    /// A value imported verbatim from a third-party package must not be
    /// "tidied up" — re-export of an import has to stay byte-identical.
    func testImportedColourIsNotCanonicalisedOnRoundTrip() {
        for hex in ["ffabcdef", "FFABCDEF", "abcdef", "#FFABCDEF"] {
            let style = DCPSubtitleStyle.extract(from: track(["dcp_font_color": hex]))
            let out = style.applied(to: track([:]))
            XCTAssertEqual(out.metadata["dcp_font_color"], hex,
                           "extract/apply must preserve \(hex) verbatim")
        }
    }

    // MARK: Omission is not the default

    /// The headline reason this type stores strings. If a key is absent it must
    /// stay absent — writing a "default" would change the emitted XML, because
    /// the exporters' own fallbacks disagree with the UI defaults (absent
    /// dcp_font_size emits 40; the UI default is 42).
    func testAbsentKeysStayAbsent() {
        let style = DCPSubtitleStyle.extract(from: track(["dcp_font_size": "42"]))
        let out = style.applied(to: track([:]))
        XCTAssertEqual(out.metadata, ["dcp_font_size": "42"])
        XCTAssertNil(out.metadata["dcp_font_effectSize"])
        XCTAssertNil(out.metadata["dcp_font_effect"])
    }

    /// A style with no value for a key must clear a stale one already on the
    /// track, otherwise reassigning a source to a different style silently
    /// inherits the previous appearance.
    func testApplyRemovesStaleKeys() {
        let empty = DCPSubtitleStyle()
        let out = empty.applied(to: track(realistic))
        for key in DCPSubtitleStyle.Key.all {
            XCTAssertNil(out.metadata[key], "\(key) should have been cleared")
        }
    }

    /// Keys this type does not own must be left strictly alone — in particular
    /// the reel-binding triple, which `DCPSubtitleSource.Binding` models, and
    /// anything unrelated to DCP.
    func testForeignKeysAreUntouched() {
        let foreign = [
            "dcp_reel_local": "1",
            "dcp_reel_index": "2",
            "dcp_reel_cpl": "some-uuid",
            "unrelated_key": "keep me",
        ]
        let style = DCPSubtitleStyle.extract(from: track(realistic))
        let out = style.applied(to: track(foreign))
        for (k, v) in foreign {
            XCTAssertEqual(out.metadata[k], v, "\(k) must not be consumed or altered")
        }
    }

    // MARK: Typed accessors

    /// Editing through a typed setter must produce exactly what the settings
    /// sheet would have produced — `%.2f`, so 1.5 becomes "1.50".
    func testTypedSettersWriteTheSheetsCanonicalForm() {
        var style = DCPSubtitleStyle()
        style.effectSize = 1.5
        style.aspect = 1.0
        style.sizePoints = 42
        style.isBold = true
        style.effect = .shadow

        XCTAssertEqual(style["dcp_font_effectSize"], "1.50")
        XCTAssertEqual(style["dcp_font_aspect"], "1.00")
        XCTAssertEqual(style["dcp_font_size"], "42")
        XCTAssertEqual(style["dcp_font_weight"], "bold")
        XCTAssertEqual(style["dcp_font_effect"], "shadow")
    }

    func testBoldRoundTripsThroughWeightStrings() {
        var style = DCPSubtitleStyle()
        style.isBold = false
        XCTAssertEqual(style["dcp_font_weight"], "normal")
        XCTAssertEqual(style.isBold, false)
        style.isBold = true
        XCTAssertEqual(style.isBold, true)
    }

    /// Imported packages are not reliably lowercase, so reading must tolerate
    /// case even though writing normalises it.
    func testEffectReadsCaseInsensitively() {
        for spelling in ["border", "Border", "BORDER"] {
            let style = DCPSubtitleStyle(raw: ["dcp_font_effect": spelling])
            XCTAssertEqual(style.effect, .border, "\(spelling) should parse")
        }
    }

    func testUnknownEffectParsesAsNil() {
        let style = DCPSubtitleStyle(raw: ["dcp_font_effect": "glow"])
        XCTAssertNil(style.effect)
        // …but is still written back verbatim rather than dropped.
        XCTAssertEqual(style.applied(to: track([:])).metadata["dcp_font_effect"], "glow")
    }

    // MARK: Colour canonicalisation

    func testCanonicalHexAcceptsTheLenientFormsTheReadersDo() {
        XCTAssertEqual(DCPSubtitleStyle.canonicalHex("#ffabcdef"), "FFABCDEF")
        XCTAssertEqual(DCPSubtitleStyle.canonicalHex("  ffabcdef "), "FFABCDEF")
        XCTAssertEqual(DCPSubtitleStyle.canonicalHex("abcdef"), "FFABCDEF",
                       "6-digit input gains an opaque alpha, alpha FIRST")
    }

    func testCanonicalHexLeavesNonsenseAlone() {
        // Better to write through a value we do not understand than to corrupt
        // it into something that looks valid.
        XCTAssertEqual(DCPSubtitleStyle.canonicalHex("not-a-colour"), "not-a-colour")
        XCTAssertEqual(DCPSubtitleStyle.canonicalHex("FFF"), "FFF")
    }

    func testColourSetterCanonicalisesButGetterDoesNot() {
        var style = DCPSubtitleStyle(raw: ["dcp_font_color": "abcdef"])
        XCTAssertEqual(style.colorAARRGGBB, "abcdef", "reading must not rewrite")
        style.colorAARRGGBB = "abcdef"
        XCTAssertEqual(style.colorAARRGGBB, "FFABCDEF", "an explicit edit canonicalises")
    }

    // MARK: Codable

    func testStyleSurvivesJSONRoundTrip() throws {
        let style = DCPSubtitleStyle.extract(from: track(realistic))
        let data = try JSONEncoder().encode(style)
        let back = try JSONDecoder().decode(DCPSubtitleStyle.self, from: data)
        XCTAssertEqual(back, style)
        XCTAssertEqual(back.applied(to: track([:])).metadata, realistic)
    }
}
