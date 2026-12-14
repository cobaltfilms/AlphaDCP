import SwiftUI
import AppKit
import AlphaSubUI

// The console look, ported from AlphaSUB's console theme
// (UI/Console/ConsoleTheme.swift), where it was first applied to a real app.
// Copied rather than shared: the two apps keep their own accent and
// may drift in details, and AlphaDCP depends on AlphaShared alone. Only the
// tokens and the surface modifiers: the prototype's extra panels are not part
// of AlphaDCP.
//

// Neutral greys with no tint; colour only for meaning, plus one accent per
// app. Every token exists three ways so no caller has to convert:
//
//     Theme.panel            SwiftUI Color
//     Theme.NS.panel         NSColor   (AppKit drawing, CALayer via .cgColor)
//     Theme.Tokens.panel     ThemeColor (the sRGB value itself: mix, fade, hex)
//
// The accent is NOT a token: it differs per app and travels through the
// environment (`@Environment(\.consoleAccent)`), see `ConsoleAccent` below.
//
// Fonts: Theme.ui(), Theme.label(), Theme.mono(), Theme.masterTimecode(), and
// the same under Theme.NSFonts for drawn text. Sizes: Theme.Metrics.

// MARK: - Colour value

/// One sRGB colour, the source of truth behind each token: the console's
/// dark value, plus, for the chrome that follows the light appearance, a
/// light one (`.light(0xF0F0F0)`). With a light value, `color`, `nsColor`
/// and `cgColor` follow the appearance of whatever draws them (the window,
/// or a view forced dark: the timeline and the player stay dark in light
/// mode, as the picture and the waveforms are judged on dark).
public struct ThemeColor: Hashable, Sendable {
    public let red: Double
    public let green: Double
    public let blue: Double
    public let alpha: Double
    /// The value under a light appearance, or nil to keep the dark one.
    public let lightValue: Components?

    public struct Components: Hashable, Sendable {
        public let red: Double
        public let green: Double
        public let blue: Double
        public let alpha: Double
    }

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.init(red: red, green: green, blue: blue, alpha: alpha, light: nil)
    }

    private init(red: Double, green: Double, blue: Double, alpha: Double, light: Components?) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
        self.lightValue = light
    }

    /// This colour, with `hex` under a light appearance.
    public func light(_ hex: UInt32, alpha: Double = 1) -> ThemeColor {
        let value = ThemeColor(hex: hex, alpha: alpha)
        return ThemeColor(red: red, green: green, blue: blue, alpha: self.alpha,
                          light: Components(red: value.red, green: value.green, blue: value.blue, alpha: alpha))
    }

    /// The dark value alone.
    public var darkOnly: ThemeColor { ThemeColor(red: red, green: green, blue: blue, alpha: alpha) }

    /// The light value alone (the dark one when there is none).
    public var lightOnly: ThemeColor {
        guard let l = lightValue else { return darkOnly }
        return ThemeColor(red: l.red, green: l.green, blue: l.blue, alpha: l.alpha)
    }

    /// `ThemeColor(hex: 0x1A1A1A)`.
    public init(hex: UInt32, alpha: Double = 1) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  alpha: alpha)
    }

    public var color: Color {
        guard lightValue != nil else { return Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha) }
        return Color(nsColor: nsColor)
    }

    public var nsColor: NSColor {
        let dark = NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
        guard let l = lightValue else { return dark }
        let light = NSColor(srgbRed: l.red, green: l.green, blue: l.blue, alpha: l.alpha)
        return NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .aqua ? light : dark
        }
    }

    /// Resolved for the appearance drawing now (a view's, inside `draw`).
    public var cgColor: CGColor { nsColor.cgColor }

    /// The same colour at another opacity (both values).
    public func opacity(_ alpha: Double) -> ThemeColor {
        ThemeColor(red: red, green: green, blue: blue, alpha: alpha,
                   light: lightValue.map { Components(red: $0.red, green: $0.green, blue: $0.blue, alpha: alpha) })
    }

    /// CSS `color-mix(in srgb, self amount, other)`: `amount` of this colour
    /// over `other`. The mock builds its tinted fills this way
    /// (for example the selected row: 13 % accent over the panel).
    public func mixed(_ amount: Double, over other: ThemeColor) -> ThemeColor {
        let t = min(max(amount, 0), 1)
        func mix(_ a: ThemeColor, _ b: ThemeColor) -> Components {
            Components(red: a.red * t + b.red * (1 - t), green: a.green * t + b.green * (1 - t),
                       blue: a.blue * t + b.blue * (1 - t), alpha: a.alpha * t + b.alpha * (1 - t))
        }
        let dark = mix(darkOnly, other.darkOnly)
        let light = (lightValue != nil || other.lightValue != nil) ? mix(lightOnly, other.lightOnly) : nil
        return ThemeColor(red: dark.red, green: dark.green, blue: dark.blue, alpha: dark.alpha, light: light)
    }

    /// "#RRGGBB", ignoring alpha. For tests and debugging.
    public var hexString: String {
        func byte(_ v: Double) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(red), byte(green), byte(blue))
    }
}

// MARK: - Theme

public enum Theme {

    // MARK: Tokens (source of truth)

    public enum Tokens {
        // Surfaces
        /// Viewer background.
        public static let well = ThemeColor(hex: 0x080808)
        /// Window, gaps.
        public static let base = ThemeColor(hex: 0x131313).light(0xDCDCDC)
        /// Panels.
        public static let panel = ThemeColor(hex: 0x1A1A1A).light(0xEDEDED)
        /// Panel and lane headers.
        public static let header = ThemeColor(hex: 0x212121).light(0xE3E3E3)
        /// Buttons, fields.
        public static let control = ThemeColor(hex: 0x2A2A2A).light(0xFAFAFA)
        /// 1 px separators between panels.
        public static let hairline = ThemeColor(hex: 0x0A0A0A).light(0xBDBDBD)

        // Text
        public static let text1 = ThemeColor(hex: 0xE8E8E8).light(0x1C1C1C)
        public static let text2 = ThemeColor(hex: 0xA2A2A2).light(0x4D4D4D)
        public static let text3 = ThemeColor(hex: 0x6E6E6E).light(0x7A7A7A)

        // Accents (use `ConsoleAccent` through the environment in views)
        public static let accentSub = ThemeColor(hex: 0xF6C150).light(0xC48A12)
        public static let accentSubInk = ThemeColor(hex: 0x201603)
        /// AlphaDCP's cyan; darker under a light appearance, where #56C7D6 on
    /// the light panels is too pale to read as an underline or a tint.
    public static let accentDcp = ThemeColor(hex: 0x56C7D6).light(0x127784)
        public static let accentDcpInk = ThemeColor(hex: 0x07191C)

        // Lanes
        public static let picture = ThemeColor(hex: 0x6BB859)
        public static let sound = ThemeColor(hex: 0x4A9EEB)
        public static let subtitle = ThemeColor(hex: 0xF0943D)
        public static let marker = ThemeColor(hex: 0xB582ED)

        // Verdicts
        public static let ok = ThemeColor(hex: 0x3BD671).light(0x16884A)
        public static let warning = ThemeColor(hex: 0xFFB224).light(0xB86E00)
        public static let error = ThemeColor(hex: 0xFF5247).light(0xD3261B)

        public static let playhead = ThemeColor(hex: 0xFF5148)

        // AlphaSUB audio lane: waveform on a vertical gradient.
        public static let waveform = ThemeColor(hex: 0x38BFF2)
        public static let waveformBackgroundTop = ThemeColor(hex: 0x17181D)
        public static let waveformBackgroundBottom = ThemeColor(hex: 0x0E0E12)

        // Chrome details taken from the approved mock's CSS (k.css). They are
        // shades between the tokens above, kept here so nobody eyeballs them.
        /// Top bar gradient, top to bottom (`.k-top`).
        public static let topBarTop = ThemeColor(hex: 0x252525).light(0xEAEAEA)
        public static let topBarBottom = ThemeColor(hex: 0x1D1D1D).light(0xDEDEDE)
        /// Status bar (`.k-stat`).
        public static let statusBar = ThemeColor(hex: 0x171717).light(0xE4E4E4)
        /// Chip background (`.k-chip`).
        public static let chip = ThemeColor(hex: 0x2C2C2C).light(0xD6D6D6)
        /// Lane header column (`.k-lh`) and lane track (`.k-lt`).
        public static let laneHeader = ThemeColor(hex: 0x1E1E1E)
        public static let laneTrack = ThemeColor(hex: 0x171717)
        /// Ruler background (`.k-rul`).
        public static let ruler = ThemeColor(hex: 0x161616)
        /// Recessed boxes: master timecode, timecode fields (`.k-tc`, `.bx`).
        public static let recess = ThemeColor(hex: 0x0B0B0B).light(0xFFFFFF)
        public static let recessBorder = ThemeColor(hex: 0x2B2B2B).light(0xB8B8B8)
        /// Thin outline around raised controls (`0 0 0 1px #111`).
        public static let controlOutline = ThemeColor(hex: 0x111111).light(0xA8A8A8)
        /// Divider inside a panel, lighter than a hairline (`#2E2E2E`).
        public static let divider = ThemeColor(hex: 0x2E2E2E).light(0xD0D0D0)
        /// 1 px top highlight inside headers and controls (`--hl`).
        public static let highlight = ThemeColor(red: 1, green: 1, blue: 1, alpha: 0.045).light(0xFFFFFF, alpha: 0.7)
    }

    // MARK: SwiftUI colours

    public static let well = Tokens.well.color
    public static let base = Tokens.base.color
    public static let panel = Tokens.panel.color
    public static let header = Tokens.header.color
    public static let control = Tokens.control.color
    public static let hairline = Tokens.hairline.color

    public static let text1 = Tokens.text1.color
    public static let text2 = Tokens.text2.color
    public static let text3 = Tokens.text3.color

    public static let accentSub = Tokens.accentSub.color
    public static let accentSubInk = Tokens.accentSubInk.color
    public static let accentDcp = Tokens.accentDcp.color
    public static let accentDcpInk = Tokens.accentDcpInk.color

    public static let picture = Tokens.picture.color
    public static let sound = Tokens.sound.color
    public static let subtitle = Tokens.subtitle.color
    public static let marker = Tokens.marker.color

    public static let ok = Tokens.ok.color
    public static let warning = Tokens.warning.color
    public static let error = Tokens.error.color

    public static let playhead = Tokens.playhead.color

    public static let waveform = Tokens.waveform.color
    public static let waveformBackgroundTop = Tokens.waveformBackgroundTop.color
    public static let waveformBackgroundBottom = Tokens.waveformBackgroundBottom.color
    /// The audio lane background, top to bottom.
    public static let waveformBackground = LinearGradient(
        colors: [waveformBackgroundTop, waveformBackgroundBottom], startPoint: .top, endPoint: .bottom)

    public static let topBarTop = Tokens.topBarTop.color
    public static let topBarBottom = Tokens.topBarBottom.color
    /// The top bar background, top to bottom.
    public static let topBarBackground = LinearGradient(
        colors: [topBarTop, topBarBottom], startPoint: .top, endPoint: .bottom)
    public static let statusBar = Tokens.statusBar.color
    public static let chip = Tokens.chip.color
    public static let laneHeader = Tokens.laneHeader.color
    public static let laneTrack = Tokens.laneTrack.color
    public static let ruler = Tokens.ruler.color
    public static let recess = Tokens.recess.color
    public static let recessBorder = Tokens.recessBorder.color
    public static let controlOutline = Tokens.controlOutline.color
    public static let divider = Tokens.divider.color
    public static let highlight = Tokens.highlight.color

    /// Reel identity: the shared `ReelPalette` ramp from AlphaSubUI, so reel 3
    /// is the same colour here as in AlphaSUB. Index from 0.
    public static func reel(_ index: Int) -> Color { reelToken(index).color }

    /// The reel colour as a value (the ramp's dark-surface components, verbatim).
    public static func reelToken(_ index: Int) -> ThemeColor {
        let c = ReelPalette.components(index)
        return ThemeColor(red: c.r, green: c.g, blue: c.b)
    }

    // MARK: AppKit colours

    public enum NS {
        public static let well = Tokens.well.nsColor
        public static let base = Tokens.base.nsColor
        public static let panel = Tokens.panel.nsColor
        public static let header = Tokens.header.nsColor
        public static let control = Tokens.control.nsColor
        public static let hairline = Tokens.hairline.nsColor

        public static let text1 = Tokens.text1.nsColor
        public static let text2 = Tokens.text2.nsColor
        public static let text3 = Tokens.text3.nsColor

        public static let accentSub = Tokens.accentSub.nsColor
        public static let accentSubInk = Tokens.accentSubInk.nsColor
        public static let accentDcp = Tokens.accentDcp.nsColor
        public static let accentDcpInk = Tokens.accentDcpInk.nsColor

        public static let picture = Tokens.picture.nsColor
        public static let sound = Tokens.sound.nsColor
        public static let subtitle = Tokens.subtitle.nsColor
        public static let marker = Tokens.marker.nsColor

        public static let ok = Tokens.ok.nsColor
        public static let warning = Tokens.warning.nsColor
        public static let error = Tokens.error.nsColor

        public static let playhead = Tokens.playhead.nsColor

        public static let waveform = Tokens.waveform.nsColor
        public static let waveformBackgroundTop = Tokens.waveformBackgroundTop.nsColor
        public static let waveformBackgroundBottom = Tokens.waveformBackgroundBottom.nsColor

        public static let topBarTop = Tokens.topBarTop.nsColor
        public static let topBarBottom = Tokens.topBarBottom.nsColor
        public static let statusBar = Tokens.statusBar.nsColor
        public static let chip = Tokens.chip.nsColor
        public static let laneHeader = Tokens.laneHeader.nsColor
        public static let laneTrack = Tokens.laneTrack.nsColor
        public static let ruler = Tokens.ruler.nsColor
        public static let recess = Tokens.recess.nsColor
        public static let recessBorder = Tokens.recessBorder.nsColor
        public static let controlOutline = Tokens.controlOutline.nsColor
        public static let divider = Tokens.divider.nsColor
        public static let highlight = Tokens.highlight.nsColor

        /// Reel identity, from the shared `ReelPalette` ramp. Index from 0.
        public static func reel(_ index: Int) -> NSColor { Theme.reelToken(index).nsColor }
    }

    // MARK: Type
    //
    // System font throughout. Nothing under 9 pt, drawn text included: every
    // helper clamps, so a size copied from the mock's CSS (which goes down to
    // 8 px) cannot slip through.

    /// The smallest size any text may have.
    public static let minimumFontSize: CGFloat = 9

    /// UI text. 12 pt regular by default.
    public static func ui(_ size: CGFloat = 12, weight: Font.Weight = .regular) -> Font {
        .system(size: max(size, minimumFontSize), weight: weight)
    }

    /// Labels: 10 pt semibold. Pair with `.consoleLabel()` (or `ConsoleLabel`),
    /// which adds the uppercase, the tracking and the text-3 colour.
    public static func label(_ size: CGFloat = 10) -> Font {
        .system(size: max(size, minimumFontSize), weight: .semibold)
    }

    /// Tracking for labels: about 0.09 em.
    public static func labelTracking(_ size: CGFloat = 10) -> CGFloat {
        max(size, minimumFontSize) * 0.09
    }

    /// Data: monospaced system font with tabular digits. 10.5 to 11.5 pt.
    public static func mono(_ size: CGFloat = 10.5, weight: Font.Weight = .regular) -> Font {
        .system(size: max(size, minimumFontSize), weight: weight, design: .monospaced).monospacedDigit()
    }

    /// Master timecode: 21 pt monospaced medium. Sits in a recessed box.
    public static func masterTimecode() -> Font {
        .system(size: 21, weight: .medium, design: .monospaced).monospacedDigit()
    }

    /// The same fonts for AppKit drawing (`NSAttributedString`, Core Text).
    public enum NSFonts {
        public static func ui(_ size: CGFloat = 12, weight: NSFont.Weight = .regular) -> NSFont {
            .systemFont(ofSize: max(size, Theme.minimumFontSize), weight: weight)
        }

        /// Add `.kern: Theme.labelTracking()` and uppercase the string yourself.
        public static func label(_ size: CGFloat = 10) -> NSFont {
            .systemFont(ofSize: max(size, Theme.minimumFontSize), weight: .semibold)
        }

        public static func mono(_ size: CGFloat = 10.5, weight: NSFont.Weight = .regular) -> NSFont {
            .monospacedSystemFont(ofSize: max(size, Theme.minimumFontSize), weight: weight)
        }

        public static func masterTimecode() -> NSFont {
            .monospacedSystemFont(ofSize: 21, weight: .medium)
        }

        /// Attributes for a drawn uppercase label (font, tracking, colour).
        public static func labelAttributes(_ size: CGFloat = 10,
                                           color: NSColor = Theme.NS.text3) -> [NSAttributedString.Key: Any] {
            [.font: label(size), .kern: Theme.labelTracking(size), .foregroundColor: color]
        }
    }

    // MARK: Metrics

    /// Layout constants. `Theme.hairline` is the separator's COLOUR;
    /// `Theme.Metrics.hairline` is its thickness.
    public enum Metrics {
        /// The custom top bar under the hidden title bar.
        public static let topBarHeight: CGFloat = 44
        /// Panel headers and the timeline toolbar.
        public static let panelHeaderHeight: CGFloat = 28
        public static let statusBarHeight: CGFloat = 22
        /// Separators between panels. Panels butt against each other: no
        /// gaps, no rounded cards, no shadows.
        public static let hairline: CGFloat = 1
        /// The accent underline of the active tab.
        public static let tabUnderline: CGFloat = 2
        /// Controls have 3 to 5 pt radii.
        public static let controlRadius: CGFloat = 4
        /// Horizontal padding inside panel headers and the status bar.
        public static let barPadding: CGFloat = 12
        /// Horizontal padding of the top bar.
        public static let topBarPadding: CGFloat = 14
        /// Width the top bar keeps free at its leading edge for the window's
        /// traffic lights (close, minimise, zoom), padding included. With the
        /// top bar's 12 pt spacing the title starts 86 pt in (the mock: 84; the
        /// real buttons end at 74, 2 pt further than the mock's dots).
        public static let trafficLightInset: CGFloat = 74
        /// Where the traffic lights start, from the window's leading edge.
        public static let trafficLightLeading: CGFloat = 14
    }
}

// MARK: - Accent

/// The one accent of an app: selection, active tab, primary button.
/// `ink` is the text colour to use ON the accent.
public struct ConsoleAccent: Hashable, Sendable {
    public let token: ThemeColor
    public let inkToken: ThemeColor

    public init(color: ThemeColor, ink: ThemeColor) {
        self.token = color
        self.inkToken = ink
    }

    public var color: Color { token.color }
    public var ink: Color { inkToken.color }
    public var nsColor: NSColor { token.nsColor }
    public var nsInk: NSColor { inkToken.nsColor }

    /// The accent mixed over a surface, as the mock does with `color-mix`:
    /// `accent.tint(0.13, over: Theme.Tokens.panel)` is a selected row.
    public func tint(_ amount: Double, over surface: ThemeColor) -> ThemeColor {
        token.mixed(amount, over: surface)
    }

    /// AlphaSUB: #F6C150, ink #201603.
    public static let sub = ConsoleAccent(color: Theme.Tokens.accentSub, ink: Theme.Tokens.accentSubInk)
    /// AlphaDCP: #56C7D6, ink #07191C.
    public static let dcp = ConsoleAccent(color: Theme.Tokens.accentDcp, ink: Theme.Tokens.accentDcpInk)
}

private struct ConsoleAccentKey: EnvironmentKey {
    static let defaultValue = ConsoleAccent.dcp
}

public extension EnvironmentValues {
    /// The running app's accent. Set once at the root with `.consoleAccent(_:)`.
    var consoleAccent: ConsoleAccent {
        get { self[ConsoleAccentKey.self] }
        set { self[ConsoleAccentKey.self] = newValue }
    }
}

public extension View {
    /// Sets the accent for everything below, and SwiftUI's own tint with it.
    func consoleAccent(_ accent: ConsoleAccent) -> some View {
        environment(\.consoleAccent, accent).tint(accent.color)
    }

    /// Label style: 10 pt semibold, uppercase, tracking 0.09 em, text-3.
    func consoleLabel(_ size: CGFloat = 10, color: Color = Theme.text3) -> some View {
        font(Theme.label(size))
            .tracking(Theme.labelTracking(size))
            .textCase(.uppercase)
            .foregroundStyle(color)
    }
}

/// An uppercase label in the console style.
public struct ConsoleLabel: View {
    private let text: String
    private let size: CGFloat
    private let color: Color

    public init(_ text: String, size: CGFloat = 10, color: Color = Theme.text3) {
        self.text = text
        self.size = size
        self.color = color
    }

    public var body: some View {
        // verbatim: a console label shows data (a timecode, an identifier),
        // and a data string must never be looked up as a localisation key.
        Text(verbatim: text)
            .consoleLabel(size, color: color)
            .lineLimit(1)
            .fixedSize()
    }
}


// Shades the controls and instruments need beyond the surface tokens. Every
// value comes from the console design's style sheet (not distributed); the
// selector it comes from is named beside it.

public extension Theme.Tokens {
    // Raised controls (`.k-btn`, `.k-tb span`): a two-stop vertical gradient.
    static let buttonTop = ThemeColor(hex: 0x333333).light(0xFDFDFD)
    static let buttonBottom = ThemeColor(hex: 0x2A2A2A).light(0xEDEDED)
    /// The same control while pressed.
    static let buttonPressedTop = ThemeColor(hex: 0x282828).light(0xE2E2E2)
    static let buttonPressedBottom = ThemeColor(hex: 0x222222).light(0xD8D8D8)
    /// Divider between two segments of one control (`.k-seg span`).
    static let segmentDivider = ThemeColor(hex: 0x1A1A1A).light(0xC4C4C4)

    // Recessed wells.
    /// The QC matrix (`.k-qc`).
    static let matrixWell = ThemeColor(hex: 0x141414).light(0xF7F7F7)
    /// Entry fields: timecode boxes, the text editor (`.k-fld .bx`, `.k-txt`).
    static let fieldWell = ThemeColor(hex: 0x0E0E0E).light(0xFFFFFF)
    /// The content title box (`.k-ttl`).
    static let titleWell = ThemeColor(hex: 0x101010).light(0xF7F7F7)
    static let titleWellBorder = ThemeColor(hex: 0x2A2A2A).light(0xC4C4C4)
    /// Text typed into a field (`.k-txt`).
    static let fieldText = ThemeColor(hex: 0xF2F2F2).light(0x1A1A1A)
    /// Master timecode digits and separators (`.k-tc`, `.k-tc s`).
    static let timecodeDigits = ThemeColor(hex: 0xF4F4F4).light(0x141414)
    static let timecodeSeparators = ThemeColor(hex: 0x666666).light(0x9A9A9A)
    /// Nudge buttons inside a field (`.k-nd i`).
    static let nudge = ThemeColor(hex: 0x262626).light(0xE6E6E6)
    static let nudgeHover = ThemeColor(hex: 0x383838).light(0xD6D6D6)

    // Inspector.
    /// ISDCF grid cell (`.k-isd div`).
    static let gridCell = ThemeColor(hex: 0x202020).light(0xE6E6E6)
    /// Underline of a field row (`.k-f`).
    static let fieldRule = ThemeColor(hex: 0x242424).light(0xD8D8D8)
    /// Outline of the small source tag (`.k-f .src`).
    static let tagOutline = ThemeColor(hex: 0x333333).light(0xC0C0C0)
    /// Ink on a reel badge (`.k-ri`).
    static let reelInk = ThemeColor(hex: 0x0A1414)
    /// Track of a small bar: CPS, line counter (`.k-cps u`, `.k-lc u`).
    static let barTrack = ThemeColor(hex: 0x2C2C2C).light(0xD6D6D6)
    static let barFill = ThemeColor(hex: 0x7A7A7A).light(0x8A8A8A)
    static let barLimitMark = ThemeColor(hex: 0x888888).light(0x6A6A6A)

    // Meters (`.k-met`).
    static let meterWell = ThemeColor(hex: 0x0C0C0C)
    static let meterWellBorder = ThemeColor(hex: 0x1C1C1C)
    static let meterBar = ThemeColor(hex: 0x151515)
    static let meterGreen = ThemeColor(hex: 0x27B64F)
    static let meterYellow = ThemeColor(hex: 0xE3C02A)
    static let meterRed = ThemeColor(hex: 0xFF5247)
    static let meterPeakHold = ThemeColor(hex: 0xF2F2F2)

    // Scopes (`.k-sc`).
    static let scopeWell = ThemeColor(hex: 0x050505)
    static let scopeBorder = ThemeColor(hex: 0x232323)
    static let scopeLabel = ThemeColor(hex: 0x666666)
    static let scopeRing = ThemeColor(hex: 0x3A3A3A)
    static let scopeAxis = ThemeColor(hex: 0x262626)
    static let scopeTarget = ThemeColor(hex: 0x777777)
    static let scopeSkinTone = ThemeColor(hex: 0x8A6A4A)

    // Reading-speed gauge (`.k-ga .sc`).
    static let gaugeGreen = ThemeColor(hex: 0x1F4D2E)
    static let gaugeAmber = ThemeColor(hex: 0x5E4A12)
    static let gaugeRed = ThemeColor(hex: 0x5E1F1B)

    // Timeline (`.k-rul`, `.k-cue`, `.k-clip`, `.k-shot`).
    static let rulerMinorTick = ThemeColor(hex: 0x3A3A3A)
    static let rulerMajorTick = ThemeColor(hex: 0x4A4A4A)
    static let cueFill = ThemeColor(hex: 0x17454B)
    static let cueBorder = ThemeColor(hex: 0x2C7E88)
    static let cueText = ThemeColor(hex: 0xCFEFF3)
    static let cueReferenceFill = ThemeColor(hex: 0x232323)
    static let cueReferenceBorder = ThemeColor(hex: 0x343434)
    static let cueReferenceText = ThemeColor(hex: 0x8C8C8C)
    static let shotChange = ThemeColor(hex: 0xFF941A)
    /// Sound clip body and its waveform: a neutral well (not a tinted tile)
    /// and the sound colour, as a professional editor draws audio.
    static let soundClipFill = ThemeColor(hex: 0x151515)
    static let soundClipWaveform = ThemeColor(hex: 0x4A9EEB)
    /// The AlphaSUB audio lane's background: flat and neutral.
    static let waveformLane = ThemeColor(hex: 0x161616)
    /// Ink on a picture clip's label tag.
    static let pictureInk = ThemeColor(hex: 0x0C1A08)
}

// MARK: - Shared surface pieces

/// The 1 pt highlight along the top inside edge of a raised control
/// (CSS `inset 0 1px 0 rgba(255,255,255,x)`): it follows the rounded corners.
struct InsetTopHighlight: View {
    let cornerRadius: CGFloat
    let opacity: Double

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius)
            .fill(Color.white.opacity(opacity))
            .mask {
                ZStack {
                    Rectangle()
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .offset(y: 1)
                        .blendMode(.destinationOut)
                }
                .compositingGroup()
            }
            .allowsHitTesting(false)
    }
}

/// The soft shadow inside the top of a recessed well
/// (CSS `inset 0 2px 4px rgba(0,0,0,.7)`).
struct InsetTopShadow: View {
    let cornerRadius: CGFloat
    var depth: CGFloat = 5
    var opacity: Double = 0.6

    var body: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [Color.black.opacity(opacity), Color.black.opacity(0)],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: depth)
            Spacer(minLength: 0)
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .allowsHitTesting(false)
    }
}

public extension View {
    /// A raised control surface: fill, 1 pt top highlight, and the 1 pt dark
    /// outline the mock draws around every button (`0 0 0 1px #111`). The
    /// outline sits OUTSIDE the view's frame and takes no layout space.
    func consoleRaised<Fill: ShapeStyle>(_ fill: Fill,
                                         cornerRadius: CGFloat = 5,
                                         highlight: Double = 0.07) -> some View {
        background {
            ZStack {
                RoundedRectangle(cornerRadius: cornerRadius + 1)
                    .fill(Theme.controlOutline)
                    .padding(-1)
                RoundedRectangle(cornerRadius: cornerRadius).fill(fill)
                InsetTopHighlight(cornerRadius: cornerRadius, opacity: highlight)
            }
        }
    }

    /// A recessed well: dark fill, 1 pt border, soft inner shadow at the top.
    /// Timecode boxes, entry fields, the QC matrix and the title box use it.
    func consoleRecessed(fill: Color = Theme.recess,
                         border: Color = Theme.recessBorder,
                         cornerRadius: CGFloat = 4,
                         shadow: Double = 0.6) -> some View {
        background {
            ZStack {
                RoundedRectangle(cornerRadius: cornerRadius).fill(fill)
                InsetTopShadow(cornerRadius: cornerRadius, opacity: shadow)
                RoundedRectangle(cornerRadius: cornerRadius).strokeBorder(border, lineWidth: 1)
            }
        }
    }
}
