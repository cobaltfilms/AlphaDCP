import Foundation
import AlphaSubCore

// MARK: - DCP subtitle appearance
//
// Replaces the eleven `dcp_font_*` / `dcp_line_height` strings previously
// smuggled through `Track.metadata`, plus the import-only informational keys.
//
// ── Why this stores strings rather than typed fields ────────────────────────
//
// The obvious design is a struct of `Int`/`Double`/`Color` with a formatter on
// the way out. It is wrong here, for two reasons established by auditing every
// reader and writer of these keys:
//
//   1. **Omitting a key is not the same as writing its default.** The exporters
//      apply their *own* fallbacks when a key is absent, and those fallbacks
//      disagree with the UI defaults. `dcp_font_size` absent emits `40`; the UI
//      default is `42`. `dcp_font_effect` and `dcp_font_effectColor` fall back
//      to values *derived from `ExportOptions.borderWidth`/`borderColor`*, so
//      their absent-behaviour is not even constant. `dcp_font_urn` absent, with
//      font data bundled, generates a **fresh random UUID per export**. So a
//      "write only non-default values" adapter silently changes packages.
//
//   2. **Round-tripping a number is lossy in the string domain.** The settings
//      sheet writes `effectSize` and `aspect` with `%.2f`, so `1.5` becomes
//      `"1.50"`, while the exporter's absent-fallback emits the literal `"1.5"`.
//      Parsing to `Double` and re-formatting cannot preserve which of those a
//      given package used, and metadata values reach the XML verbatim.
//
// So the raw strings *are* the model. Typed accessors read through and write
// canonical form, which means a value imported from a third-party package
// survives byte-identical unless the user actually edits it — and an edited
// value is written exactly as the existing UI would have written it.

public struct DCPSubtitleStyle: Codable, Sendable, Equatable {

    /// The `dcp_*` metadata entries, exactly as they will be written back.
    private var raw: [String: String]

    public init(raw: [String: String] = [:]) {
        self.raw = raw
    }

    // MARK: Keys

    public enum Key {
        public static let fontID        = "dcp_font_id"
        public static let fontURN       = "dcp_font_urn"
        public static let fontURI       = "dcp_font_uri"
        public static let color         = "dcp_font_color"
        public static let size          = "dcp_font_size"
        public static let weight        = "dcp_font_weight"
        public static let effect        = "dcp_font_effect"
        public static let effectColor   = "dcp_font_effectColor"
        public static let effectSize    = "dcp_font_effectSize"
        public static let aspect        = "dcp_font_aspect"
        public static let lineHeight    = "dcp_line_height"

        /// Preserved for round-trip fidelity; nothing reads these back, but a
        /// re-exported import should not silently lose them.
        public static let namespace     = "dcp_namespace"
        public static let languageRaw   = "dcp_language_raw"
        public static let reelID        = "dcp_reel_id"
        public static let startTime     = "dcp_start_time"
        public static let schemaVersion = "smpte_schema_version"

        /// Everything this type owns. Deliberately excludes the reel-binding
        /// triple (`dcp_reel_local` / `_index` / `_cpl`), which is modelled by
        /// `DCPSubtitleSource.Binding`, and the transient `ExportOptions.extra`
        /// channel (`dcp_resource_id`, `dcp_reel_number`, `dcp_bilingual_lang`),
        /// which is derived per export and must never be persisted here.
        public static let all: [String] = [
            fontID, fontURN, fontURI, color, size, weight,
            effect, effectColor, effectSize, aspect, lineHeight,
            namespace, languageRaw, reelID, startTime, schemaVersion,
        ]
    }

    // MARK: Raw access

    public subscript(key: String) -> String? {
        get { raw[key] }
        set { raw[key] = newValue }
    }

    public var isEmpty: Bool { raw.isEmpty }

    // MARK: Typed accessors
    //
    // Setters write the canonical string the existing UI produces, so an edit
    // through here is indistinguishable from an edit through the old sheet.

    public var fontID: String? {
        get { raw[Key.fontID] }
        set { raw[Key.fontID] = newValue }
    }

    public var fontURN: String? {
        get { raw[Key.fontURN] }
        set { raw[Key.fontURN] = newValue }
    }

    public var fontURI: String? {
        get { raw[Key.fontURI] }
        set { raw[Key.fontURI] = newValue }
    }

    /// Point size. Note the exporters' absent-fallback is 40 while the UI
    /// default is 42 — never rely on omission to mean "default".
    public var sizePoints: Int? {
        get { raw[Key.size].flatMap(Int.init) }
        set { raw[Key.size] = newValue.map(String.init) }
    }

    public var isBold: Bool? {
        get { raw[Key.weight].map { $0 == "bold" } }
        set { raw[Key.weight] = newValue.map { $0 ? "bold" : "normal" } }
    }

    public enum Effect: String, Codable, Sendable, CaseIterable, Equatable {
        case none, border, shadow
    }

    /// Reads case-insensitively because imported packages are not reliably
    /// lowercase; writes lowercase, matching the settings sheet.
    public var effect: Effect? {
        get { raw[Key.effect].flatMap { Effect(rawValue: $0.lowercased()) } }
        set { raw[Key.effect] = newValue?.rawValue }
    }

    /// `%.2f`, matching the settings sheet. The exporter's absent-fallback is
    /// the literal `"1.5"` — a different string for the same number.
    public var effectSize: Double? {
        get { raw[Key.effectSize].flatMap(Double.init) }
        set { raw[Key.effectSize] = newValue.map { String(format: "%.2f", $0) } }
    }

    public var aspect: Double? {
        get { raw[Key.aspect].flatMap(Double.init) }
        set { raw[Key.aspect] = newValue.map { String(format: "%.2f", $0) } }
    }

    public var lineHeight: Double? {
        get { raw[Key.lineHeight].flatMap(Double.init) }
        set { raw[Key.lineHeight] = newValue.map { String(format: "%.2f", $0) } }
    }

    // MARK: Colours
    //
    // Three orderings exist in this codebase and confusing them is a known
    // trap: `Track.metadata` is AARRGGBB (alpha FIRST), `ExportOptions
    // .borderColor` is bare RRGGBB, and Core's `TextColor(hex:)` is RRGGBBAA
    // (alpha LAST). These accessors deal only in the metadata form.

    public var colorAARRGGBB: String? {
        get { raw[Key.color] }
        set { raw[Key.color] = newValue.map(Self.canonicalHex) }
    }

    public var effectColorAARRGGBB: String? {
        get { raw[Key.effectColor] }
        set { raw[Key.effectColor] = newValue.map(Self.canonicalHex) }
    }

    /// Normalise to bare uppercase 8-digit AARRGGBB, matching what the settings
    /// sheet writes. Accepts the same lenient inputs the readers do: an
    /// optional leading `#`, surrounding whitespace, 6 or 8 digits, any case.
    /// A 6-digit value gains an opaque `FF` alpha.
    public static func canonicalHex(_ value: String) -> String {
        let clean = value
            .trimmingCharacters(in: CharacterSet(charactersIn: "# \n\t\r"))
            .uppercased()
        guard clean.allSatisfy(\.isHexDigit) else { return value }
        switch clean.count {
        case 8: return clean
        case 6: return "FF" + clean
        default: return value
        }
    }

    // MARK: Track bridging

    /// Lift the DCP appearance keys off a `Track`, preserving every value
    /// byte-for-byte. Keys this type does not own are ignored, not consumed.
    public static func extract(from track: Track) -> DCPSubtitleStyle {
        var style = DCPSubtitleStyle()
        for key in Key.all {
            if let value = track.metadata[key] { style.raw[key] = value }
        }
        return style
    }

    /// Project the keys back onto a `Track` immediately before it is handed to
    /// `DCPSMPTEFormat` / `DCPInterOpFormat`.
    ///
    /// Every stored key is written **verbatim**. Nothing is omitted "because it
    /// equals the default", because the exporters' absent-behaviour differs
    /// from — and is sometimes not even a constant function of — the defaults
    /// the UI shows. Keys absent from this style are also *removed* from the
    /// track, so a style that never had a value cannot inherit a stale one from
    /// whatever the track carried before.
    public func apply(to track: inout Track) {
        for key in Key.all {
            if let value = raw[key] {
                track.metadata[key] = value
            } else {
                track.metadata.removeValue(forKey: key)
            }
        }
    }

    /// A `Track` carrying exactly these keys and nothing else — for tests and
    /// for building an export-ready track from a `DCPSubtitleSource`.
    public func applied(to track: Track) -> Track {
        var copy = track
        apply(to: &copy)
        return copy
    }
}
