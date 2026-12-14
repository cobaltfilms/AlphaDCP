import SwiftUI
import AlphaSubCore
import AlphaSubVideo
import AlphaDCPKit

// MARK: - The Reformat tab
//
// Imposes one look on all the cues of a subtitle: a row per characteristic,
// each with a tick box, and one button. Asked for by Paul on 2026-11-15, with
// two conditions that shape the whole form — any characteristic can be left
// out, and the act is deliberate and off by default.
//
// ── Nothing is ticked, and there is no master switch ────────────────────────
//
// A row is imposed only when it is ticked. Pre-ticked rows would be harmless
// for a font size on one track and harmful everywhere else: a position taken
// from the majority flattens the cues raised over a burned-in credit, and one
// reel's values land on its four siblings. So every row starts unticked and
// shows what the subtitle has NOW; editing a control ticks its row, and the
// tick box alone imposes the value shown (which is how one reel's size is
// given to the others). After the button, every tick is cleared.
//
// ── Nothing here is a copy of the store ─────────────────────────────────────
//
// The view takes the model and resolves the rest in its body: the store, the
// target, the tracks, the survey, the dry run. Two recorded traps make that
// non-negotiable. A pane that holds its own copy of project state writes back
// a stale one. And a pane torn off into its own window is built ONCE — a
// `let target` would go on describing the subtitle that was selected at that
// moment, for as long as the window stays open. The ticks live on the model
// (`SubtitleReformatDraft`) for the same reason: view state does not survive a
// tab switch.
//
// ── The dry run is the form's other half ────────────────────────────────────
//
// There is no live preview, so the footer says what the button would do, row
// by row, before it is pressed — and the button stays off while that is
// nothing. A reformat that reports success and changes no package is the
// failure this feature was specified against.

struct SubtitleReformatView: View {
    @ObservedObject var model: AlphaDCPModel
    /// Observed here and nowhere else, so a tick redraws this tab and not the
    /// window.
    @ObservedObject private var draft: SubtitleReformatDraft

    /// The question on screen. Captured when the button is pressed and read
    /// back verbatim by the dialog and by the apply: in a detached window the
    /// rest of the app stays usable while it is up, and a dialog that re-read
    /// the selection would confirm one subtitle and reformat another.
    @State private var pending: PendingReformat?
    /// Separate from `pending`, so the text does not blank while the dialog
    /// animates away.
    @State private var isAsking = false

    init(model: AlphaDCPModel) {
        self.model = model
        self.draft = model.subtitleReformatDraft
    }

    var body: some View {
        if let store = model.store {
            switch model.reformatTargetResolution() {
            case .target(let target):
                if let source = store.project.subtitleSource(target.sourceID) {
                    form(context(store: store, target: target, source: source))
                } else {
                    nothingSelected
                }
            case .opaque(let name):
                ContentUnavailableView {
                    Label("Nothing to Reformat", systemImage: "lock.doc")
                } description: {
                    Text("“\(name)” is carried as a file whose cues could not be read (encrypted, or not a subtitle MXF), so there is nothing here to change.")
                }
                .padding(.top, 40)
                .frame(maxHeight: .infinity, alignment: .top)
            case .none:
                nothingSelected
            }
        }
    }

    /// The tab exists whenever the project has a subtitle with cues, so that
    /// the chip row does not move on every click. With no subtitle designated
    /// it says how to designate one.
    private var nothingSelected: some View {
        ContentUnavailableView {
            Label("No Subtitle Selected", systemImage: "captions.bubble")
        } description: {
            Text("Select a subtitle in the Assets, or a reel's subtitle in the outline, to reformat its cues.")
        }
        .padding(.top, 40)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    // MARK: What the form is about, right now

    /// Everything one pass of the body needs, derived from the store on that
    /// pass. A value, never state: it is rebuilt on every redraw and nothing
    /// holds it.
    ///
    /// Not private, and neither are the functions that word the form from it:
    /// what the tab says is tested on the real view, without a window.
    struct Context {
        let store: DCPProjectStore
        let target: SubtitleReformatTarget
        let source: DCPSubtitleSource
        let siblings: [DCPSubtitleSource]
        /// The scope in force: the wide one only while there are siblings and
        /// the target is not blocked (`SubtitleReformatDraft.scopeInForce`).
        let scope: SubtitleReformatDraft.Scope
        /// Every subtitle the button is aimed at, blocked ones included.
        let scopeIDs: [UUID]
        /// How many of those may not be reformatted and are left alone.
        let skipped: Int
        /// The subtitles in scope whose reel still ships the file their cues
        /// were read from, by name. Reformatting takes those reels over.
        let takeOverNames: [String]
        /// The other CPLs that carry a subtitle in scope, by title
        /// (`AlphaDCPModel.reformatOtherCompositionTitles`).
        let otherCPLTitles: [String]
        /// The project was made by opening a package — the only case in which
        /// Update DCP exists to be lost, and there is a package to speak of.
        let hasOpenedPackage: Bool
        let survey: SubtitleReformat.Survey
        let impact: SubtitleReformat.Impact
        let isSMPTE: Bool

        var isBlocked: Bool { target.blocker != nil }
    }

    func context(store: DCPProjectStore, target: SubtitleReformatTarget,
                 source: DCPSubtitleSource) -> Context {
        let siblings = target.siblingIDs.compactMap { store.project.subtitleSource($0) }
        let scope: SubtitleReformatDraft.Scope = siblings.isEmpty ? .track : draft.scopeInForce(for: target)
        let scopeIDs = model.reformatScopeIDs(for: target, scope: scope)
        let (reformattable, skipped) = model.reformattableTracks(among: scopeIDs)
        let tracks = reformattable.map { $0.track }

        // A blocked target still shows what it has, so the form is a read-out
        // rather than a column of defaults. Its scope is the narrow one (see
        // `scopeInForce`), so `tracks` is empty and this is its own track —
        // never its siblings' under its name.
        let shown = tracks.isEmpty
            ? [store.exportTrack(for: target.sourceID)].compactMap { $0 }
            : tracks
        // The dry run surveys the same tracks the apply will, so the band it
        // moves is the band the button moves.
        let impact = target.blocker == nil && !draft.reformat.isEmpty
            ? draft.reformat.impact(on: tracks)
            : SubtitleReformat.Impact()

        return Context(store: store, target: target, source: source,
                       siblings: siblings, scope: scope, scopeIDs: scopeIDs,
                       skipped: skipped,
                       takeOverNames: reformattable
                           .filter { $0.target.slotToTakeOver != nil }
                           .map { store.project.subtitleSource($0.target.sourceID)?.name ?? $0.track.name },
                       otherCPLTitles: model.reformatOtherCompositionTitles(for: reformattable.map { $0.target }),
                       hasOpenedPackage: store.project.sourcePackagePath != nil,
                       survey: SubtitleReformat.survey(of: shown),
                       impact: impact,
                       isSMPTE: store.project.profile.standard == .smpte)
    }

    // MARK: Form

    private func form(_ c: Context) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    header(c)

                    Text("Reformat all the cues with the settings ticked below. Settings left unticked stay exactly as they are.")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)

                    Group {
                        fontSection(c)
                        colourSection(c)
                        effectSection(c)
                        positionSection(c)
                    }
                    .disabled(c.isBlocked)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer(c)
        }
    }

    // MARK: Header

    /// Names the target first. The selection it comes from is not cleared when
    /// the operator clicks a reel or a CPL, so the subtitle being reformatted
    /// can have no highlight anywhere on screen — this line is the only place
    /// that says which one it is.
    @ViewBuilder
    private func header(_ c: Context) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: c.source.name)
                    .font(.headline)
                    .lineLimit(2)
                Text(verbatim: detail(of: c.source, in: c.store))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !c.siblings.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Apply to")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("Apply to", selection: Binding(get: { c.scope },
                                                          set: { draft.scope = $0 })) {
                        Text("This track").tag(SubtitleReformatDraft.Scope.track)
                        Text("All \(Self.count(c.siblings.count + 1)) tracks of this CPL")
                            .tag(SubtitleReformatDraft.Scope.composition)
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    // Widening the scope does not get round a subtitle that
                    // has to be left alone.
                    .disabled(c.isBlocked)

                    // Touching reels the operator is not looking at is said,
                    // by name, before anything is ticked.
                    if c.scope == .composition {
                        let names = c.siblings.map(\.name).joined(separator: ", ")
                        Text("Also changes: \(names)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(4)
                            .fixedSize(horizontal: false, vertical: true)
                        if !c.isBlocked, c.skipped > 0 {
                            warning(c.skipped == 1
                                    ? String(localized: "1 of these tracks cannot be reformatted and is left as it is.")
                                    : String(localized: "\(Self.count(c.skipped)) of these tracks cannot be reformatted and are left as they are."))
                        }
                    }
                }
            }

            if let blocker = c.target.blocker {
                warning(Self.reason(for: blocker))
                if blocker == .linkedToAlphaSub {
                    // The Assets menu offers this only for a link it is
                    // watching. A link whose archive has gone is still a
                    // link in the project, and without this button there was
                    // no way left to drop it.
                    Button("Stop Taking Corrections") {
                        model.stopEditingInAlphaSub(sourceID: c.target.sourceID)
                    }
                    .controlSize(.small)
                }
            } else {
                // Said here, where it can be read calmly, and not only inside
                // the confirmation.
                ForEach(headerNotes(c), id: \.self) { warning($0) }
            }
        }
    }

    /// What reformatting costs or reaches beyond the subtitle named above:
    /// reels taken over from the file they ship, and other CPLs that carry the
    /// same subtitles. Nothing for a blocked target — nothing changes.
    func headerNotes(_ c: Context) -> [String] {
        guard !c.isBlocked else { return [] }
        var notes: [String] = []

        // Worded from which subtitles are taken over, not from "one is": with
        // the wide scope the reel concerned can be a sibling's, and "write it
        // again" under the target's name was then about the wrong subtitle.
        // And without "the imported package": a subtitle file placed on a reel
        // from the Assets is carried the same way in a project that never
        // opened one.
        if !c.takeOverNames.isEmpty {
            var sentences: [String]
            if c.takeOverNames.count > 1 {
                let names = Self.quotedList(c.takeOverNames)
                sentences = [String(localized: "Carried as the subtitle files themselves: \(names). Reformatting makes AlphaDCP write them again from their cues.")]
            } else if c.target.slotToTakeOver != nil {
                sentences = [String(localized: "Carried as the subtitle file itself. Reformatting makes AlphaDCP write it again from its cues.")]
            } else {
                sentences = [String(localized: "“\(c.takeOverNames[0])” is carried as the subtitle file itself. Reformatting makes AlphaDCP write it again from its cues.")]
            }
            // Only where there was an Update DCP to lose.
            if c.hasOpenedPackage {
                sentences.append(String(localized: "Update DCP is then no longer offered."))
            }
            notes.append(sentences.joined(separator: " "))
        }

        // There is one track per subtitle, so the CPL made with Duplicate CPL
        // changes with this one. The tab speaks of "this CPL" everywhere else;
        // touching a CPL the operator is not looking at is said, by name,
        // before anything is ticked.
        if let sentence = Self.alsoCarried(by: c.otherCPLTitles) { notes.append(sentence) }
        return notes
    }

    /// The other CPLs a reformat reaches, for the header and the confirmation
    /// alike — one wording, so the two cannot be read as two different things.
    static func alsoCarried(by titles: [String]) -> String? {
        switch titles.count {
        case 0:
            return nil
        case 1:
            return String(localized: "Also carried by the CPL “\(titles[0])”: a reformat made here applies there too.")
        default:
            let names = quotedList(titles)
            return String(localized: "Also carried by the CPLs \(names): a reformat made here applies there too.")
        }
    }

    /// Names in a row, each in quotation marks: a track name and a CPL title
    /// have commas of their own.
    ///
    /// The marks come from the catalog, one name at a time. A sentence that
    /// names ONE track takes its marks from its own translation (« … », „…“,
    /// «…»); the lists were put together here with “ ” — or, for the tracks
    /// taken over, with none — so the French header quoted a name one way in
    /// the singular and another way in the plural, two lines apart.
    static func quotedList(_ names: [String]) -> String {
        names.map { String(localized: "“\($0)”") }.joined(separator: ", ")
    }

    private func warning(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.caption)
            .foregroundStyle(DCPPalette.warning)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// "FR · 1 243 cues · reel 2".
    func detail(of source: DCPSubtitleSource, in store: DCPProjectStore) -> String {
        let cueCount = store.track(for: source.id)?.subtitles.count ?? source.cachedCueCount
        let cues = Self.count(cueCount)
        let language = source.language.uppercased()
        var parts: [String] = []
        // A track of one cue can be selected (only none is refused), and
        // "1 cues" is wrong in every language the tab is translated into.
        switch (source.language.isEmpty, cueCount == 1) {
        case (true, true):   parts.append(String(localized: "1 cue"))
        case (true, false):  parts.append(String(localized: "\(cues) cues"))
        case (false, true):  parts.append(String(localized: "\(language) · 1 cue"))
        case (false, false): parts.append(String(localized: "\(language) · \(cues) cues"))
        }
        if let reel = source.binding.reelIndex {
            let number = "\(reel + 1)"
            parts.append(String(localized: "reel \(number)"))
        }
        return parts.joined(separator: " · ")
    }

    /// Why a subtitle is left as it is. Each says what would go wrong, because
    /// "cannot be reformatted" on its own reads as a bug.
    static func reason(for blocker: SubtitleReformatTarget.Blocker) -> String {
        switch blocker {
        case .noCues:
            return String(localized: "This subtitle has no cues in the project, so there is nothing here to change.")
        case .linkedToAlphaSub:
            return String(localized: "Linked to AlphaSUB — a save there would replace this formatting. Finish there first.")
        case .locked:
            return String(localized: "Locked in AlphaSUB. Its cues are left as they are.")
        case .imageSubtitles:
            return String(localized: "Some of its cues have no text — image subtitles, most likely. Written again from its cues the file would lose them, so it is left as it is.")
        case .feedsSeveralReels(let reels):
            return String(localized: "The imported file is carried by \(Self.count(reels)) reels. Reformatting would write one of them again and leave the others on the original file, so it is left as it is.")
        case .needsTrimming:
            return String(localized: "The reel shows only part of the imported file, or not from its start. Written again from its cues it would show other cues, or at other times, so it is left as it is.")
        }
    }

    // MARK: Font

    private func fontSection(_ c: Context) -> some View {
        let size = { draft.reformat.fontSize
            ?? Int(c.survey.size.shownValue.trimmingCharacters(in: .whitespaces)) ?? 40 }
        let bold = { draft.reformat.bold ?? Self.isBold(c.survey.weight.shownValue) }
        let aspect = { draft.reformat.aspectAdjust ?? Self.number(c.survey.aspect.shownValue) ?? 1.0 }

        let sizeTick = tick(\.fontSize, shown: size)
        let boldTick = tick(\.bold, shown: bold)
        let aspectTick = tick(\.aspectAdjust, shown: aspect)
        let sizeValue = value(\.fontSize, shown: size)

        let offersAspect = Self.offersAspect(isSMPTE: c.isSMPTE, reformat: draft.reformat)
        return section("Font", ticks: offersAspect ? [sizeTick, boldTick, aspectTick] : [sizeTick, boldTick]) {
            ReformatRow(title: "Font size", isTicked: sizeTick,
                        captions: [caption(c.survey.size, key: DCPSubtitleStyle.Key.size)]) {
                ReformatNumberField(value: Binding(get: { Double(sizeValue.wrappedValue) },
                                                   set: { sizeValue.wrappedValue = Int($0.rounded()) }),
                                    range: 8...96, step: 1, decimals: 0, label: "Font size")
            }
            ReformatRow(title: "Bold", isTicked: boldTick,
                        captions: [caption(c.survey.weight, key: DCPSubtitleStyle.Key.weight)]) {
                Toggle("Bold", isOn: value(\.bold, shown: bold))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }
            if offersAspect {
                ReformatRow(title: "Aspect", isTicked: aspectTick,
                            captions: [caption(c.survey.aspect, key: DCPSubtitleStyle.Key.aspect),
                                       String(localized: "Not shown in the viewer — check it in the exported package.")]) {
                    ReformatNumberField(value: value(\.aspectAdjust, shown: aspect) { Self.rounded($0, decimals: 2) },
                                        range: 0.5...2.0, step: 0.01, decimals: 2, label: "Aspect")
                }
                .help(String(localized: "AspectAdjust scales the glyphs horizontally. 1.00 leaves the font as designed."))
            }
        }
    }

    // MARK: Colour

    private func colourSection(_ c: Context) -> some View {
        let colour = { draft.reformat.colorAARRGGBB ?? c.survey.colour.shownValue }
        let colourTick = tick(\.colorAARRGGBB, shown: colour, clearing: \.recoloursWordsWithOwnColour)
        let own = c.survey.cuesWithOwnColouredWords

        return section("Colour", ticks: [colourTick]) {
            ReformatRow(title: "Colour", isTicked: colourTick,
                        captions: [caption(c.survey.colour, key: DCPSubtitleStyle.Key.color)]) {
                ReformatColourField(aarrggbb: value(\.colorAARRGGBB, shown: colour), label: "Colour")
            }
            // A word in a colour of its own keeps it: the exporters write a
            // run's colour whenever it is not the track's, so the track colour
            // alone never reaches it — and whoever coloured that word meant
            // to. Only offered where there is such a word.
            if own > 0 {
                dependent(isOn: $draft.reformat.recoloursWordsWithOwnColour,
                          enabled: draft.reformat.colorAARRGGBB != nil,
                          title: String(localized: "Also recolour words that have their own colour"),
                          captions: [own == 1
                                     ? String(localized: "1 cue has words in their own colour")
                                     : String(localized: "\(Self.count(own)) cues have words in their own colour")])
            }
        }
    }

    // MARK: Outline or shadow

    private func effectSection(_ c: Context) -> some View {
        let effect = { draft.reformat.effect
            ?? DCPSubtitleStyle.Effect(rawValue: c.survey.effect.shownValue.lowercased()) ?? .border }
        let effectColour = { draft.reformat.effectColorAARRGGBB ?? c.survey.effectColour.shownValue }
        let effectSize = { draft.reformat.effectSize ?? Self.number(c.survey.effectSize.shownValue) ?? 1.5 }

        let effectTick = tick(\.effect, shown: effect)
        let colourTick = tick(\.effectColorAARRGGBB, shown: effectColour)
        let sizeTick = tick(\.effectSize, shown: effectSize)

        // An InterOp package is written without Effect or EffectColor, so in
        // an InterOp project these rows change the project and not what ships.
        // They stay usable — the project can be exported as SMPTE later — and
        // say so, instead of looking as if nothing happened. Their captions
        // then stop at "Not stated": "exported as Outline" under a note that
        // says nothing is written was the panel contradicting itself.
        return section("Outline or Shadow", ticks: [effectTick, colourTick, sizeTick],
                       note: c.isSMPTE ? nil : String(localized: "Not written into an InterOp package.")) {
            ReformatRow(title: "Effect", isTicked: effectTick,
                        captions: [caption(c.survey.effect, key: DCPSubtitleStyle.Key.effect, exported: c.isSMPTE)]
                            + (draft.reformat.effect == DCPSubtitleStyle.Effect.none
                               ? [String(localized: "Not shown in the viewer — check it in the exported package.")]
                               : [])) {
                Picker("Effect", selection: value(\.effect, shown: effect)) {
                    Text("None").tag(DCPSubtitleStyle.Effect.none)
                    Text("Outline").tag(DCPSubtitleStyle.Effect.border)
                    Text("Shadow").tag(DCPSubtitleStyle.Effect.shadow)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
            }
            ReformatRow(title: "Effect colour", isTicked: colourTick,
                        captions: [caption(c.survey.effectColour, key: DCPSubtitleStyle.Key.effectColor,
                                           exported: c.isSMPTE)]) {
                ReformatColourField(aarrggbb: value(\.effectColorAARRGGBB, shown: effectColour),
                                    label: "Effect colour")
            }
            ReformatRow(title: "Thickness", isTicked: sizeTick,
                        captions: [caption(c.survey.effectSize, key: DCPSubtitleStyle.Key.effectSize,
                                           exported: c.isSMPTE)]) {
                ReformatNumberField(value: value(\.effectSize, shown: effectSize) { Self.rounded($0, decimals: 2) },
                                    range: 0.5...5, step: 0.5, decimals: 2, label: "Thickness")
            }
        }
    }

    // MARK: Position

    private func positionSection(_ c: Context) -> some View {
        // A value copied from the cue at the playhead is what an unticked row
        // shows — for the subtitles it was copied among, and nowhere else;
        // without one, where most cues are.
        let vertical = { Self.clampedVertical(draft.reformat.verticalPosition
            ?? draft.seededVertical(for: c.scopeIDs) ?? c.survey.bandPosition ?? 8.0) }
        let horizontal = { draft.reformat.horizontal ?? draft.seededHorizontal(for: c.scopeIDs)
            ?? c.survey.majorityPlacement ?? SubtitleReformat.HorizontalPlacement(anchor: .center) }

        // Unticking also lets go of the copied value, so the row is back to
        // what the subtitle has now.
        let verticalTick = tick(\.verticalPosition, shown: vertical,
                                clearing: \.movesCuesPlacedElsewhereVertically,
                                onUntick: { draft.dropSeededVertical() })
        let horizontalTick = tick(\.horizontal, shown: horizontal,
                                  clearing: \.movesCuesPlacedElsewhereHorizontally,
                                  onUntick: { draft.dropSeededHorizontal() })
        let placement = value(\.horizontal, shown: horizontal)
        // Alignment and offset are one value at export — `Hposition` is
        // measured from the `Halign` anchor — so they are one row with one
        // tick, and an offset does not survive a change of anchor: five
        // percent right of centre means nothing from the left edge.
        let anchor = Binding<SubtitleReformat.Anchor>(
            get: { placement.wrappedValue.anchor },
            set: { new in
                guard new != placement.wrappedValue.anchor else { return }
                placement.wrappedValue = SubtitleReformat.HorizontalPlacement(anchor: new)
            })
        let offset = Binding<Double>(
            get: { placement.wrappedValue.offset },
            set: { new in
                var moved = placement.wrappedValue
                moved.offset = Self.rounded(new, decimals: 1)
                placement.wrappedValue = moved
            })

        return section("Position", ticks: [verticalTick, horizontalTick]) {
            ReformatRow(title: "Vertical position", isTicked: verticalTick,
                        captions: [verticalCaption(c.survey),
                                   String(localized: "Percent up from the bottom, for the lowest line of each cue. Lines above keep the spacing the file gives them.")]) {
                ReformatNumberField(value: value(\.verticalPosition, shown: vertical) { Self.clampedVertical($0) },
                                    range: 1...50, step: 0.5, decimals: 1, suffix: "%",
                                    label: "Vertical position")
            }
            // The majority is the band; the rest were placed by hand — raised
            // over a burned-in credit, sent to the top. They stay unless this
            // says otherwise, and it says how many they are.
            if Self.offersAlsoMoveVertically(c.survey) {
                dependent(isOn: $draft.reformat.movesCuesPlacedElsewhereVertically,
                          enabled: draft.reformat.verticalPosition != nil,
                          title: Self.alsoMove(c.survey.cuesElsewhere),
                          captions: c.survey.cuesAnchoredTopOrCentre > 0
                            ? [Self.includesTopOrCentre(c.survey.cuesAnchoredTopOrCentre)]
                            : [])
            }

            ReformatRow(title: "Horizontal position", isTicked: horizontalTick,
                        captions: [horizontalCaption(c.survey),
                                   String(localized: "The offset is counted from the alignment: in from the left or the right edge, or right of the centre (negative for left). 0 is on it.")]) {
                Picker("Alignment", selection: anchor) {
                    Text("Left").tag(SubtitleReformat.Anchor.left)
                    Text("Center").tag(SubtitleReformat.Anchor.center)
                    Text("Right").tag(SubtitleReformat.Anchor.right)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
            } below: {
                HStack(spacing: 6) {
                    Text("Offset")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    ReformatNumberField(value: offset,
                                        range: horizontal().anchor == .center ? -50...50 : 0...100,
                                        step: 0.5, decimals: 1, suffix: "%", label: "Offset")
                }
            }
            if Self.offersAlsoMoveHorizontally(c.survey) {
                dependent(isOn: $draft.reformat.movesCuesPlacedElsewhereHorizontally,
                          enabled: draft.reformat.horizontal != nil,
                          title: Self.alsoMove(c.survey.cuesPlacedOtherwise),
                          captions: [])
            }

            // "A subtitle is selected" also reads as "a cue is selected": this
            // is how one cue's place is given to all the others. It fills the
            // two rows and ticks neither — choosing a value and deciding that
            // it applies stay two gestures.
            PlayheadCueButton(model: model, engine: model.playbackEngine, sourceIDs: c.scopeIDs) { found in
                // A ticked row takes the value itself; an unticked one keeps
                // it as a seed, for these subtitles only.
                var seededVertical: Double?
                var seededHorizontal: SubtitleReformat.HorizontalPlacement?
                if let vertical = found.vertical {
                    if draft.reformat.verticalPosition != nil {
                        draft.reformat.verticalPosition = Self.clampedVertical(vertical)
                    } else {
                        seededVertical = vertical
                    }
                }
                if let horizontal = found.horizontal {
                    if draft.reformat.horizontal != nil {
                        draft.reformat.horizontal = horizontal
                    } else {
                        seededHorizontal = horizontal
                    }
                }
                draft.seed(vertical: seededVertical, horizontal: seededHorizontal, for: c.scopeIDs)
            }
        }
    }

    // MARK: Which controls are on screen
    //
    // A control is hidden when it has nothing to act on — and never while its
    // value is set. The ticks outlive a change of target, of scope and of the
    // project's standard, on purpose; a tick whose box has gone from the
    // screen is a setting in force that nothing can untick, in a form whose
    // whole contract is that nothing applies unless it is visibly ticked.

    /// The Aspect row. Not offered in an InterOp project, as the Subtitle
    /// Formatting sheet does not offer it there — but the InterOp exporter
    /// does write `AspectAdjust` from `dcp_font_aspect`, so a tick made while
    /// the project was SMPTE still reaches the package and keeps its row.
    static func offersAspect(isSMPTE: Bool, reformat: SubtitleReformat) -> Bool {
        isSMPTE || reformat.aspectAdjust != nil
    }

    /// The vertical "Also move the cues placed elsewhere" box: offered
    /// whenever a cue is placed elsewhere. With none the flag has nothing to
    /// reach and hiding it is safe.
    ///
    /// Not only where there is a band. With no band at all — only top titles,
    /// or the teletext rows of an EBU STL import — "elsewhere" is every cue,
    /// and this box is the one way the tab has of moving them: hidden there
    /// until it was ticked on another subtitle, it left such a subtitle with a
    /// Vertical row that could be ticked and nothing that made it act.
    static func offersAlsoMoveVertically(_ survey: SubtitleReformat.Survey) -> Bool {
        survey.cuesElsewhere > 0
    }

    /// The horizontal one, on the same rule: with no placement most cues
    /// share, the box is what reaches them.
    static func offersAlsoMoveHorizontally(_ survey: SubtitleReformat.Survey) -> Bool {
        survey.cuesPlacedOtherwise > 0
    }

    /// Whether a ticked position reaches no cue at all: there is no band (or
    /// no placement most cues share) for it to act on, and its "Also move…"
    /// box — which is on screen, there being cues elsewhere — is not ticked.
    /// Nothing changes then, and not because the subtitles already have the
    /// setting.
    static func reachesNoCue(_ survey: SubtitleReformat.Survey, reformat: SubtitleReformat) -> Bool {
        let vertical = reformat.verticalPosition != nil
            && survey.bandPosition == nil
            && !reformat.movesCuesPlacedElsewhereVertically
            && offersAlsoMoveVertically(survey)
        let horizontal = reformat.horizontal != nil
            && survey.majorityPlacement == nil
            && !reformat.movesCuesPlacedElsewhereHorizontally
            && offersAlsoMoveHorizontally(survey)
        return vertical || horizontal
    }

    private func verticalCaption(_ survey: SubtitleReformat.Survey) -> String {
        guard let band = survey.bandPosition else {
            return String(localized: "No cue is placed from the bottom of the picture.")
        }
        let percent = Self.percent(band)
        let elsewhere = Self.count(survey.cuesElsewhere)
        return survey.cuesOnBand == 1
            ? String(localized: "1 cue at \(percent)%, \(elsewhere) elsewhere")
            : String(localized: "\(Self.count(survey.cuesOnBand)) cues at \(percent)%, \(elsewhere) elsewhere")
    }

    private func horizontalCaption(_ survey: SubtitleReformat.Survey) -> String {
        guard let majority = survey.majorityPlacement else {
            return String(localized: "The cues do not share a horizontal position.")
        }
        let place = Self.describe(majority)
        let elsewhere = Self.count(survey.cuesPlacedOtherwise)
        return survey.cuesOnMajorityPlacement == 1
            ? String(localized: "1 cue at \(place), \(elsewhere) elsewhere")
            : String(localized: "\(Self.count(survey.cuesOnMajorityPlacement)) cues at \(place), \(elsewhere) elsewhere")
    }

    private static func alsoMove(_ cues: Int) -> String {
        cues == 1
            ? String(localized: "Also move the cue placed elsewhere")
            : String(localized: "Also move the \(count(cues)) cues placed elsewhere")
    }

    /// A single forced title at the top is the ordinary case, and the plural
    /// sentence does not survive it in any of the translations.
    static func includesTopOrCentre(_ cues: Int) -> String {
        cues == 1
            ? String(localized: "This includes 1 placed at the top or the centre of the picture, which would be brought down.")
            : String(localized: "This includes \(count(cues)) placed at the top or the centre of the picture, which would be brought down.")
    }

    // MARK: Sections and rows

    /// A category. Its tick box ticks or unticks every row in it — leaving a
    /// whole category out, or putting it back, is one click instead of four —
    /// and shows a dash while only some are.
    private func section<Content: View>(_ title: LocalizedStringKey,
                                        ticks: [Binding<Bool>],
                                        note: String? = nil,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            Toggle(sources: ticks, isOn: \.self) {
                Text(title).font(.headline)
            }
            .toggleStyle(.checkbox)
            if let note {
                Text(verbatim: note)
                    .font(.caption)
                    .foregroundStyle(DCPPalette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            content()
        }
    }

    /// A box that only qualifies the row above it, so it is inert until that
    /// row is ticked.
    private func dependent(isOn: Binding<Bool>, enabled: Bool,
                           title: String, captions: [String]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Toggle(isOn: isOn) {
                Text(verbatim: title)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .toggleStyle(.checkbox)
            .disabled(!enabled)
            ForEach(captions, id: \.self) { caption in
                Text(verbatim: caption)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, ReformatRow<EmptyView, EmptyView>.indent)
            }
        }
        .padding(.leading, ReformatRow<EmptyView, EmptyView>.indent)
    }

    // MARK: Ticks and values

    /// A row's tick box. Ticking imposes the value the row is showing, as it
    /// is; unticking leaves the characteristic out, and takes the box that
    /// qualified it with it.
    private func tick<V>(_ field: WritableKeyPath<SubtitleReformat, V?>,
                         shown: @escaping () -> V,
                         clearing flag: WritableKeyPath<SubtitleReformat, Bool>? = nil,
                         onUntick: (() -> Void)? = nil) -> Binding<Bool> {
        Binding(get: { draft.reformat[keyPath: field] != nil },
                set: { ticked in
                    draft.reformat[keyPath: field] = ticked ? shown() : nil
                    if !ticked {
                        if let flag { draft.reformat[keyPath: flag] = false }
                        onUntick?()
                    }
                })
    }

    /// A row's control. Unticked, it shows the live value and writes nothing
    /// until it is given a different one — at which point the row is ticked,
    /// because changing a value is saying it should apply. A control that
    /// merely reports the value it already shows (a field losing focus, a
    /// colour well being opened) does not tick anything.
    private func value<V: Equatable>(_ field: WritableKeyPath<SubtitleReformat, V?>,
                                     shown: @escaping () -> V,
                                     normalized: @escaping (V) -> V = { $0 }) -> Binding<V> {
        Binding(get: { shown() },
                set: { new in
                    let new = normalized(new)
                    guard draft.reformat[keyPath: field] != nil || new != shown() else { return }
                    draft.reformat[keyPath: field] = new
                })
    }

    // MARK: Captions

    /// What the scope has for one style key, in the three forms it can take.
    ///
    /// "Now 42" would be untrue for a key the file does not state: the export
    /// then writes 40, the old sheet offers 42 and the viewer draws 42. The
    /// value shown for an absent key is the exporter's, and the caption says
    /// that it is not stated.
    ///
    /// - Parameter exported: whether a package of this project carries the key
    ///   at all. The outline rows of an InterOp project are not written, so
    ///   they may not quote the SMPTE exporter's fallback as what is exported.
    func caption(_ state: SubtitleReformat.StyleState, key: String, exported: Bool = true) -> String {
        switch state {
        case .stated(let value):
            return String(localized: "Now \(Self.display(value, key: key))")
        case .notStated(exportedAs: let value):
            return exported
                ? String(localized: "Not stated — exported as \(Self.display(value, key: key))")
                : String(localized: "Not stated")
        case .differs(let values):
            // One value: some tracks state it and the others leave it to the
            // exporter, which writes the same thing. "Differs between tracks:
            // 40" then lists a single value for a look that is the same
            // everywhere. Counted on the Kit's list, not on the names shown —
            // two spellings can share a name.
            if values.count == 1, let only = values.first {
                let value = Self.display(only, key: key)
                return exported
                    ? String(localized: "Stated on some tracks only — all exported as \(value)")
                    : String(localized: "Stated on some tracks only: \(value)")
            }
            let list = values.map { Self.display($0, key: key) }.joined(separator: ", ")
            return String(localized: "Differs between tracks: \(list)")
        }
    }

    /// A stored style string as the form names it. Sizes and colours are shown
    /// as the file spells them; the two that are words in the file are shown
    /// under the names the controls use.
    static func display(_ stored: String, key: String) -> String {
        switch key {
        case DCPSubtitleStyle.Key.weight:
            return isBold(stored) ? String(localized: "Bold") : String(localized: "Regular")
        case DCPSubtitleStyle.Key.effect:
            switch DCPSubtitleStyle.Effect(rawValue: stored.lowercased()) {
            case .some(.none): return String(localized: "None")
            case .border:      return String(localized: "Outline")
            case .shadow:      return String(localized: "Shadow")
            case nil:          return stored
            }
        default:
            return stored
        }
    }

    static func label(forKey key: String) -> String {
        switch key {
        case DCPSubtitleStyle.Key.size:        return String(localized: "Font size")
        case DCPSubtitleStyle.Key.weight:      return String(localized: "Bold")
        case DCPSubtitleStyle.Key.aspect:      return String(localized: "Aspect")
        case DCPSubtitleStyle.Key.color:       return String(localized: "Colour")
        case DCPSubtitleStyle.Key.effect:      return String(localized: "Effect")
        case DCPSubtitleStyle.Key.effectColor: return String(localized: "Effect colour")
        case DCPSubtitleStyle.Key.effectSize:  return String(localized: "Thickness")
        default:                               return key
        }
    }

    /// "Center", "Left 10%", "Center +5%".
    ///
    /// A catalog key, not a plain string: it is read next to "… at 8 %" in the
    /// languages that put a space before the sign, and glued together here it
    /// said "Gauche 10%" on the same line. The sign of the offset is folded
    /// into the number so the key has two arguments ("%@ %@%%").
    static func describe(_ placement: SubtitleReformat.HorizontalPlacement) -> String {
        let name: String
        switch placement.anchor {
        case .left:   name = String(localized: "Left")
        case .center: name = String(localized: "Center")
        case .right:  name = String(localized: "Right")
        }
        guard placement.offset != 0 else { return name }
        let sign = placement.anchor == .center && placement.offset > 0 ? "+" : ""
        let amount = sign + percent(placement.offset)
        return String(localized: "\(name) \(amount)%")
    }

    // MARK: Footer

    /// What the button would do, or why it cannot.
    enum FooterState: Equatable {
        case blocked
        case nothingTicked
        case justReformatted
        case alreadyApplies
        /// A position is ticked and no cue is where it acts (`reachesNoCue`).
        case reachesNoCue
        case changes([String])
    }

    func footerState(_ c: Context) -> FooterState {
        if c.isBlocked { return .blocked }
        if draft.reformat.isEmpty {
            return draft.showsOutcome(for: c.target.sourceID, revision: c.store.contentRevision)
                ? .justReformatted : .nothingTicked
        }
        if c.impact.changesNothing {
            // Two reasons for a dry run that changes nothing, and only one of
            // them is "already": a Vertical row ticked on a subtitle of top
            // titles moves none of them, and "These subtitles already have
            // these settings" was then said of cues at the top of the picture
            // about a height of 8 %.
            return Self.reachesNoCue(c.survey, reformat: draft.reformat) ? .reachesNoCue : .alreadyApplies
        }
        return .changes(Self.dryRunLines(c.impact, reformat: draft.reformat))
    }

    /// The footer's lines for a state. Static, so the wording is tested.
    ///
    /// "No setting is ticked yet." is this tab's own key: "Nothing is ticked
    /// yet." belongs to the KDM page, where the Italian says "selezionato" —
    /// and in this tab a subtitle is also SELECTED, so ticking is "spuntare"
    /// throughout.
    static func footerLines(_ state: FooterState) -> [String] {
        switch state {
        case .blocked:          return []
        case .nothingTicked:    return [String(localized: "No setting is ticked yet.")]
        case .justReformatted:  return [String(localized: "Reformatted. Undo (⌘Z) puts everything back.")]
        case .alreadyApplies:   return [String(localized: "These subtitles already have these settings.")]
        case .reachesNoCue:     return [String(localized: "No cue is placed where these settings apply. Tick “Also move…” to move the cues placed elsewhere.")]
        case .changes(let dryRun): return dryRun
        }
    }

    /// One line per ticked row that changes something.
    static func dryRunLines(_ impact: SubtitleReformat.Impact,
                            reformat: SubtitleReformat) -> [String] {
        var lines: [String] = []
        for change in impact.styleChanges {
            let row = label(forKey: change.key)
            let to = display(change.to, key: change.key)
            guard let from = change.from else {
                lines.append(String(localized: "\(row): several values → \(to)"))
                continue
            }
            // A key the file did not state is written even when the value is
            // the one the exporter would have used: stating it is the change.
            // "1.00 → 1.00" would read as a row that does nothing.
            if sameValue(from, change.to) {
                lines.append(String(localized: "\(row): stated as \(to)"))
            } else {
                lines.append(String(localized: "\(row): \(display(from, key: change.key)) → \(to)"))
            }
        }
        if reformat.recoloursWordsWithOwnColour, impact.cuesRecoloured > 0 {
            lines.append(impact.cuesRecoloured == 1
                         ? String(localized: "Words in their own colour: recoloured in 1 cue")
                         : String(localized: "Words in their own colour: recoloured in \(count(impact.cuesRecoloured)) cues"))
        }
        if let vertical = reformat.verticalPosition, impact.cuesMovedVertically > 0 {
            let row = String(localized: "Vertical position")
            let to = percent(clampedVertical(vertical))
            lines.append(impact.cuesMovedVertically == 1
                         ? String(localized: "\(row): 1 cue moves to \(to)%")
                         : String(localized: "\(row): \(count(impact.cuesMovedVertically)) cues move to \(to)%"))
        }
        if let horizontal = reformat.horizontal, impact.cuesMovedHorizontally > 0 {
            let row = String(localized: "Horizontal position")
            let to = describe(horizontal)
            lines.append(impact.cuesMovedHorizontally == 1
                         ? String(localized: "\(row): 1 cue moves to \(to)")
                         : String(localized: "\(row): \(count(impact.cuesMovedHorizontally)) cues move to \(to)"))
        }
        // The track's own default can be the only thing out of line — the
        // Subtitle Formatting sheet moves it and no cue. Something is
        // rewritten, so the button is on, and it must not be on over an empty
        // footer.
        if lines.isEmpty {
            lines.append(String(localized: "No cue moves: only the track's default position is rewritten."))
        }
        return lines
    }

    private func footer(_ c: Context) -> some View {
        let state = footerState(c)
        let lines = Self.footerLines(state)
        let canReformat: Bool
        if case .changes = state { canReformat = true } else { canReformat = false }
        // A disabled button says why, in the place people look for it.
        let reason = c.target.blocker.map(Self.reason(for:)) ?? lines.first ?? ""

        return VStack(alignment: .leading, spacing: 8) {
            if !lines.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(lines, id: \.self) { line in
                        Text(verbatim: line)
                            .font(.caption)
                            .foregroundStyle(canReformat ? .primary : .secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Button("Reformat Subtitles\u{2026}") {
                // A click on a button does not take the focus from a text
                // field. The draft already holds what was typed (the number
                // fields write through), so the question is worded from it
                // here and now; ending the edit only makes a field that was
                // showing "200", or nothing, show the value in force behind
                // the dialog.
                NSApp.keyWindow?.makeFirstResponder(nil)
                pending = pendingReformat(c)
                isAsking = pending != nil
            }
            .disabled(!canReformat)
            .help(canReformat ? "" : reason)
            // Named outcomes and a plain Cancel, as the marker editor's bulk
            // actions ask. Not `.destructive`: the app keeps that for removal,
            // and this can be undone.
            .confirmationDialog(Text(verbatim: pending?.title ?? ""),
                                isPresented: $isAsking,
                                titleVisibility: .visible,
                                presenting: pending) { asked in
                Button(asked.takesOverAFile
                       ? String(localized: "Reformat and Write Again")
                       : String(localized: "Reformat")) {
                    model.reformatSubtitles(asked.reformat, sourceIDs: asked.sourceIDs,
                                            confirmed: asked.confirmed)
                }
                Button("Cancel", role: .cancel) {}
            } message: { asked in
                Text(verbatim: asked.message)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: The question

    /// The confirmation, worded from the plan the apply will follow — the
    /// tracks that change, not the tracks in scope: a reel the reformat leaves
    /// as it is is neither counted nor taken over.
    ///
    /// It opens with the dry run itself, the lines the footer was showing.
    /// The dialog is the consent, and "1 243 cues are rewritten with the
    /// ticked settings" named no value at all and counted every cue of the
    /// track: over a footer that said "1 206 cues move to 8%" it read as the
    /// 37 cues raised by hand being moved too — the very thing left unticked.
    func pendingReformat(_ c: Context) -> PendingReformat? {
        let reformat = draft.reformat
        let plan = model.reformatPlan(reformat, sourceIDs: c.scopeIDs)
        // Taken with the plan, in the same pass: it is what the apply holds
        // its own plan against when the operator answers.
        guard !plan.entries.isEmpty,
              let confirmed = model.reformatConfirmation(for: plan) else { return nil }

        let title = plan.entries.count == 1
            ? String(localized: "Reformat “\(plan.entries[0].name)”?")
            : String(localized: "Reformat \(Self.count(plan.entries.count)) subtitle tracks?")

        // Over the tracks the plan was made from, with the settings captured
        // above — not `c.impact`, which is the last redraw's.
        let tracks = model.reformattableTracks(among: c.scopeIDs).tracks.map { $0.track }
        let dryRun = Self.dryRunLines(reformat.impact(on: tracks), reformat: reformat)

        var untouched = [String(localized: "Timing and text are not touched.")]
        let apart = model.reformatOutliersMoved(reformat, sourceIDs: c.scopeIDs)
        if apart > 0 {
            untouched.append(apart == 1
                ? String(localized: "1 cue placed apart from the others moves with them.")
                : String(localized: "\(Self.count(apart)) cues placed apart from the others move with them."))
        }
        var paragraphs = [dryRun.joined(separator: "\n"), untouched.joined(separator: " ")]

        // Named or counted from the plan: under "Reformat 5 subtitle tracks?"
        // a singular "this subtitle" said neither which nor how many. And the
        // package is only spoken of where one was opened — a subtitle file
        // placed on a reel from the Assets is taken over the same way in a
        // project that has no package and never had an Update DCP.
        let taken = plan.entries.filter { $0.target.slotToTakeOver != nil }
        if !taken.isEmpty {
            var sentences = [taken.count == 1
                ? String(localized: "AlphaDCP will write “\(taken[0].name)” again from its cues instead of carrying its file as it is.")
                : String(localized: "AlphaDCP will write \(Self.count(taken.count)) of these subtitles again from their cues instead of carrying their files as they are."),
                String(localized: "Only what AlphaDCP reads is written back: text, timing, position, italics, bold, underline and colours — not fades, 3D depth, ruby or the file's own font.")]
            if c.hasOpenedPackage {
                sentences.append(String(localized: "Update DCP will no longer be offered. The package you opened is not changed."))
            }
            paragraphs.append(sentences.joined(separator: " "))
        }

        // Over the tracks that change, like the rest of the dialog. The apply
        // compares whole targets, so a CPL that comes to carry one of them
        // while this is on screen is refused rather than changed unannounced.
        if let sentence = Self.alsoCarried(by: model.reformatOtherCompositionTitles(for: plan.entries.map(\.target))) {
            paragraphs.append(sentence)
        }
        paragraphs.append(String(localized: "It can be undone."))

        return PendingReformat(reformat: reformat, sourceIDs: c.scopeIDs,
                               confirmed: confirmed,
                               title: title,
                               message: paragraphs.joined(separator: "\n\n"),
                               takesOverAFile: !taken.isEmpty)
    }

    // MARK: Small conversions

    /// Counts as text, grouped for the locale. As text because an interpolated
    /// Int makes the runtime key "%lld" while the catalog's is "%@".
    static func count(_ value: Int) -> String { value.formatted() }

    /// "8", "8.5" — one decimal at most, with a point: this is the number the
    /// XML will carry, and a comma locale must not show "8,5" for it.
    static func percent(_ value: Double) -> String {
        let tenths = Self.rounded(value, decimals: 1)
        return tenths == tenths.rounded() ? String(Int(tenths)) : String(format: "%.1f", tenths)
    }

    static func rounded(_ value: Double, decimals: Int) -> Double {
        let scale = pow(10, Double(decimals))
        return (value * scale).rounded() / scale
    }

    /// The range the Vertical field can state, which is the range the Kit
    /// writes (see `SubtitleReformat.verticalPosition`).
    static func clampedVertical(_ value: Double) -> Double {
        rounded(min(50, max(1, value)), decimals: 1)
    }

    static func number(_ stored: String) -> Double? {
        Double(stored.trimmingCharacters(in: .whitespaces))
    }

    static func isBold(_ stored: String) -> Bool {
        stored.trimmingCharacters(in: .whitespaces).lowercased() == "bold"
    }

    /// Whether two stored style strings say the same thing: "1.5" and "1.50"
    /// do, and so do "Border" and "border".
    static func sameValue(_ a: String, _ b: String) -> Bool {
        if let x = number(a), let y = number(b) { return x == y }
        return a.trimmingCharacters(in: .whitespaces).lowercased()
            == b.trimmingCharacters(in: .whitespaces).lowercased()
    }
}

// MARK: - The question, as asked

/// A reformat waiting for its confirmation: the settings, the subtitles and
/// the plan it was worded from, exactly as they were when the button was
/// pressed.
struct PendingReformat: Identifiable, Equatable {
    let id = UUID()
    var reformat: SubtitleReformat
    var sourceIDs: [UUID]
    /// What the title, the dry run, the take-over and the other CPLs named
    /// below were worded from. The apply plans again when the operator
    /// answers and does nothing if that plan is another one — cues, tracks
    /// that change, reels taken over, CPLs that carry them.
    var confirmed: SubtitleReformatConfirmation
    var title: String
    var message: String
    /// A reel stops carrying its subtitle file — the confirming button says so.
    var takesOverAFile: Bool
}

// MARK: - One row

/// A characteristic: tick box and name, its control, and what the subtitle has
/// now underneath.
///
/// Laid out for the inspector's 280 pt, not transplanted from the 520 pt
/// sheet: name and control share a line while they fit, and the control drops
/// under the name when a translation makes them too long, instead of being
/// squeezed into an ellipsis.
private struct ReformatRow<Control: View, Below: View>: View {
    /// The width of a checkbox and its gap: what lines a caption up under the
    /// row's name.
    static var indent: CGFloat { 20 }

    let title: LocalizedStringKey
    @Binding var isTicked: Bool
    var captions: [String] = []
    @ViewBuilder var control: Control
    /// A second line of controls belonging to the same tick.
    @ViewBuilder var below: Below

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    name.fixedSize()
                    Spacer(minLength: 4)
                    control
                }
                VStack(alignment: .leading, spacing: 4) {
                    name
                    control.padding(.leading, Self.indent)
                }
            }
            below.padding(.leading, Self.indent)
            ForEach(captions, id: \.self) { caption in
                Text(verbatim: caption)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, Self.indent)
            }
        }
    }

    private var name: some View {
        Toggle(isOn: $isTicked) {
            Text(title).font(.callout)
        }
        .toggleStyle(.checkbox)
    }
}

extension ReformatRow where Below == EmptyView {
    init(title: LocalizedStringKey, isTicked: Binding<Bool>, captions: [String] = [],
         @ViewBuilder control: () -> Control) {
        self.init(title: title, isTicked: isTicked, captions: captions,
                  control: control, below: { EmptyView() })
    }
}

// MARK: - A number

/// What a number field's text stands for.
///
/// Out of the view so that it can be tested, and because it is the whole rule
/// of the field: the draft holds what the text stands for at every keystroke.
enum ReformatNumberEntry {
    /// The value `text` states — inside `range`, to `decimals` places, which
    /// is what the row keeps — or nil while it is not a number ("", "1e").
    /// A comma is accepted, so a comma-locale keyboard can type "7,5".
    static func value(typed text: String, in range: ClosedRange<Double>, decimals: Int) -> Double? {
        guard let parsed = Double(text.trimmingCharacters(in: .whitespaces)
                                      .replacingOccurrences(of: ",", with: ".")),
              parsed.isFinite else { return nil }
        let scale = pow(10, Double(decimals))
        return (min(range.upperBound, max(range.lowerBound, parsed)) * scale).rounded() / scale
    }

    /// Fixed decimals and a point: what the XML will carry, not what the
    /// locale would print.
    static func text(for value: Double, decimals: Int) -> String {
        String(format: "%.\(decimals)f", value)
    }
}

/// A typeable number with its stepper.
///
/// Not the sheet's `NumberFieldStepper`: that one writes its value back every
/// time the field loses focus, which is harmless in a sheet and here would
/// tick a row because someone tabbed through it.
///
/// This one writes on every keystroke that makes a number, and never on
/// losing focus. It used to keep the typed text to itself until Return or a
/// focus change — and a click on a button is neither. "12" typed over a
/// ticked 8, then "Reformat Subtitles…": the cues went to 8 under a field
/// that said 12; typed into an unticked row, nothing was ticked and the button
/// stayed off. And the write that came with the NEXT focus loss ticked the row
/// again, just after the apply had cleared every tick. So the draft follows
/// the text, and leaving the field only tidies what it shows.
private struct ReformatNumberField: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let decimals: Int
    var suffix: String?
    let label: LocalizedStringKey

    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 3) {
            TextField("", text: Binding(get: { text }, set: typed))
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .font(.system(.caption, design: .monospaced))
                .frame(width: 50)
                .focused($focused)
                .onSubmit(tidy)
                .onChange(of: focused) { _, isFocused in
                    if !isFocused { tidy() }
                }
                .accessibilityLabel(Text(label))
            if let suffix {
                Text(verbatim: suffix)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Stepper(value: $value, in: range, step: step) { Text(label) }
                .labelsHidden()
        }
        .onAppear { text = ReformatNumberEntry.text(for: value, decimals: decimals) }
        .onChange(of: value) { _, new in
            // Follow the stepper, the survey, an apply that cleared the tick
            // and a change of target — but not over something half typed:
            // "12" and "12." both stand for the 12 that has just been written
            // and are left as they were typed.
            if stated != new { text = ReformatNumberEntry.text(for: new, decimals: decimals) }
        }
    }

    /// What the text on screen stands for.
    private var stated: Double? {
        ReformatNumberEntry.value(typed: text, in: range, decimals: decimals)
    }

    private func typed(_ new: String) {
        // The field also reports the text it already shows — on taking and
        // on losing the focus. That is not typing, and it writes nothing.
        guard new != text else { return }
        text = new
        // Text that is not a number yet leaves the value where it was. A
        // number equal to the one shown writes nothing either: the row's
        // binding does not tick a row for the value it already shows.
        if let stated = ReformatNumberEntry.value(typed: new, in: range, decimals: decimals),
           stated != value {
            value = stated
        }
    }

    /// Return, or the focus leaving: show the value in force, in the field's
    /// own format. Never a write — that write is what ticked a row behind the
    /// operator's back.
    private func tidy() {
        text = ReformatNumberEntry.text(for: value, decimals: decimals)
    }
}

// MARK: - A colour

/// A colour well and the AARRGGBB it stands for, read-only as in the Subtitle
/// Formatting sheet. Conversion goes through `DCPExportColor` only — DCP hex
/// is alpha FIRST.
private struct ReformatColourField: View {
    @Binding var aarrggbb: String
    let label: LocalizedStringKey

    var body: some View {
        HStack(spacing: 6) {
            Text(verbatim: aarrggbb)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
            ColorPicker(label,
                        selection: Binding(
                            get: { DCPExportColor.swiftUIColor(fromAARRGGBB: aarrggbb) },
                            set: { aarrggbb = DCPExportColor.aarrggbb(from: $0) }),
                        supportsOpacity: false)
                .labelsHidden()
                .frame(width: 44)
        }
    }
}

// MARK: - The cue at the playhead

/// Its own view because it is the one part of the tab that depends on the
/// playhead. `AlphaDCPModel` does not republish the engine, so a button in the
/// form itself would be enabled or not according to where the playhead was
/// when the form was last drawn — the frozen-view fault this app has reported
/// three times. Observing the engine here redraws one button per tick instead
/// of the form.
private struct PlayheadCueButton: View {
    let model: AlphaDCPModel
    @ObservedObject var engine: PlaybackEngine
    let sourceIDs: [UUID]
    let onUse: ((vertical: Double?, horizontal: SubtitleReformat.HorizontalPlacement?)) -> Void

    var body: some View {
        let found = model.cuePlacementAtPlayhead(among: sourceIDs)
        let usable = found.map { $0.vertical != nil || $0.horizontal != nil } ?? false
        Button("Use the Cue at the Playhead") {
            // Read again at the click: the answer drawn can be a tick old.
            if let now = model.cuePlacementAtPlayhead(among: sourceIDs) { onUse(now) }
        }
        .controlSize(.small)
        .disabled(!usable)
        .help(help(found: found != nil, usable: usable))
    }

    private func help(found: Bool, usable: Bool) -> String {
        if usable {
            return String(localized: "Copies where the cue on screen is placed into the two rows above, without ticking them.")
        }
        return found
            ? String(localized: "The cue on screen is not placed from the bottom of the picture, and its lines are not placed alike: it has no position to copy.")
            : String(localized: "No cue of this subtitle is on screen at the playhead.")
    }
}
