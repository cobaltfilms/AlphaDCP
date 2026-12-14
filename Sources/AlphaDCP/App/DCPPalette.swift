import SwiftUI
import AlphaSubUI

// MARK: - AlphaDCP's colour language
//
// One place that decides what colour means, so the window reads as a system
// rather than a set of independently-tinted controls.
//
// The rule: colour carries *meaning*, never decoration. A DCP operator is
// looking for two things — what is in the package, and whether it will pass —
// so hue encodes asset kind, and saturation encodes state. Everything inert
// stays grey, which is what makes the coloured things findable at a glance.
//
// Each track kind keeps the same hue everywhere it appears (outline, reel row,
// timeline), because the whole point is that you learn it once. These map onto
// the way the DCP world already talks about tracks — picture, sound, subtitle,
// marker, aux — rather than being chosen to look pleasant together.

enum DCPPalette {

    // MARK: Appearance adaptation
    //
    // The fixed RGB values below are tuned for a dark interface. Wrapping each
    // in an adaptive NSColor keeps the dark values bit-identical while light
    // appearance darkens each ~15 % and raises saturation slightly, so fills
    // stay legible on white. `wash()` and `slot()` derive from these bases, so
    // they adapt for free; conformance colours use platform semantics and adapt
    // on their own.

    /// Dark appearance: the exact (r, g, b) given. Light: brightness × 0.85,
    /// saturation × 1.08 (clamped).
    private static func adaptive(_ r: Double, _ g: Double, _ b: Double) -> NSColor {
        NSColor(name: nil) { appearance in
            let base = NSColor(red: r, green: g, blue: b, alpha: 1)
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            guard !isDark,
                  let rgb = base.usingColorSpace(.deviceRGB) else { return base }
            var h: CGFloat = 0, s: CGFloat = 0, br: CGFloat = 0, a: CGFloat = 0
            rgb.getHue(&h, saturation: &s, brightness: &br, alpha: &a)
            return NSColor(hue: h, saturation: min(1, s * 1.08),
                           brightness: br * 0.85, alpha: a)
        }
    }

    // MARK: Track kinds

    // The picture/sound/subtitle assignment deliberately matches easyDCP's
    // green/blue/orange. It is the de-facto convention in DCP tooling, and an
    // operator moving between the two apps should not have to relearn which
    // colour means what — cross-tool muscle memory is worth more here than a
    // distinctive palette. The exact values are our own, tuned for a dark
    // interface, but the *hue assignment* is inherited on purpose.

    /// Picture — green.
    static let pictureNS = adaptive(0.42, 0.72, 0.35)
    static var picture: Color { Color(nsColor: pictureNS) }

    /// Sound — blue.
    static let soundNS = adaptive(0.29, 0.62, 0.92)
    static var sound: Color { Color(nsColor: soundNS) }

    /// Subtitle — orange. AlphaDCP's working colour, and the one an operator
    /// will look for most often.
    static let subtitleNS = adaptive(0.94, 0.58, 0.24)
    static var subtitle: Color { Color(nsColor: subtitleNS) }

    /// Markers — violet. Deliberately distinct from subtitle indigo, because
    /// both appear in the reel editor and confusing them would be expensive.
    static let markerNS = adaptive(0.71, 0.51, 0.93)
    static var marker: Color { Color(nsColor: markerNS) }

    /// Aux data (Atmos, IAB) — rose. Rare, so it should stand out when present.
    static let auxNS = adaptive(0.93, 0.47, 0.60)
    static var aux: Color { Color(nsColor: auxNS) }

    // MARK: Conformance
    //
    // These intentionally reuse the platform's semantic colours rather than
    // bespoke ones. A red seal in a DCP tool must look like every other red
    // seal on the machine — this is the one place where being distinctive
    // would be a bug.

    static let conformant = Color.green
    static let warning = Color.orange
    static let error = Color.red

    // MARK: Reel identity
    //
    // Reel colour carries REEL IDENTITY — "which of these blocks is reel 3?" —
    // which is a different axis from track kind and from conformance state.
    // The semantic hues are spoken for: picture green 109°, sound blue 209°,
    // subtitle orange 29°, marker violet 269°, aux rose 343°, and the
    // conformance green/orange/red. The ramp below must never reuse one of
    // those at similar saturation, or a reel block would read as a track or
    // as a pass/fail seal. Every entry is therefore checked against all six:
    //
    //   cyan 180°        — 29° from sound blue, but far brighter and bluer-
    //                      balanced; reads as turquoise, never as the azure
    //                      sound hue
    //   chartreuse 72°   — 43° from subtitle orange, 37° from picture green
    //   indigo 246°      — 37° from sound blue, 23° from marker violet; much
    //                      deeper (low green) than azure, much bluer (low
    //                      red) than violet
    //   mint 151°        — 42° from picture green; sea-green vs leaf green
    //   magenta 306°     — 37° from marker violet, 37° from aux rose, and far
    //                      more saturated than either (both are ~0.45-0.5)
    //
    // The set is small and cycles by index, so a 12-reel feature wraps twice;
    // consecutive entries are always ≥ 95° apart on the wheel, so adjacent
    // reels never collide even after wrapping. Like the track hues, entries
    // go through `adaptive()` so they stay legible in light appearance.
    //
    // Colour is never the only carrier of identity: every reel also shows a
    // numbered badge, and views must render that badge heavier and outlined
    // when `accessibilityDisplayShouldDifferentiateWithoutColor` is set.
    // The ramp itself lives in `ReelPalette` (AlphaSubUI), because AlphaSUB
    // paints the same reels on its timeline and an operator handing subtitles
    // between the two applications should see one colour per reel, not two.
    // Everything above about hue choice describes what is in that file.

    /// The identity colour of the reel at `index`. Cycles through the shared
    /// ramp (negative indices are safe); the same index always yields the same
    /// colour within a session, in both applications.
    static func reelNSColor(_ index: Int) -> NSColor {
        ReelPalette.nsColor(index)
    }
    static func reel(_ index: Int) -> Color {
        Color(nsColor: reelNSColor(index))
    }

    /// An asset that came in with an imported package and will be passed
    /// through untouched. Deliberately grey, not a track colour: it is inert,
    /// and colouring it would imply the app is authoring it.
    static let passthrough = Color.secondary

    // MARK: Semantic roles
    //
    // New names, no new hues — these alias the platform's own colours so the
    // timeline reads as part of the system and adapts for free.

    /// Selected reel segments / focused rows — the system accent, never a
    /// bespoke tint.
    static var selection: Color { .accentColor }
    static var selectionNS: NSColor { .controlAccentColor }

    /// Timeline lane backgrounds, alternating so lanes stay separable at the
    /// fit-all zoom where nothing else distinguishes them.
    static var laneBackground: Color { Color(nsColor: laneBackgroundNS) }
    static let laneBackgroundNS = NSColor.controlBackgroundColor
    static var laneBackgroundAlternate: Color { Color(nsColor: laneBackgroundAlternateNS) }
    static let laneBackgroundAlternateNS: NSColor = NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        guard let rgb = NSColor.controlBackgroundColor.usingColorSpace(.deviceRGB)
        else { return .controlBackgroundColor }
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        rgb.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        let shifted = isDark ? min(1, b + 0.04) : max(0, b - 0.04)
        return NSColor(hue: h, saturation: s, brightness: shifted, alpha: a)
    }

    /// A drop target under the cursor (reorder insertion, asset drop) — accent
    /// fill at 25 % with a 2-pt accent stroke (the stroke is drawn by the view).
    static var dropTarget: Color { Color.accentColor.opacity(0.25) }
    static var dropTargetNS: NSColor { NSColor.controlAccentColor.withAlphaComponent(0.25) }
    static var dropTargetStrokeNS: NSColor { .controlAccentColor }

    /// Ruler ticks and labels.
    static var timelineRuler: Color { .secondary }
    static var timelineRulerNS: NSColor { .secondaryLabelColor }

    /// An empty essence slot — the ghosted hatch. Same value as
    /// `slot(_, present: false)`, named so call sites say what they mean.
    static func slotGhost(_ colour: Color) -> Color {
        slot(colour, present: false)
    }
    static func slotGhostNS(_ colour: NSColor) -> NSColor {
        slotNS(colour, present: false)
    }

    // MARK: Helpers

    /// Tint for a track slot, faded when the slot is empty so absence reads as
    /// absence rather than as another state.
    static func slot(_ colour: Color, present: Bool) -> Color {
        present ? colour : Color.secondary.opacity(0.5)
    }
    static func slotNS(_ colour: NSColor, present: Bool) -> NSColor {
        present ? colour : NSColor.secondaryLabelColor.withAlphaComponent(0.5)
    }

    /// A soft fill of a track colour, for row backgrounds and badges. Kept low
    /// so text on top keeps its contrast in both appearances.
    static func wash(_ colour: Color) -> Color {
        colour.opacity(0.14)
    }
    static func washNS(_ colour: NSColor) -> NSColor {
        colour.withAlphaComponent(0.14)
    }
}
