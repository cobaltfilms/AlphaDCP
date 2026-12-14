import Foundation
import AlphaSubCore
import AlphaSubFormats

// MARK: - Reformatting a subtitle's cues and look, once
//
// The Reformat tab imposes a look on subtitles that already have one: a font
// size, a colour, an outline, a height on the picture, a horizontal placement.
// Each characteristic is optional — `nil` is "not ticked" — and the whole type
// is a pure function from a `Track` to a `Track`. Nothing is stored in the
// project and nothing is applied at export: the cues are rewritten once, on a
// confirmed button press, and the store's undo puts them back.
//
// ── Why this is not "set seven metadata keys and three track defaults" ──────
//
// Three facts about how AlphaShared reads and writes a DCP subtitle decide the
// shape of everything below. Each one was a way for the obvious implementation
// to report success while the exported package stayed exactly as it was.
//
//   1. **A DCP-imported cue is positioned by its lines, not by itself.** Every
//      `<Text>` carries its own `Vposition`, the reader keeps it on the
//      `TextBlock`, and both exporters write a block's own value in preference
//      to the cue's or the track's. Moving the track default therefore moves
//      nothing on such a file (the existing Subtitle Formatting sheet does
//      exactly that), and what a cue's stored `verticalPosition` says is not
//      what is exported. So the survey, the targets and the "would anything
//      move" answer are all computed on the *resolved lines*.
//
//   2. **Alignment and horizontal position are one value.** `Hposition` is
//      measured from the `Halign` anchor, so the model's left-origin percentage
//      means the text's left edge, its centre or its right edge depending on
//      the alignment — and the preview ignores the alignment for the three
//      named positions. Changing one without the other exports a centred cue
//      as `Halign="left" Hposition="50.0"` while the viewer still draws it
//      centred. `HorizontalPlacement` is the pair, always written canonically.
//
//   3. **The majority is the band; the rest are deliberate.** A cue raised over
//      a burned-in credit, a top cue, a left/right speaker pair are the cues an
//      author placed by hand (`LayoutConsensus` says the same). A position
//      reformat moves the cues that sit where most cues sit, and the others
//      only when the operator says so explicitly.
//
// ── What "not ticked" guarantees ────────────────────────────────────────────
//
// An unticked style key is not touched: absent stays absent, present keeps its
// exact stored string (see `DCPSubtitleStyle` for why that matters to a lab).
// With no position characteristic ticked, `subtitles` comes back bit-identical.
// With one ticked, the same holds for every track on which it addresses no cue
// (a reel whose only cue is a raised credit, in a film whose band is at 8 %):
// such a track is handed back as it is, defaults included, so it is not
// reported as reformatted and its package file is not taken over for nothing.
//
// On a track where cues ARE addressed, a cue that is not is written by both
// exporters exactly as before. Two things could move it, and each has its own
// answer:
//
//   - it follows the track default → every cue's *effective* position is first
//     written into the cue itself, so it keeps the place it had even though
//     the default has moved;
//   - one of its lines is written AT the track base (a "safe area" top or
//     bottom, a line shift, and for InterOp a teletext row) → no stored value
//     says "where the base used to be" in both dialects, so the default does
//     not move on that track. The addressed cues carry the new height
//     themselves instead; they export the same either way.

public struct SubtitleReformat: Equatable, Sendable {

    // MARK: Horizontal placement

    /// The `Halign` anchor. Kit-owned rather than Core's `TextAlignment`: that
    /// enum also has `start`/`end`, which a DCP cannot say, and it is not
    /// `Sendable`.
    public enum Anchor: String, Sendable, CaseIterable { case left, center, right }

    /// Where a line sits across the picture, in the DCP's own terms.
    public struct HorizontalPlacement: Equatable, Sendable {
        public var anchor: Anchor
        /// Percent from the anchor: from the left edge (left), from the right
        /// edge (right), signed from the centre (center). 0 = on the anchor.
        public var offset: Double

        public init(anchor: Anchor, offset: Double = 0) {
            self.anchor = anchor
            self.offset = offset
        }

        /// The offset as it can be written: one decimal, and inside the range
        /// the anchor allows (a centred line cannot be more than half a
        /// picture from the centre; an edge-anchored one cannot leave it).
        var writableOffset: Double {
            switch anchor {
            case .center:       return SubtitleReformat.round1(min(50, max(-50, offset)))
            case .left, .right: return SubtitleReformat.round1(min(100, max(0, offset)))
            }
        }

        /// The model pair this placement is stored as.
        ///
        /// A port of AlphaShared's `DCPHorizontal.placement(halign:hposition:)`,
        /// which is internal to its module. These are the only pairs for which
        /// the exporter (`DCPHorizontal.attributes`) and the preview describe
        /// the same place, so nothing else is ever written — and
        /// `SubtitleReformatTests` round-trips them through the public inverse.
        var modelPair: (horizontal: HorizontalPosition, alignment: TextAlignment) {
            let offset = writableOffset
            switch anchor {
            case .center:
                return (offset == 0 ? .centered : .percentage(SubtitleReformat.round1(50 + offset)), .center)
            case .left:
                return (offset == 0 ? .leftAligned : .percentage(offset), .left)
            case .right:
                return (offset == 0 ? .rightAligned : .percentage(SubtitleReformat.round1(100 - offset)), .right)
            }
        }
    }

    // MARK: The characteristics (nil = not ticked)

    // Font
    /// `dcp_font_size`.
    public var fontSize: Int?
    /// `dcp_font_weight`.
    public var bold: Bool?
    /// `dcp_font_aspect`, written `%.2f`.
    public var aspectAdjust: Double?

    // Colour
    /// `dcp_font_color`, AARRGGBB (alpha FIRST). A value that is not a colour
    /// is ignored rather than written into a package.
    public var colorAARRGGBB: String?
    /// Also strip the colour from words that have one of their own. Only acts
    /// when a colour is set.
    public var recoloursWordsWithOwnColour = false

    // Outline or shadow
    /// `dcp_font_effect`.
    public var effect: DCPSubtitleStyle.Effect?
    /// `dcp_font_effectColor`, AARRGGBB.
    public var effectColorAARRGGBB: String?
    /// `dcp_font_effectSize`, written `%.2f`.
    public var effectSize: Double?

    // Position
    /// Percent up from the bottom of the picture for a cue's lowest line.
    /// Written to one decimal inside 1.0…50.0: the track default is stored as
    /// a `%.1f` string, SMPTE refuses a `Vposition` under 1, and above 50 the
    /// preview hangs a line from the top while the export stays bottom-anchored.
    public var verticalPosition: Double?
    /// Also move the cues that are not on the band most cues share.
    public var movesCuesPlacedElsewhereVertically = false
    public var horizontal: HorizontalPlacement?
    /// Also move the cues that are not placed where most cues are.
    public var movesCuesPlacedElsewhereHorizontally = false

    public init() {}

    /// No characteristic is set. The three "also…" flags only qualify a
    /// characteristic, so on their own they reformat nothing.
    public var isEmpty: Bool {
        fontSize == nil && bold == nil && aspectAdjust == nil
            && colorAARRGGBB == nil
            && effect == nil && effectColorAARRGGBB == nil && effectSize == nil
            && verticalPosition == nil && horizontal == nil
    }

    // MARK: - Survey

    /// What the scope states for one style key.
    public enum StyleState: Equatable, Sendable {
        /// Every track carries this exact stored string.
        case stated(String)
        /// No track states it; the value is what the **exporter** then writes,
        /// which is not always the default the settings sheet shows (an absent
        /// size exports as 40, the sheet offers 42).
        case notStated(exportedAs: String)
        /// The tracks do not agree. Distinct values in the order met, a track
        /// that states nothing shown as the exporter's value — so the list
        /// holds a single value when one track states what another leaves to
        /// the exporter.
        case differs([String])

        /// The value to show in a control that has not been touched.
        public var shownValue: String {
            switch self {
            case .stated(let value), .notStated(exportedAs: let value): return value
            case .differs(let values): return values.first ?? ""
            }
        }
    }

    /// The scope as it is, pooled over every track given.
    ///
    /// Pooled, because a three-cue reel has a majority of its own that means
    /// nothing: the band is a property of the film, and a reel whose only cues
    /// are a raised credit must not be dragged down as "the majority here".
    public struct Survey: Equatable, Sendable {
        public var trackCount: Int
        public var cueCount: Int

        // Style keys
        public var size: StyleState
        public var weight: StyleState
        public var aspect: StyleState
        public var colour: StyleState
        public var effect: StyleState
        public var effectColour: StyleState
        public var effectSize: StyleState

        // Vertical
        /// The resolved bottom line most cues share, percent up from the
        /// bottom; `nil` when no cue is bottom-anchored in the lower half.
        public var bandPosition: Double?
        public var cuesOnBand: Int
        /// Every cue that is not on the band, whatever the reason.
        public var cuesElsewhere: Int
        /// The part of `cuesElsewhere` that has a line in the upper half or
        /// anchored to the top or centre. The model does not carry the anchor,
        /// so these are also the cues a re-serialisation writes bottom-anchored.
        public var cuesAnchoredTopOrCentre: Int

        // Horizontal
        public var majorityPlacement: HorizontalPlacement?
        public var cuesOnMajorityPlacement: Int
        /// Every cue not on the majority placement, including those whose
        /// lines do not agree with each other.
        public var cuesPlacedOtherwise: Int

        /// The gap between two stacked lines the files themselves use
        /// (`LayoutConsensus.lineSpacing(of:)` over the pooled cues).
        public var lineSpacing: Double?

        /// Cues with at least one run whose colour differs from its track's —
        /// the runs an exporter writes a `Color` for. Not `Subtitle.hasColor`,
        /// which also counts runs that merely repeat the track colour, as
        /// every run does in a file that states the colour inside each
        /// `<Subtitle>`.
        public var cuesWithOwnColouredWords: Int

        /// A style state left out is "not stated", with the exporter's value —
        /// what an empty scope surveys as.
        public init(trackCount: Int = 0, cueCount: Int = 0,
                    size: StyleState? = nil,
                    weight: StyleState? = nil,
                    aspect: StyleState? = nil,
                    colour: StyleState? = nil,
                    effect: StyleState? = nil,
                    effectColour: StyleState? = nil,
                    effectSize: StyleState? = nil,
                    bandPosition: Double? = nil, cuesOnBand: Int = 0, cuesElsewhere: Int = 0,
                    cuesAnchoredTopOrCentre: Int = 0,
                    majorityPlacement: HorizontalPlacement? = nil,
                    cuesOnMajorityPlacement: Int = 0, cuesPlacedOtherwise: Int = 0,
                    lineSpacing: Double? = nil, cuesWithOwnColouredWords: Int = 0) {
            self.trackCount = trackCount
            self.cueCount = cueCount
            self.size = size ?? .notStated(exportedAs: StyleKey.size.exporterFallback)
            self.weight = weight ?? .notStated(exportedAs: StyleKey.weight.exporterFallback)
            self.aspect = aspect ?? .notStated(exportedAs: StyleKey.aspect.exporterFallback)
            self.colour = colour ?? .notStated(exportedAs: StyleKey.colour.exporterFallback)
            self.effect = effect ?? .notStated(exportedAs: StyleKey.effect.exporterFallback)
            self.effectColour = effectColour ?? .notStated(exportedAs: StyleKey.effectColour.exporterFallback)
            self.effectSize = effectSize ?? .notStated(exportedAs: StyleKey.effectSize.exporterFallback)
            self.bandPosition = bandPosition
            self.cuesOnBand = cuesOnBand
            self.cuesElsewhere = cuesElsewhere
            self.cuesAnchoredTopOrCentre = cuesAnchoredTopOrCentre
            self.majorityPlacement = majorityPlacement
            self.cuesOnMajorityPlacement = cuesOnMajorityPlacement
            self.cuesPlacedOtherwise = cuesPlacedOtherwise
            self.lineSpacing = lineSpacing
            self.cuesWithOwnColouredWords = cuesWithOwnColouredWords
        }
    }

    public static func survey(of tracks: [Track]) -> Survey {
        var survey = Survey()
        survey.trackCount = tracks.count
        survey.size = styleState(.size, in: tracks)
        survey.weight = styleState(.weight, in: tracks)
        survey.aspect = styleState(.aspect, in: tracks)
        survey.colour = styleState(.colour, in: tracks)
        survey.effect = styleState(.effect, in: tracks)
        survey.effectColour = styleState(.effectColour, in: tracks)
        survey.effectSize = styleState(.effectSize, in: tracks)

        // Tallied in arrays, as `LayoutConsensus.majority` does: a file has a
        // handful of distinct positions at most, and ties then go to the one
        // met first instead of to whatever a dictionary iterates first.
        var bands: [(key: Int, count: Int)] = []
        var placements: [(placement: HorizontalPlacement, count: Int)] = []

        for track in tracks {
            let base = exportBase(of: track)
            let trackColour = trackColour(of: track)
            survey.cueCount += track.subtitles.count
            for cue in track.subtitles {
                switch verticalClass(of: cue, in: track, base: base) {
                case .bottom(let percent):
                    let key = tenths(percent)
                    if let i = bands.firstIndex(where: { $0.key == key }) { bands[i].count += 1 }
                    else { bands.append((key, 1)) }
                case .topOrCentre:
                    survey.cuesAnchoredTopOrCentre += 1
                case .other:
                    break
                }
                if let placement = uniformPlacement(of: cue, in: track) {
                    if let i = placements.firstIndex(where: { $0.placement == placement }) { placements[i].count += 1 }
                    else { placements.append((placement, 1)) }
                }
                if hasOwnColouredWords(cue, trackColour: trackColour) {
                    survey.cuesWithOwnColouredWords += 1
                }
            }
        }

        if let band = firstMostFrequent(bands, count: \.count) {
            survey.bandPosition = Double(band.key) / 10
            survey.cuesOnBand = band.count
        }
        survey.cuesElsewhere = survey.cueCount - survey.cuesOnBand

        if let majority = firstMostFrequent(placements, count: \.count) {
            survey.majorityPlacement = majority.placement
            survey.cuesOnMajorityPlacement = majority.count
        }
        survey.cuesPlacedOtherwise = survey.cueCount - survey.cuesOnMajorityPlacement

        survey.lineSpacing = LayoutConsensus.lineSpacing(of: tracks.flatMap(\.subtitles))
        return survey
    }

    // MARK: - Applying

    /// The track as the reformat leaves it. `reference` is the survey of the
    /// whole scope — the band and the majority placement are the film's, not
    /// this one track's.
    ///
    /// Never touched: timing, text, `spotNumber`, language, a run's italic,
    /// bold or underline, `track.id`, the order of the cues, and every
    /// metadata key that is not one of the seven style keys or the track's
    /// default position.
    public func applying(to track: Track, reference: Survey) -> Track {
        var result = track
        applyStyleKeys(to: &result)
        applyColourToRuns(of: &result, was: track)
        applyPosition(to: &result, was: track, reference: reference)
        return result
    }

    // MARK: Style keys

    private func applyStyleKeys(to track: inout Track) {
        typealias Key = DCPSubtitleStyle.Key
        var style = DCPSubtitleStyle.extract(from: track)
        let before = style

        // The rule for every key, the one `DCPSubtitleExportSettings.applying`
        // already follows: absent → always written (omission is not the
        // default, the exporters' fallbacks are not even constant); present →
        // written only when the VALUE differs, so "1.5" is not turned into
        // "1.50" by ticking a box that asks for the thickness it already has.
        // Writing goes through the typed setters, so a change made here is
        // spelled exactly as one made in the settings sheet.
        if let fontSize, Self.number(style[Key.size]) != Double(fontSize) {
            style.sizePoints = fontSize
        }
        if let bold, Self.isBold(style[Key.weight]) != bold {
            style.isBold = bold
        }
        if let aspectAdjust, Self.number(style[Key.aspect]) != Self.twoDecimals(aspectAdjust) {
            style.aspect = aspectAdjust
        }
        if let wanted = colorAARRGGBB, Self.rgb(fromAARRGGBB: wanted) != nil,
           Self.colourDiffers(style.colorAARRGGBB, from: wanted) {
            style.colorAARRGGBB = wanted
        }
        if let effect, style.effect != effect {
            style.effect = effect
        }
        if let wanted = effectColorAARRGGBB, Self.rgb(fromAARRGGBB: wanted) != nil,
           Self.colourDiffers(style.effectColorAARRGGBB, from: wanted) {
            style.effectColorAARRGGBB = wanted
        }
        if let effectSize, Self.number(style[Key.effectSize]) != Self.twoDecimals(effectSize) {
            style.effectSize = effectSize
        }

        guard style != before else { return }
        style.apply(to: &track)
    }

    // MARK: Colour inside the cues

    /// Changing the track colour alone is a silent no-op on a file that states
    /// the look inside each `<Subtitle>`: the readers put that colour on every
    /// run, and a run's own colour wins over the track's at export and in the
    /// preview. So a run that merely repeats the OLD track colour is released
    /// (it was output-neutral, and it is what stops the new colour showing),
    /// while a run in a colour of its own is a word someone coloured and is
    /// kept unless the operator asks otherwise.
    private func applyColourToRuns(of track: inout Track, was original: Track) {
        guard let wanted = colorAARRGGBB.flatMap(Self.rgb(fromAARRGGBB:)) else { return }
        let old = Self.trackColour(of: original)
        // When the colour asked for is the one the track already has, the runs
        // repeating it change nothing by staying — and clearing them would
        // make a track "changed" (and a package file taken over) for nothing.
        // Compared as RGB, unlike the key itself: a run's colour is opaque in
        // the model, so a change of alpha alone has no run to release.
        let colourChanges = old != wanted
        guard colourChanges || recoloursWordsWithOwnColour else { return }

        for c in track.subtitles.indices {
            for b in track.subtitles[c].textBlocks.indices {
                for s in track.subtitles[c].textBlocks[b].segments.indices {
                    guard let colour = track.subtitles[c].textBlocks[b].segments[s].color else { continue }
                    let isOwn = Self.isOwnColour(colour, trackColour: old)
                    if isOwn ? recoloursWordsWithOwnColour : colourChanges {
                        track.subtitles[c].textBlocks[b].segments[s].color = nil
                    }
                }
            }
        }
    }

    // MARK: Position

    private func applyPosition(to track: inout Track, was original: Track, reference: Survey) {
        let oldBase = Self.exportBase(of: original)

        // Which cues each characteristic addresses — decided for the whole
        // track before anything is written, because two decisions below
        // belong to the track and not to a cue: whether it is touched at all,
        // and whether its default may move.
        let movesVertically: [Bool] = original.subtitles.map { cue in
            guard verticalPosition != nil else { return false }
            if movesCuesPlacedElsewhereVertically { return true }
            guard case .bottom(let percent) = Self.verticalClass(of: cue, in: original, base: oldBase),
                  let band = reference.bandPosition else { return false }
            return Self.tenths(percent) == Self.tenths(band)
        }
        let movesHorizontally: [Bool] = original.subtitles.map { cue in
            guard horizontal != nil else { return false }
            if movesCuesPlacedElsewhereHorizontally { return true }
            guard let placement = Self.uniformPlacement(of: cue, in: original),
                  let majority = reference.majorityPlacement else { return false }
            return placement == majority
        }

        // A characteristic that addresses no cue of this track is, for this
        // track, not ticked: neither its cues nor its default are written.
        // The band is the film's, so a reel whose only cue is a raised credit
        // has nothing on it — and moving that reel's default anyway made it a
        // "changed" track on which no line moves: counted as reformatted, and
        // its package file taken over to be written again from its cues.
        //
        // "Addressed" is deliberately not "moved": a cue on the band that is
        // already at the height asked for still counts, so a default the
        // Subtitle Formatting sheet moved on its own is brought back to where
        // the cues are.
        let targetVertical = movesVertically.contains(true) ? verticalPosition.map(Self.writableVertical) : nil
        let targetPair = movesHorizontally.contains(true) ? horizontal?.modelPair : nil
        // With no position characteristic ticked, or none that addresses a
        // cue here, none of this runs — which is what makes `subtitles`
        // bit-identical in that case.
        guard targetVertical != nil || targetPair != nil else { return }

        // The track default is also the exporters' base: the height at which
        // they write every line that has no number of its own. A cue that is
        // not addressed and has such a line would be dragged along with the
        // default, and nothing stored on the cue can prevent it — a top cue
        // has no value meaning "8 % from the top", a row has none that is
        // right in both dialects, and replacing a "safe area, bottom" by the
        // old base as a percentage un-overlaps a three-line cue. So on such a
        // track the default stays where it is, and the cues that move carry
        // the new height themselves (they come out custom, and are exported
        // exactly as if the default had followed).
        let baseIsRead = zip(original.subtitles, movesVertically).contains { cue, addressed in
            !addressed && Self.readsBase(cue, in: original)
        }
        let defaultFollowsVertically = targetVertical.map { $0 == oldBase || !baseIsRead } ?? false
        let lineSpacing = reference.lineSpacing ?? Self.exporterLineHeight

        for i in original.subtitles.indices {
            let cue = original.subtitles[i]
            // The effective position first, from the ORIGINAL track: this is
            // where the cue is today, whichever of the cue or the track says so.
            var effective = original.effectivePosition(for: cue)
            // The lines from the track BEING WRITTEN, not from the original:
            // the colour step has already released the runs that repeated the
            // old colour, and taking the original's lines here put them back —
            // with Colour and a position ticked together, the track font
            // changed colour while every run went on overriding it with the
            // old one. The positions are the original's either way: nothing
            // before this step touches them.
            var blocks = track.subtitles[i].textBlocks

            if let target = targetVertical, movesVertically[i] {
                switch (Self.shape(of: cue), Self.verticalClass(of: cue, in: original, base: oldBase)) {
                case (.hung, _):
                    // Nothing to shift: the exporter stacks the lines from
                    // the cue's value and the preview hangs them from it.
                    break
                case (.perLine, .bottom(let lowest)):
                    // The file's own line spacing is kept exactly: every
                    // line moves by the same amount. Nothing at all is
                    // rewritten when the cue is already there.
                    let delta = target - lowest
                    if delta != 0 {
                        for b in blocks.indices {
                            if case .percentage(let percent)? = blocks[b].verticalPosition {
                                // Every line is in the lower half here and the
                                // target is too, so the sum stays under 100;
                                // the bound is for whoever changes that.
                                blocks[b].verticalPosition = .percentage(min(100, Self.round1(percent + delta)))
                            }
                        }
                    }
                default:
                    // A top stack, a line with an anchor instead of a
                    // number, a half-positioned cue: there is no bottom
                    // line to shift from, so the cue is stacked afresh,
                    // top line first, with the spacing the files use. It
                    // comes out with a position on every line — the only
                    // other state in which the exporter and the preview
                    // draw the same thing.
                    let count = blocks.count
                    for b in blocks.indices {
                        blocks[b].verticalPosition =
                            .percentage(Self.round1(target + Double(count - 1 - b) * lineSpacing))
                    }
                }
                // Always a percentage, never left as a safe area, a line
                // shift or a row: those are exported from the track base
                // (or, for a row, differently by each dialect).
                effective.vertical = .percentage(target)
            }

            if let pair = targetPair, movesHorizontally[i] {
                // Already the canonical pair, on the cue and on every line
                // that states one: there is nothing to do, and a DCP import —
                // whose lines each repeat `.centered` — is not rewritten for
                // being asked to stay centred.
                let alreadyThere = effective.horizontal == pair.horizontal
                    && effective.alignment == pair.alignment
                    && blocks.allSatisfy { $0.horizontalPosition == nil || $0.horizontalPosition == pair.horizontal }
                if !alreadyThere {
                    effective.horizontal = pair.horizontal
                    effective.alignment = pair.alignment
                    // A line's own horizontal is combined at export with the
                    // CUE's alignment, so one left behind under a new
                    // alignment lands somewhere neither value describes.
                    for b in blocks.indices { blocks[b].horizontalPosition = nil }
                }
            }

            track.subtitles[i].textBlocks = blocks
            track.subtitles[i].verticalPosition = effective.vertical
            track.subtitles[i].horizontalPosition = effective.horizontal
            track.subtitles[i].alignment = effective.alignment
        }

        // The track defaults follow, so the reformatted cues ARE the track's
        // layout rather than a few thousand custom positions — except the
        // vertical one on a track where a cue left alone is written at the
        // base (see `baseIsRead`): there the cues stay custom, and the
        // Subtitle Formatting sheet goes on showing the height the default
        // had. Only when different: the setters always write their keys, and
        // a track that never had a `track_default_*` key must not gain one
        // for nothing.
        if let target = targetVertical, defaultFollowsVertically,
           track.defaultVerticalPosition != .percentage(target) {
            track.defaultVerticalPosition = .percentage(target)
        }
        if let pair = targetPair {
            if track.defaultHorizontalPosition != pair.horizontal {
                track.defaultHorizontalPosition = pair.horizontal
            }
            if track.defaultAlignment != pair.alignment {
                track.defaultAlignment = pair.alignment
            }
        }

        // Same definition as `LayoutConsensus.adoptMajorityAsTrackDefault`: a
        // cue is custom when its stored layout is not the track's. Compared
        // with the defaults read BACK, because they are stored as `%.1f`
        // strings and it is the stored value a later reader will see.
        let defaults = LayoutConsensus.Layout(vertical: track.defaultVerticalPosition,
                                              horizontal: track.defaultHorizontalPosition,
                                              alignment: track.defaultAlignment)
        for i in track.subtitles.indices {
            track.subtitles[i].useCustomPosition = LayoutConsensus.Layout(track.subtitles[i]) != defaults
        }

        // Writing the effective position into a cue is bookkeeping, needed
        // because the defaults moved. Where they did not move and both
        // exporters write the cue's lines exactly as before, the cue's
        // placement is handed back as it was — so asking for the layout a
        // track already has changes nothing at all, instead of rewriting
        // stored fields no package can show.
        //
        // Decided on the exported lines, not on the stored position: a cue
        // placed by its lines exports the same whatever its own value says.
        // On a track whose default is held (see `baseIsRead`) and had been
        // moved on its own by the Subtitle Formatting sheet — default 10,
        // every line at 8, 8 asked for — the cues on the band follow the
        // default, so their effective position went from 10 to 8 while not
        // one line moved. Compared as stored, each was rewritten as a custom
        // position: a track counted as reformatted, announced as "only the
        // track's default position is rewritten" when the default was the
        // one thing left alone, and its package file taken over for nothing.
        let originalDefaults = LayoutConsensus.Layout(vertical: original.defaultVerticalPosition,
                                                      horizontal: original.defaultHorizontalPosition,
                                                      alignment: original.defaultAlignment)
        guard defaults == originalDefaults else { return }
        for i in track.subtitles.indices {
            let before = original.subtitles[i]
            let after = track.subtitles[i]
            guard after != before else { continue }
            let moved = Self.moved(from: before, in: original, to: after, in: track)
            if !moved.vertically, !moved.horizontally {
                track.subtitles[i] = Self.withPlacement(of: before, on: after)
            }
        }
    }

    /// `cue` with every stored position put back to `original`'s: the cue's
    /// own and each line's. The placement only — this pass decides where a
    /// cue is written, so that is all it hands back; the runs and everything
    /// else stay `cue`'s.
    private static func withPlacement(of original: Subtitle, on cue: Subtitle) -> Subtitle {
        var restored = cue
        restored.verticalPosition = original.verticalPosition
        restored.horizontalPosition = original.horizontalPosition
        restored.alignment = original.alignment
        restored.useCustomPosition = original.useCustomPosition
        // A reformat never adds or removes a line, so the two line up.
        for (b, block) in zip(restored.textBlocks.indices, original.textBlocks) {
            restored.textBlocks[b].verticalPosition = block.verticalPosition
            restored.textBlocks[b].horizontalPosition = block.horizontalPosition
        }
        return restored
    }

    // MARK: - Impact

    /// One style key that would be rewritten.
    public struct StyleChange: Equatable, Sendable {
        /// The metadata key, one of `DCPSubtitleStyle.Key`.
        public var key: String
        /// What the tracks it changes on had: the stored string, or the
        /// exporter's value where the key was absent. `nil` when they differ.
        public var from: String?
        /// The string written.
        public var to: String

        public init(key: String, from: String?, to: String) {
            self.key = key
            self.from = from
            self.to = to
        }
    }

    /// The dry run: what `applying` would change over a scope.
    public struct Impact: Equatable, Sendable {
        /// In the order of the form: size, weight, aspect, colour, effect,
        /// effect colour, effect size.
        public var styleChanges: [StyleChange]
        /// Cues with a line whose exported `Valign`/`Vposition` changes — in
        /// the SMPTE document or in the InterOp one. The reformat is not told
        /// which the project delivers, and the two do not write a teletext
        /// row, a line shift or a height under 1 % alike; a cue counts as
        /// soon as either would show it somewhere else.
        public var cuesMovedVertically: Int
        /// Cues with a line whose exported `Halign`/`Hposition` changes.
        public var cuesMovedHorizontally: Int
        /// Cues whose words in a colour of their own lose it.
        public var cuesRecoloured: Int
        public var tracksChanged: Int
        public var cuesInChangedTracks: Int

        public var changesNothing: Bool { tracksChanged == 0 }

        public init(styleChanges: [StyleChange] = [], cuesMovedVertically: Int = 0,
                    cuesMovedHorizontally: Int = 0, cuesRecoloured: Int = 0,
                    tracksChanged: Int = 0, cuesInChangedTracks: Int = 0) {
            self.styleChanges = styleChanges
            self.cuesMovedVertically = cuesMovedVertically
            self.cuesMovedHorizontally = cuesMovedHorizontally
            self.cuesRecoloured = cuesRecoloured
            self.tracksChanged = tracksChanged
            self.cuesInChangedTracks = cuesInChangedTracks
        }
    }

    /// What applying this to `tracks` would change. Surveys `tracks` itself,
    /// so the scope it is asked about is the scope the band is taken from.
    public func impact(on tracks: [Track]) -> Impact {
        let reference = Self.survey(of: tracks)
        var impact = Impact()
        var previous: [StyleKey: [String]] = [:]
        var written: [StyleKey: String] = [:]
        let asksForPosition = verticalPosition != nil || horizontal != nil

        for track in tracks {
            let after = applying(to: track, reference: reference)
            // `Track` is not Equatable, and these two are everything a
            // reformat can alter.
            guard after.subtitles != track.subtitles || after.metadata != track.metadata else { continue }
            impact.tracksChanged += 1
            impact.cuesInChangedTracks += track.subtitles.count

            for key in StyleKey.allCases {
                let old = track.metadata[key.metadataKey]
                guard let new = after.metadata[key.metadataKey], new != old else { continue }
                previous[key, default: []].append(old ?? key.exporterFallback)
                written[key] = new
            }

            let trackColour = Self.trackColour(of: track)
            for (before, now) in zip(track.subtitles, after.subtitles) {
                if asksForPosition {
                    let moved = Self.moved(from: before, in: track, to: now, in: after)
                    if moved.vertically { impact.cuesMovedVertically += 1 }
                    if moved.horizontally { impact.cuesMovedHorizontally += 1 }
                }
                if recoloursWordsWithOwnColour, before != now,
                   Self.hasOwnColouredWords(before, trackColour: trackColour),
                   !Self.hasOwnColouredWords(now, trackColour: trackColour) {
                    impact.cuesRecoloured += 1
                }
            }
        }

        for key in StyleKey.allCases {
            guard let to = written[key], let values = previous[key] else { continue }
            let from = values.dropFirst().allSatisfy({ $0 == values[0] }) ? values.first : nil
            impact.styleChanges.append(StyleChange(key: key.metadataKey, from: from, to: to))
        }
        return impact
    }

    /// How many cues move only because an "also move the cues placed
    /// elsewhere" box is ticked — the cues an author placed by hand, which the
    /// confirmation names apart from the rest.
    ///
    /// The cues written somewhere else with the boxes than without them.
    /// Counted, like every "moved", on the lines the exporters write and not
    /// on the stored cues: a cue on the band is stored as a custom position
    /// when the track default could not follow and as the track's own layout
    /// when it could, and whether it could depends on the boxes. Compared as
    /// stored, every cue of an SRT with one top title counted as "placed
    /// apart".
    public func cuesPlacedElsewhereMoved(in tracks: [Track]) -> Int {
        guard (verticalPosition != nil && movesCuesPlacedElsewhereVertically)
                || (horizontal != nil && movesCuesPlacedElsewhereHorizontally) else { return 0 }
        var bandOnly = self
        bandOnly.movesCuesPlacedElsewhereVertically = false
        bandOnly.movesCuesPlacedElsewhereHorizontally = false

        let reference = Self.survey(of: tracks)
        return tracks.reduce(0) { total, track in
            let asked = applying(to: track, reference: reference)
            let plain = bandOnly.applying(to: track, reference: reference)
            return total + zip(plain.subtitles, asked.subtitles).filter { without, with in
                let moved = Self.moved(from: without, in: plain, to: with, in: asked)
                return moved.vertically || moved.horizontally
            }.count
        }
    }

    // MARK: - One cue

    /// Where this cue's lines resolve, for "Use the Cue at the Playhead".
    ///
    /// `vertical` is the cue's lowest line when the cue is bottom-anchored in
    /// the lower half — the only kind of place the Vertical field can state —
    /// and `nil` otherwise. `horizontal` is `nil` when its lines disagree.
    public static func placement(of cue: Subtitle, in track: Track)
        -> (vertical: Double?, horizontal: HorizontalPlacement?) {
        var vertical: Double?
        if case .bottom(let percent) = verticalClass(of: cue, in: track, base: exportBase(of: track)) {
            vertical = round1(percent)
        }
        return (vertical, uniformPlacement(of: cue, in: track))
    }
}

// MARK: - Style keys and the exporters' own fallbacks

extension SubtitleReformat {

    /// The seven keys a reformat owns, with what both exporters write when the
    /// key is absent (`DCPSMPTEFormat`, mirrored by `DCPInterOpFormat`). Those
    /// fallbacks are what an operator has on screen today, so they are what
    /// "now" means for a track that states nothing.
    enum StyleKey: CaseIterable {
        case size, weight, aspect, colour, effect, effectColour, effectSize

        var metadataKey: String {
            switch self {
            case .size:         return DCPSubtitleStyle.Key.size
            case .weight:       return DCPSubtitleStyle.Key.weight
            case .aspect:       return DCPSubtitleStyle.Key.aspect
            case .colour:       return DCPSubtitleStyle.Key.color
            case .effect:       return DCPSubtitleStyle.Key.effect
            case .effectColour: return DCPSubtitleStyle.Key.effectColor
            case .effectSize:   return DCPSubtitleStyle.Key.effectSize
            }
        }

        var exporterFallback: String {
            switch self {
            case .size:         return "40"
            case .weight:       return "normal"
            case .aspect:       return "1.00"
            case .colour:       return "FFF2F2F2"
            case .effect:       return "border"
            case .effectColour: return "FF000000"
            case .effectSize:   return "1.5"
            }
        }
    }

    private static func styleState(_ key: StyleKey, in tracks: [Track]) -> StyleState {
        let stored = tracks.map { $0.metadata[key.metadataKey] }
        if stored.allSatisfy({ $0 == nil }) {
            return .notStated(exportedAs: key.exporterFallback)
        }
        if let first = stored[0], stored.allSatisfy({ $0 == first }) {
            return .stated(first)
        }
        var distinct: [String] = []
        for value in stored.map({ $0 ?? key.exporterFallback }) where !distinct.contains(value) {
            distinct.append(value)
        }
        return .differs(distinct)
    }

    private static func number(_ stored: String?) -> Double? {
        stored.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// The number a `%.2f` setter will actually store, so that asking for
    /// 1.504 on a track that says "1.5" is recognised as asking for nothing.
    private static func twoDecimals(_ value: Double) -> Double {
        Double(String(format: "%.2f", value)) ?? value
    }

    /// `nil` when absent. Read case-insensitively, as `effect` is: an imported
    /// package is not reliably lowercase, and "Bold" is not a different weight.
    private static func isBold(_ stored: String?) -> Bool? {
        stored.map { $0.trimmingCharacters(in: .whitespaces).lowercased() == "bold" }
    }
}

// MARK: - Colour (AARRGGBB ⇄ TextColor)

extension SubtitleReformat {

    /// AARRGGBB or bare RRGGBB → `TextColor`; alpha is dropped, as the model
    /// carries opaque colours only.
    ///
    /// The third copy of this conversion: AlphaShared's `DCPColor` is internal
    /// to its module and `DCPExportColor` lives in the App target, which Kit
    /// cannot see. DCP metadata is alpha FIRST; `TextColor(hex:)` is alpha
    /// last, and handing one to the other rotates every channel.
    private static func rgb(fromAARRGGBB hex: String) -> TextColor? {
        let clean = hex.trimmingCharacters(in: CharacterSet(charactersIn: "# \n\t\r"))
        guard !clean.isEmpty, clean.allSatisfy(\.isHexDigit) else { return nil }
        switch clean.count {
        case 8: return TextColor(hex: String(clean.dropFirst(2)))
        case 6: return TextColor(hex: clean)
        default: return nil
        }
    }

    /// Whether a stored colour key has to be rewritten to hold `wanted`.
    ///
    /// Compared as canonical AARRGGBB: the spelling is ignored (case, `#`,
    /// six digits for an opaque colour), the alpha is not. Both exporters
    /// write the key verbatim into `<Font Color>`, so "80FFFFFF" is a
    /// half-transparent white in the package — comparing the RGB alone called
    /// it the white the operator had just picked, wrote nothing and reported
    /// that the settings already applied. A stored value that is not a colour
    /// always differs.
    private static func colourDiffers(_ stored: String?, from wanted: String) -> Bool {
        guard let stored, rgb(fromAARRGGBB: stored) != nil else { return true }
        return DCPSubtitleStyle.canonicalHex(stored) != DCPSubtitleStyle.canonicalHex(wanted)
    }

    /// The colour the track's cues are drawn in when a run says nothing: the
    /// stored key, else the exporter's fallback. `nil` when the stored string
    /// is not a colour at all.
    private static func trackColour(of track: Track) -> TextColor? {
        rgb(fromAARRGGBB: track.metadata[DCPSubtitleStyle.Key.color] ?? StyleKey.colour.exporterFallback)
    }

    /// A run in a colour of its own, as opposed to one repeating the track's.
    /// The exporters' test, on the parsed colour: they write `Color` on a run
    /// whenever it is not the track colour, and against a track colour that
    /// cannot be read every coloured run is one.
    private static func isOwnColour(_ colour: TextColor, trackColour: TextColor?) -> Bool {
        guard let trackColour else { return true }
        return colour != trackColour
    }

    private static func hasOwnColouredWords(_ cue: Subtitle, trackColour: TextColor?) -> Bool {
        cue.textBlocks.contains { block in
            block.segments.contains { segment in
                segment.color.map { isOwnColour($0, trackColour: trackColour) } ?? false
            }
        }
    }
}

// MARK: - Cue geometry

extension SubtitleReformat {

    /// How a cue states where its lines go — which decides both what the
    /// exporter writes and what the preview draws, and they only agree for the
    /// first two.
    enum Shape: Equatable {
        /// No line has a position of its own: the cue hangs from one value
        /// (an SRT import, a cue from the AlphaSUB hand-off).
        case hung
        /// Every line has its own vertical position (a DCP import).
        case perLine
        /// Some lines are positioned, or only sideways. The exporter stacks
        /// the unpositioned ones by index; the preview draws them all on the
        /// cue's position, on top of each other.
        case mixed
    }

    static func shape(of cue: Subtitle) -> Shape {
        let blocks = cue.textBlocks
        if blocks.allSatisfy({ $0.verticalPosition == nil && $0.horizontalPosition == nil }) { return .hung }
        if blocks.allSatisfy({ $0.verticalPosition != nil }) { return .perLine }
        return .mixed
    }

    /// Where a cue's lines resolve vertically.
    enum VerticalClass: Equatable {
        /// Bottom-anchored in the lower half; the value is the lowest line.
        case bottom(Double)
        /// A line in the upper half, or anchored to the top or the centre.
        case topOrCentre
        /// A teletext row, a half-positioned cue, a line with a bottom anchor
        /// and no number: nothing a band can be read from.
        case other
    }

    static func verticalClass(of cue: Subtitle, in track: Track, base: Double) -> VerticalClass {
        switch shape(of: cue) {
        case .hung:
            switch track.effectivePosition(for: cue).vertical {
            case .percentage(let percent):
                return percent <= 50 ? .bottom(percent) : .topOrCentre
            case .safeArea(.bottom), .lineShift:
                // No number of its own: the exporters write it at the base.
                return base <= 50 ? .bottom(base) : .topOrCentre
            case .safeArea(.top), .safeArea(.center):
                return .topOrCentre
            case .row:
                // SMPTE writes the row number, InterOp writes the cue at the
                // track base: two different places, so not one a band can
                // be read from.
                return .other
            }
        case .perLine:
            var percents: [Double] = []
            var anchoredAway = false
            for block in cue.textBlocks {
                switch block.verticalPosition {
                case .percentage(let percent)?: percents.append(percent)
                case .safeArea(.top)?, .safeArea(.center)?: anchoredAway = true
                default: break
                }
            }
            if percents.count == cue.textBlocks.count,
               let lowest = percents.min(), let highest = percents.max() {
                // A stack with a line above the middle is not part of the
                // band. Entirely above, it is a top cue: the file said
                // `Valign="top"` and shared code hangs it from its FIRST
                // line. With a line in each half it is a top title and a
                // bottom subtitle in one `<Subtitle>`: read as "on the band"
                // by its lowest line, the whole cue was shifted and the title
                // went up with it, as far as the picture's edge.
                return highest <= 50 ? .bottom(lowest) : .topOrCentre
            }
            return anchoredAway ? .topOrCentre : .other
        case .mixed:
            return .other
        }
    }

    /// The placement every line of the cue shares, as the exporter would
    /// write it; `nil` when the lines disagree.
    static func uniformPlacement(of cue: Subtitle, in track: Track) -> HorizontalPlacement? {
        let effective = track.effectivePosition(for: cue)
        func placement(_ horizontal: HorizontalPosition) -> HorizontalPlacement {
            let written = DCPHorizontal.attributes(horizontal: horizontal, alignment: effective.alignment)
            return HorizontalPlacement(anchor: Anchor(rawValue: written.halign) ?? .center,
                                       offset: round1(written.hposition))
        }
        guard let first = cue.textBlocks.first else { return placement(effective.horizontal) }
        let shared = placement(first.horizontalPosition ?? effective.horizontal)
        for block in cue.textBlocks.dropFirst()
        where placement(block.horizontalPosition ?? effective.horizontal) != shared {
            return nil
        }
        return shared
    }

    /// The exporters' base V position for a track with no export option
    /// overriding it: the track default when it is a percentage, else 8.
    static func exportBase(of track: Track) -> Double {
        if case .percentage(let percent) = track.defaultVerticalPosition {
            return max(0, min(100, percent))
        }
        return 8.0
    }

    /// The exporters' line height when the Export window's dialog has not
    /// been confirmed. No style key feeds it (`dcp_line_height` is read by no
    /// exporter).
    static let exporterLineHeight = 7.0

    /// Whether an exporter writes a line of this cue at the track base
    /// rather than at a number the line or the cue states — so that moving
    /// the track default would move the cue.
    ///
    /// Either exporter: InterOp has no rule for a teletext row and writes it
    /// at the base, where SMPTE writes the row number. Spelled out case by
    /// case so that a new kind of position has to be classified here before
    /// this compiles.
    private static func readsBase(_ cue: Subtitle, in track: Track) -> Bool {
        let cueVertical = track.effectivePosition(for: cue).vertical
        return cue.textBlocks.contains { block in
            switch block.verticalPosition ?? cueVertical {
            case .percentage, .safeArea(.center):
                return false
            case .safeArea(.bottom), .safeArea(.top), .lineShift, .row:
                return true
            }
        }
    }

    static func writableVertical(_ value: Double) -> Double {
        round1(min(50, max(1, value)))
    }

    /// One decimal, and never a negative zero (which `%.1f` prints as "-0.0").
    static func round1(_ value: Double) -> Double {
        let rounded = (value * 10).rounded() / 10
        return rounded == 0 ? 0 : rounded
    }

    static func tenths(_ value: Double) -> Int {
        Int((value * 10).rounded())
    }

    /// `max(by:)` without the question of which of two equals it returns.
    private static func firstMostFrequent<Entry>(_ entries: [Entry], count: (Entry) -> Int) -> Entry? {
        var best: Entry?
        for entry in entries where best.map({ count(entry) > count($0) }) ?? true {
            best = entry
        }
        return best
    }
}

// MARK: - What an exporter writes for a cue

extension SubtitleReformat {

    /// The two subtitle documents a DCP can carry. Their exporters share the
    /// horizontal rules and most of the vertical ones.
    enum Dialect: CaseIterable { case smpte, interop }

    /// One `<Text>` as an exporter places it.
    struct ExportedLine: Equatable {
        var valign: String
        var vposition: Double
        /// A teletext row is written by SMPTE as a whole number, not `%.1f`.
        var vpositionIsRow = false
        var halign: String
        var hposition: Double

        var vpositionText: String {
            vpositionIsRow ? String(Int(vposition)) : String(format: "%.1f", vposition)
        }
        var hpositionText: String { String(format: "%.1f", hposition) }
    }

    /// The lines of a cue as `DCPSMPTEFormat` or `DCPInterOpFormat` writes
    /// them with "as authored" placement and no export option set.
    ///
    /// A port: the exporters' `formatDCPVPosition`, `formatInteropVPosition`
    /// and their `VAlign` twins are private, and AlphaShared's public
    /// `DCPVertical.attributes` neither stacks nor writes a row the way either
    /// exporter does. It exists so the dry run can say how many cues would
    /// move without writing XML, and `SubtitleReformatTests` holds it against
    /// each real exporter's output.
    static func exportedLines(of cue: Subtitle, in track: Track, dialect: Dialect = .smpte) -> [ExportedLine] {
        let effective = track.effectivePosition(for: cue)
        let base = exportBase(of: track)
        let count = cue.textBlocks.count
        return cue.textBlocks.enumerated().map { index, block in
            // A line with its own vertical is written as a stack of one.
            let vertical = block.verticalPosition ?? effective.vertical
            let owns = block.verticalPosition != nil
            let (vposition, isRow) = exportedVPosition(vertical, index: owns ? 0 : index,
                                                       of: owns ? 1 : count, base: base, dialect: dialect)
            let horizontal = DCPHorizontal.attributes(horizontal: block.horizontalPosition ?? effective.horizontal,
                                                      alignment: effective.alignment)
            let valign: String
            switch vertical {
            case .safeArea(.top):    valign = "top"
            case .safeArea(.center): valign = "center"
            default:                 valign = "bottom"
            }
            return ExportedLine(valign: valign, vposition: vposition, vpositionIsRow: isRow,
                                halign: horizontal.halign, hposition: horizontal.hposition)
        }
    }

    private static func exportedVPosition(_ vertical: VerticalPosition, index: Int, of count: Int,
                                          base: Double, dialect: Dialect) -> (Double, isRow: Bool) {
        let lineHeight = exporterLineHeight
        // What both write for "safe area, bottom", and InterOp for everything
        // it has no rule for: only a two-line cue is stacked; three lines or
        // more are all written at the base, one on top of the other.
        let atBase = count == 2 && index == 0 ? base + lineHeight : base
        switch (vertical, dialect) {
        case (.percentage(let percent), _):
            // SMPTE refuses a `Vposition` under 1; InterOp goes down to 0.
            let floor = dialect == .smpte ? 1.0 : 0.0
            return (max(floor, min(100.0, percent + Double(count - 1 - index) * lineHeight)), false)
        case (.safeArea(.center), _):
            return ((Double(index) - Double(count - 1) / 2) * lineHeight, false)
        case (.safeArea(.top), _):
            return (base + Double(index) * lineHeight, false)
        case (.safeArea(.bottom), _):
            return (atBase, false)
        case (.row(let row), .smpte):
            return (Double(row), true)
        case (.lineShift, .smpte):
            // Never stacked: every line of the cue at the base.
            return (base, false)
        case (.row, .interop), (.lineShift, .interop):
            return (atBase, false)
        }
    }

    /// Whether a cue is written somewhere else as `now` in `will` than as
    /// `before` in `was`.
    ///
    /// "Moved" is decided on the lines an exporter would write, never on the
    /// stored fields: a cue can keep every stored value and still move (it
    /// follows the track base), or have them all rewritten and stay exactly
    /// where it was.
    private static func moved(from before: Subtitle, in was: Track, to now: Subtitle, in will: Track)
        -> (vertically: Bool, horizontally: Bool) {
        let old = exportedLines(of: before, in: was)
        let new = exportedLines(of: now, in: will)
        // The second dialect is only asked when the first sees no move: they
        // differ on a few rare shapes, and this runs for every cue each time
        // the form is drawn.
        let vertically = !sameVertical(old, new)
            || !sameVertical(exportedLines(of: before, in: was, dialect: .interop),
                             exportedLines(of: now, in: will, dialect: .interop))
        // `Halign`/`Hposition` come from the same shared function in both
        // dialects, so one answer is both.
        return (vertically, !sameHorizontal(old, new))
    }

    private static func sameVertical(_ a: [ExportedLine], _ b: [ExportedLine]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy {
            $0.valign == $1.valign && $0.vpositionIsRow == $1.vpositionIsRow
                && tenths($0.vposition) == tenths($1.vposition)
        }
    }

    private static func sameHorizontal(_ a: [ExportedLine], _ b: [ExportedLine]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy {
            $0.halign == $1.halign && tenths($0.hposition) == tenths($1.hposition)
        }
    }
}
