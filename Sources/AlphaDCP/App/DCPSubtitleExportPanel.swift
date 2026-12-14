import SwiftUI
import AppKit
import AlphaSubCore
import AlphaSubFormats
import AlphaDCPKit

// MARK: - DCP Subtitle Export Panel
//
// The per-export settings panel for subtitle DCP output, ported from AlphaSub's
// export dialog (`Sources/AlphaSub/App/UI/ExportFormatPicker.swift` — the font
// picker + filter, the DLP Layout block, the outline/thickness rows, the frame
// rate row). It is NOT the track-level `DCPSubtitleSettingsSheet`: this panel
// is shown when exporting, collects the settings for one export run, and hands
// them back through `onExport`.
//
// HOST WIRING — present it as a sheet and apply the result:
//
//     .sheet(isPresented: $showingSubtitleExport) {
//         DCPSubtitleExportPanel(
//             isSMPTE: true,                       // false for DLP InterOp
//             isBilingual: sourceIsBilingual,
//             primaryLanguageDisplay: "fr — French",
//             trackLanguageDisplay: "fr — French", // nil hides the row
//             initial: DCPSubtitleExportSettings(
//                 style: source.style,
//                 vPositionFromBottom: DCPExportVPosition.displayed(
//                     fromStored: trackDefaultTopOriginPercentage ?? 92)
//             ),
//             onExport: { settings in
//                 source.style = settings.applying(to: source.style)
//                 // route settings.frameRate / vAlign / hAlign / direction /
//                 // vPositionFromBottom / bilingualLanguageTag into the export
//             }
//         )
//     }
//
// TWO CONVENTIONS THE PANEL KEEPS APART:
//
//   * Positions are SHOWN the way the DCP XML reads them — `Vposition` percent
//     measured UP FROM THE BOTTOM with `Valign="bottom"` — which is also
//     AlphaSubCore's model convention (0 = bottom / 100 = top), so
//     `DCPExportVPosition` is a pass-through boundary, not a conversion. A cue
//     the XML calls 8 displays 8.
//
//   * Colours are AARRGGBB (alpha FIRST) in DCP metadata, while Core's
//     `TextColor(hex:)` is RRGGBBAA (alpha last). All conversion goes through
//     `DCPExportColor`, which mirrors `DCPColor` in
//     `Sources/AlphaSub/Formats/DCPPositioning.swift` — that enum is `internal`
//     to AlphaSubFormats and not importable from this target, so its algorithm
//     is reproduced verbatim over the same public `TextColor` primitives.

// MARK: - Settings value type

/// The choices the panel collects. Defaults are exactly the delivery defaults:
/// font size 40, normal weight, opaque white, V position 8 from the bottom,
/// line height 6, Valign bottom, Halign center, direction ltr.
public struct DCPSubtitleExportSettings: Equatable, Sendable {

    /// ST 428-7 `Valign`.
    public enum VAlign: String, CaseIterable, Sendable {
        case top, center, bottom
    }

    /// ST 428-7 `Halign`.
    public enum HAlign: String, CaseIterable, Sendable {
        case left, center, right
    }

    /// ST 428-7 `Direction`.
    public enum Direction: String, CaseIterable, Sendable {
        case ltr, rtl
    }

    public var fontName: String = "Arial"
    public var fontSize: Double = 40
    public var bold: Bool = false
    /// AARRGGBB. Default opaque white.
    public var colorAARRGGBB: String = "FFFFFFFF"
    /// ST 428-7 `Effect`. Three-valued, not a switch: the sheet this panel
    /// replaced offered a drop shadow as well, and losing it in a merge would
    /// be a silent capability regression.
    public enum Effect: String, CaseIterable, Sendable {
        case none, border, shadow
    }
    public var effect: Effect = .border
    /// AARRGGBB. Default opaque black.
    public var effectColorAARRGGBB: String = "FF000000"
    /// `EffectSize` — SMPTE only. 1.50 is the usual value for a cinema master.
    public var effectSize: Double = 1.5
    /// `AspectAdjust` — SMPTE only. Horizontal glyph scaling; 1.00 is none.
    public var aspectAdjust: Double = 1.0
    /// The `<LoadFont>` URN. Blank means "let the writer mint one", which is
    /// what every export did before this control existed.
    public var fontURN: String = ""
    /// Horizontal position as a left-origin percentage, 0 = left, 50 =
    /// centred, 100 = right — the same convention the settings sheet this
    /// panel replaced used, and the one `Track.defaultHorizontalPosition`
    /// stores.
    ///
    /// Deliberately NOT the XML's `Hposition`, which is an offset from the
    /// `Halign` anchor. `DCPHorizontal` owns that conversion; duplicating it
    /// here is how centred cues once ended up shoved to the screen edge.
    public var hPosition: Double = 50
    /// Percent measured UP FROM THE BOTTOM, exactly as the XML's `Vposition`
    /// reads with `Valign="bottom"` — Core's convention too.
    public var vPositionFromBottom: Double = 8
    public var lineHeight: Double = 6
    public var vAlign: VAlign = .bottom
    public var hAlign: HAlign = .center
    public var direction: Direction = .ltr
    public var frameRate: FrameRate = .fps24
    /// SMPTE ST 428-7 schema year: "2007" / "2010" / "2014" (recommended).
    public var smpteSchemaVersion: String = "2014"
    /// Bilingual tracks only: "mul" (multilingual, RFC 5646) or "primary".
    public var bilingualLanguageTag: String = "mul"

    public init() {}

    /// Seed from a track/source style. Absent keys fall back to the delivery
    /// defaults; present keys are shown with their stored values — an imported
    /// package's settings are never silently replaced by defaults.
    public init(style: DCPSubtitleStyle, vPositionFromBottom: Double = 8) {
        fontName = style.fontID ?? fontName
        if let size = style.sizePoints { fontSize = Double(size) }
        bold = style.isBold ?? bold
        colorAARRGGBB = style.colorAARRGGBB.map(DCPSubtitleStyle.canonicalHex) ?? colorAARRGGBB
        if let styleEffect = style.effect {
            switch styleEffect {
            case .border: effect = .border
            case .shadow: effect = .shadow
            case .none:   effect = .none
            }
        }
        effectColorAARRGGBB = style.effectColorAARRGGBB.map(DCPSubtitleStyle.canonicalHex) ?? effectColorAARRGGBB
        effectSize = style.effectSize ?? effectSize
        aspectAdjust = Double(style[DCPSubtitleStyle.Key.aspect] ?? "") ?? aspectAdjust
        fontURN = style.fontURN ?? fontURN
        lineHeight = style.lineHeight ?? lineHeight
        smpteSchemaVersion = style[DCPSubtitleStyle.Key.schemaVersion] ?? smpteSchemaVersion
        self.vPositionFromBottom = vPositionFromBottom
    }

    /// Merge into a style for the export, writing a key only when it was
    /// absent (a new track gets explicit defaults) or the user actually
    /// changed the value. An imported value the user did not touch keeps its
    /// exact stored string — "1.5" stays "1.5", never reformatted to "1.50" —
    /// because the exporters emit metadata verbatim and omitting/rewriting a
    /// key changes shipped packages (see `DCPSubtitleStyle`'s header and the
    /// MigrationByteIdentityTests gate).
    public func applying(to style: DCPSubtitleStyle) -> DCPSubtitleStyle {
        var s = style
        if s.fontID == nil || s.fontID != fontName {
            s.fontID = fontName
        }
        if s.sizePoints == nil || s.sizePoints != Int(fontSize.rounded()) {
            s.sizePoints = Int(fontSize.rounded())
        }
        if s.isBold == nil || s.isBold != bold {
            s.isBold = bold
        }
        let newEffect: DCPSubtitleStyle.Effect = {
            switch effect {
            case .border: return .border
            case .shadow: return .shadow
            case .none:   return .none
            }
        }()
        if s.effect == nil || s.effect != newEffect {
            s.effect = newEffect
        }
        // Colours compare as parsed RGB, so a case/spelling difference alone
        // ("fff2f2f2" vs "FFF2F2F2") is not treated as a user edit.
        if s.colorAARRGGBB == nil
            || DCPExportColor.textColor(fromAARRGGBB: s.colorAARRGGBB!) != DCPExportColor.textColor(fromAARRGGBB: colorAARRGGBB) {
            s.colorAARRGGBB = colorAARRGGBB
        }
        if s.effectColorAARRGGBB == nil
            || DCPExportColor.textColor(fromAARRGGBB: s.effectColorAARRGGBB!) != DCPExportColor.textColor(fromAARRGGBB: effectColorAARRGGBB) {
            s.effectColorAARRGGBB = effectColorAARRGGBB
        }
        if s.effectSize == nil || s.effectSize != effectSize {
            s.effectSize = effectSize
        }
        if s.lineHeight == nil || s.lineHeight != lineHeight {
            s.lineHeight = lineHeight
        }
        if s[DCPSubtitleStyle.Key.schemaVersion] == nil
            || s[DCPSubtitleStyle.Key.schemaVersion] != smpteSchemaVersion {
            s[DCPSubtitleStyle.Key.schemaVersion] = smpteSchemaVersion
        }
        // AspectAdjust is written in the same "%.2f" form the settings sheet
        // used, so a track configured before this merge re-exports byte for
        // byte rather than gaining a reformatted value.
        let aspectText = String(format: "%.2f", aspectAdjust)
        if s[DCPSubtitleStyle.Key.aspect] == nil
            || Double(s[DCPSubtitleStyle.Key.aspect] ?? "") != aspectAdjust {
            s[DCPSubtitleStyle.Key.aspect] = aspectText
        }
        // A blank URN means "let the writer mint one" — which is what it did
        // before this control existed. Writing an empty string instead would
        // put an unusable LoadFont reference in the XML.
        if !fontURN.trimmingCharacters(in: .whitespaces).isEmpty, s.fontURN != fontURN {
            s.fontURN = fontURN
        }
        return s
    }
}

// MARK: - From-bottom position conversion

/// Core's model and the DCP XML's bottom-anchored `Vposition` now share one
/// convention — percent UP FROM THE BOTTOM with `Valign="bottom"` — so the
/// panel's displayed value is the stored value. The pair of clamps stays as
/// the single boundary where out-of-range input is tamed.
///
/// The display direction delegates to `DCPVertical.attributes` — the same
/// public conversion the exporters use — so the number on screen is by
/// construction the number that lands in the XML.
public enum DCPExportVPosition {

    /// Stored (Core, percent from bottom) → displayed (DCP, percent from bottom).
    public static func displayed(fromStored pct: Double) -> Double {
        DCPVertical.attributes(vertical: .percentage(pct)).vposition
    }

    /// Displayed (DCP, percent from bottom) → stored (Core, percent from bottom).
    public static func stored(fromDisplayed vpos: Double) -> Double {
        min(100, max(0, vpos))
    }
}

// MARK: - Colour conversion (AARRGGBB ⇄ TextColor)

/// Verbatim port of `DCPColor` (`Sources/AlphaSub/Formats/DCPPositioning.swift`).
/// That enum is `internal` to AlphaSubFormats and this target imports the
/// module non-testable, so the algorithm is reproduced here over the same
/// public `TextColor` primitives. Keep the two in sync: DCP metadata is
/// AARRGGBB (alpha FIRST); `TextColor(hex:)` is RRGGBBAA (alpha last) and
/// passing one to the other rotates every channel.
public enum DCPExportColor {

    /// `AARRGGBB` or bare `RRGGBB` → `TextColor`. Alpha is discarded: DCP
    /// subtitle text is always opaque.
    public static func textColor(fromAARRGGBB hex: String) -> TextColor? {
        let clean = hex.trimmingCharacters(in: CharacterSet(charactersIn: "# \n\t\r"))
        guard !clean.isEmpty, clean.allSatisfy({ $0.isHexDigit }) else { return nil }
        switch clean.count {
        case 8: return TextColor(hex: String(clean.dropFirst(2)))
        case 6: return TextColor(hex: clean)
        default: return nil
        }
    }

    /// `TextColor` → opaque `FFRRGGBB`, uppercase, as DCP expects.
    public static func aarrggbb(from color: TextColor) -> String {
        String(format: "FF%02X%02X%02X", color.r, color.g, color.b)
    }

    /// `AARRGGBB` → SwiftUI `Color` for the picker. Falls back to white.
    static func swiftUIColor(fromAARRGGBB hex: String) -> Color {
        guard let tc = textColor(fromAARRGGBB: hex) else { return Color(red: 1, green: 1, blue: 1) }
        return Color(red: Double(tc.r) / 255, green: Double(tc.g) / 255, blue: Double(tc.b) / 255)
    }

    /// SwiftUI `Color` → opaque `AARRGGBB`.
    static func aarrggbb(from color: Color) -> String {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? NSColor.white
        let r = UInt8(clamping: Int((ns.redComponent * 255).rounded()))
        let g = UInt8(clamping: Int((ns.greenComponent * 255).rounded()))
        let b = UInt8(clamping: Int((ns.blueComponent * 255).rounded()))
        return aarrggbb(from: TextColor(r: r, g: g, b: b))
    }
}

// MARK: - The panel

public struct DCPSubtitleExportPanel: View {
    @Environment(\.dismiss) private var dismiss

    /// Whether the target is SMPTE ST 428-7 (vs DLP InterOp). Gates the
    /// SMPTE-only controls: EffectSize thickness and the schema picker.
    public let isSMPTE: Bool
    /// Bilingual tracks: a single DCP <Language> element can't hold two
    /// languages, so the panel offers "mul" or the primary language.
    public let isBilingual: Bool
    /// Display string for the primary language in the bilingual picker.
    public let primaryLanguageDisplay: String
    /// The language code + name that will be written to the DCP `<Language>`
    /// element, pre-rendered by the host. Nil hides the row.
    public let trackLanguageDisplay: String?
    /// Called with the collected settings when the user confirms.
    public let onExport: (DCPSubtitleExportSettings) -> Void
    /// What the confirming button says. It read "Export" everywhere, though
    /// confirming only keeps the settings — nothing is written until the
    /// package is exported.
    public let confirmLabel: LocalizedStringKey
    /// An optional line above the controls saying what they apply to.
    public let headline: String?

    @State private var settings: DCPSubtitleExportSettings
    @State private var fontSearch = ""

    public init(isSMPTE: Bool,
                isBilingual: Bool = false,
                primaryLanguageDisplay: String = "",
                trackLanguageDisplay: String? = nil,
                initial: DCPSubtitleExportSettings = DCPSubtitleExportSettings(),
                confirmLabel: LocalizedStringKey = "Apply",
                headline: String? = nil,
                onExport: @escaping (DCPSubtitleExportSettings) -> Void) {
        self.confirmLabel = confirmLabel
        self.headline = headline
        self.isSMPTE = isSMPTE
        self.isBilingual = isBilingual
        self.primaryLanguageDisplay = primaryLanguageDisplay
        self.trackLanguageDisplay = trackLanguageDisplay
        self.onExport = onExport
        _settings = State(initialValue: initial)
    }

    private var filteredFonts: [String] {
        let all = NSFontManager.shared.availableFontFamilies
        guard !fontSearch.isEmpty else { return all }
        return all.filter { $0.localizedCaseInsensitiveContains(fontSearch) }
    }

    public var body: some View {
        VStack(spacing: 0) {
            if let headline {
                Text(headline)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 6)
                Divider()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    fontSection
                    Divider().padding(.vertical, 2)
                    fontSizeSection
                    boldSection
                    colorSection
                    Divider().padding(.vertical, 2)
                    borderSection
                    Divider().padding(.vertical, 2)
                    frameRateSection
                    Divider().padding(.vertical, 2)
                    dcpSection
                }
            }

            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(confirmLabel) {
                    onExport(settings)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        // Tall enough for every control at once on a 13-inch screen: at 560 the
        // layout block was cut in half by the button bar, with nothing to say
        // there was more below.
        .frame(width: 520, height: 720)
    }

    // MARK: Font

    private var fontSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Font")
                .font(.caption)
                .foregroundStyle(.secondary)

            // A combo box so the selected/default font is always visible.
            // The font list is long, so keep an optional filter field that
            // narrows the menu without hiding the current selection.
            HStack(spacing: 6) {
                Picker("", selection: $settings.fontName) {
                    // Always include the current selection even if it's
                    // filtered out, so the Picker can display it.
                    if !filteredFonts.contains(settings.fontName) {
                        Text(settings.fontName).tag(settings.fontName)
                    }
                    ForEach(filteredFonts, id: \.self) { font in
                        Text(font).tag(font)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 240)

                TextField("Filter…", text: $fontSearch)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 90)
                Spacer()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var fontSizeSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Font Size")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 6) {
                Stepper(value: $settings.fontSize, in: 8...96, step: 1) {
                    Text("\(Int(settings.fontSize))pt")
                        .font(.system(.caption, design: .monospaced))
                        .frame(width: 40, alignment: .leading)
                }
                Spacer()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    private var boldSection: some View {
        HStack {
            Toggle("Bold", isOn: $settings.bold)
                .font(.caption)
            Spacer()
            Text("Track-level bold font weight")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    private var colorSection: some View {
        HStack(spacing: 6) {
            Text("Colour")
                .font(.caption)
                .foregroundStyle(.secondary)
            ColorPicker("", selection: fontColorBinding).labelsHidden()
                .frame(width: 44)
            Text(settings.colorAARRGGBB)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    /// The picker works in SwiftUI `Color`; the settings carry the DCP
    /// AARRGGBB string. Conversion goes through `DCPExportColor` only.
    private var fontColorBinding: Binding<Color> {
        Binding(get: { DCPExportColor.swiftUIColor(fromAARRGGBB: settings.colorAARRGGBB) },
                set: { settings.colorAARRGGBB = DCPExportColor.aarrggbb(from: $0) })
    }

    // MARK: Border / Outline

    /// ST 428-7 `Effect`. Three-valued rather than a switch: the settings
    /// sheet this panel absorbed offered a drop shadow too, and dropping it in
    /// the merge would have quietly removed a capability someone was using.
    private var borderSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Border / Outline")
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("", selection: $settings.effect) {
                Text("None").tag(DCPSubtitleExportSettings.Effect.none)
                Text("Outline").tag(DCPSubtitleExportSettings.Effect.border)
                Text("Shadow").tag(DCPSubtitleExportSettings.Effect.shadow)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 240)

            if isSMPTE && settings.effect != .none {
                Stepper(value: $settings.effectSize, in: 0.5...5, step: 0.5) {
                    HStack(spacing: 2) {
                        Text("Thickness")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        // Fixed '.'-separator display so a comma-locale
                        // doesn't show "1,5" here while the XML writes "1.50".
                        Text(String(format: "%.2f", settings.effectSize))
                            .font(.system(.caption, design: .monospaced))
                            .frame(width: 42)
                    }
                }
            }

            if isSMPTE {
                Stepper(value: $settings.aspectAdjust, in: 0.5...2.0, step: 0.01) {
                    HStack(spacing: 2) {
                        Text("Aspect")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(String(format: "%.2f", settings.aspectAdjust))
                            .font(.system(.caption, design: .monospaced))
                            .frame(width: 42)
                    }
                }
                .help(String(localized: "AspectAdjust scales the glyphs horizontally. 1.00 leaves the font as designed."))
            }

            Text(isSMPTE
                 ? "Writes Effect and EffectSize on the XML's <Font> element. 1.50 is the usual outline for a cinema master."
                 : "Writes Effect on the XML's <Font> element. InterOp has no thickness attribute — the projector picks it.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    // MARK: Frame rate

    private var frameRateSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Frame Rate")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 6) {
                Picker("", selection: $settings.frameRate) {
                    ForEach(FrameRate.allCases, id: \.self) { fr in
                        Text(fr.label).tag(fr)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 240)
                Spacer()
            }

            Text("Timecodes are conformed to this rate without changing when subtitles appear.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    // MARK: DCP section (DLP layout + alignment + SMPTE schema)

    private var dcpSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("DLP Layout")
                .font(.caption)
                .foregroundStyle(.secondary)

            // V pos reads FROM THE BOTTOM, exactly like the XML's Vposition
            // with Valign="bottom" — Core's convention too.
            HStack(spacing: 16) {
                NumberFieldStepper(label: "V pos",
                                   value: $settings.vPositionFromBottom,
                                   range: 0...100, step: 0.5)
                NumberFieldStepper(label: "Line h",
                                   value: $settings.lineHeight,
                                   range: 0...30, step: 0.5)
                // Left-origin percentage, like the track's own default —
                // NOT the XML's anchor-relative Hposition. The exporter
                // converts; doing it twice is how centred cues once ended up
                // at the screen edge.
                NumberFieldStepper(label: "H pos",
                                   value: $settings.hPosition,
                                   range: 0...100, step: 0.5)
                Spacer()
            }

            Text("V pos is the Vposition the XML will carry: percent up from the bottom with Valign=\u{201C}bottom\u{201D}.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)

            // ST 428-7 Valign / Halign / Direction.
            HStack(spacing: 12) {
                HStack(spacing: 4) {
                    Text("V align").fixedSize()
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("", selection: $settings.vAlign) {
                        Text("Top").tag(DCPSubtitleExportSettings.VAlign.top)
                        Text("Center").tag(DCPSubtitleExportSettings.VAlign.center)
                        Text("Bottom").tag(DCPSubtitleExportSettings.VAlign.bottom)
                    }
                    .labelsHidden()
                    .frame(width: 100)
                }
                HStack(spacing: 4) {
                    Text("H align").fixedSize()
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("", selection: $settings.hAlign) {
                        Text("Left").tag(DCPSubtitleExportSettings.HAlign.left)
                        Text("Center").tag(DCPSubtitleExportSettings.HAlign.center)
                        Text("Right").tag(DCPSubtitleExportSettings.HAlign.right)
                    }
                    .labelsHidden()
                    .frame(width: 100)
                }
                HStack(spacing: 4) {
                    Text("Direction").fixedSize()
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("", selection: $settings.direction) {
                        Text("ltr").tag(DCPSubtitleExportSettings.Direction.ltr)
                        Text("rtl").tag(DCPSubtitleExportSettings.Direction.rtl)
                    }
                    .labelsHidden()
                    .frame(width: 76)
                }
                Spacer()
            }

            // Bilingual tracks: a single DCP <Language> element can't hold two
            // languages, so offer "mul" (multilingual) or the primary language.
            if isBilingual {
                HStack(spacing: 6) {
                    Text("Bilingual language")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("", selection: $settings.bilingualLanguageTag) {
                        Text("mul (Multiple languages)").tag("mul")
                        Text("Primary (\(primaryLanguageDisplay))").tag("primary")
                    }
                    .labelsHidden()
                    .frame(width: 220)
                    Spacer()
                }
                Text("A single DCP <Language> tag can't carry two languages. \u{201C}mul\u{201D} marks the file as multilingual (RFC 5646). List both languages in the DCP name and CPL in your mastering tool.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if isSMPTE {
                HStack(spacing: 6) {
                    Text("Font URN")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("", text: $settings.fontURN, prompt: Text(verbatim: "urn:uuid:…"))
                        .font(.system(.caption, design: .monospaced))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 300)
                    Spacer()
                }
                Text("Leave blank to let the exporter mint one. Set it only to match a LoadFont reference an existing package already uses.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if isSMPTE {
                HStack(spacing: 6) {
                    Text("SMPTE schema")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("", selection: $settings.smpteSchemaVersion) {
                        Text("2007").tag("2007")
                        Text("2010").tag("2010")
                        Text("2014 (recommended)").tag("2014")
                    }
                    .labelsHidden()
                    .frame(width: 200)
                    Spacer()
                }
            }

            // The language written into the DCP <Language> element.
            if let langDisplay = trackLanguageDisplay, !langDisplay.isEmpty {
                HStack(spacing: 4) {
                    Text("Language")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(langDisplay)
                        .font(.caption)
                    Spacer()
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }
}

// MARK: - Typeable number field

/// A typeable number field with the stepper beside it. Whole numbers display
/// without decimals ("8", not "8,0"); a genuine fraction ("7.5") keeps it.
/// The text commits on Return or focus loss and is clamped to `range`.
private struct NumberFieldStepper: View {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double

    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 4) {
            Text(LocalizedStringKey(label))
                .fixedSize()
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("", text: $text)
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .font(.system(.caption, design: .monospaced))
                .frame(width: 44)
                .focused($focused)
                .onSubmit(commit)
                .onChange(of: focused) { _, isFocused in
                    if !isFocused { commit() }
                }
            Stepper("", value: $value, in: range, step: step)
                .labelsHidden()
        }
        .onAppear { text = Self.format(value) }
        .onChange(of: value) { _, newValue in
            // Follow stepper moves, but don't clobber the field mid-typing.
            if !focused { text = Self.format(newValue) }
        }
    }

    private func commit() {
        // Accept a comma decimal separator so a comma-locale keyboard can
        // type "7,5" and still get 7.5.
        if let parsed = Double(text.replacingOccurrences(of: ",", with: ".")) {
            value = min(range.upperBound, max(range.lowerBound, parsed))
        }
        text = Self.format(value)
    }

    /// "8" not "8.0"; "7.5" keeps its fraction. Fixed '.' separator so a
    /// comma-locale doesn't show "7,5" while the XML writes "7.5".
    static func format(_ v: Double) -> String {
        v == v.rounded() ? String(Int(v)) : String(v)
    }
}
