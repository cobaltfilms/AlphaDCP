import Foundation
import AlphaSubCore
import AlphaDCPKit

// MARK: - Reformat: the model's half
//
// The Reformat tab imposes a look on subtitles that already have one. The
// rules — what "the band" is, what a tick writes, which reel may be taken over
// — are Kit's (`SubtitleReformat`, `SubtitleReformatTarget`). What is here is
// only what needs the model: which subtitle the tab is about, the ticks the
// operator has made so far, and the one mutation, as one undo step.
//
// Nothing is stored in the project and nothing is applied at export. Ticking
// boxes is not an edit; only a reformat that changes something is.

// MARK: The ticks

/// What the operator has ticked in the Reformat tab, and with which values.
///
/// On the model rather than in the view's `@State`, for the reason `naming`
/// is: the inspector builds only the tab that is showing, and tearing a tab
/// off builds a new tree, so view state is lost on every tab switch and every
/// detach. Ten ticked rows gone because someone looked at the Subtitles tab is
/// how a form teaches people not to trust it.
///
/// Its own object rather than `@Published` on the model, so a tick redraws the
/// Reformat tab and not the whole window.
///
/// A `nil` characteristic is an unticked row. Nothing here is a copy of the
/// store: an unticked row's control shows the live survey, computed in the
/// view's body, and ticking copies that value in at that moment.
@MainActor
final class SubtitleReformatDraft: ObservableObject {

    enum Scope: Hashable {
        /// The target alone.
        case track
        /// The target and the other tracks of its CPL in the same language —
        /// the reels of one subtitle.
        case composition
    }

    @Published var reformat = SubtitleReformat() {
        // "Reformatted" is about the last press of the button. Once the
        // operator starts ticking again it is the next one being prepared.
        didSet { if !reformat.isEmpty, lastOutcome != nil { lastOutcome = nil } }
    }
    /// Narrow by default: the wide variant touches reels the operator is not
    /// looking at, and is chosen, not assumed.
    @Published var scope: Scope = .track

    /// The scope in force for `target`: the wide one only while it has
    /// siblings and may itself be reformatted.
    ///
    /// The choice outlives a change of target on purpose, and a blocked target
    /// is a read-out of itself. With the wide scope left on, the form surveyed
    /// its unblocked siblings under its name — "Now 42" for a reel that has 38
    /// — and the picker, disabled for a blocked target, could not be narrowed.
    /// Narrowed here and not written back: the choice returns with the next
    /// subtitle that can be reformatted.
    func scopeInForce(for target: SubtitleReformatTarget) -> Scope {
        target.siblingIDs.isEmpty || target.blocker != nil ? .track : scope
    }

    /// A position taken from a cue with "Use the Cue at the Playhead", for a
    /// row that is not ticked. It is what the row's control then shows, and
    /// what ticking the row imposes — the button fills the fields, it does not
    /// decide that they apply.
    ///
    /// Read through `seededVertical(for:)` and `seededHorizontal(for:)` only:
    /// a seed is one cue's place among the subtitles it was copied for.
    @Published private var verticalSeed: Double?
    @Published private var horizontalSeed: SubtitleReformat.HorizontalPlacement?
    /// The subtitles the seed was copied for. The ticks survive a change of
    /// target because they are on screen, ticked, and in the dry run; a seed
    /// is on no tick box, and left in force it made an unticked row show
    /// another subtitle's cue position over a caption that gave this one's.
    private var seedScopeIDs: Set<UUID> = []

    /// Keep where the cue at the playhead is, for the unticked rows of these
    /// subtitles. A nil leaves that row's seed as it is: the cue had no such
    /// position to copy, or the row is ticked and took the value itself.
    func seed(vertical: Double?, horizontal: SubtitleReformat.HorizontalPlacement?,
              for scopeIDs: [UUID]) {
        let scope = Set(scopeIDs)
        if seedScopeIDs != scope {
            // Taken for other subtitles: neither half may come back to life
            // because this cue only had the other one to give.
            verticalSeed = nil
            horizontalSeed = nil
            seedScopeIDs = scope
        }
        if let vertical { verticalSeed = vertical }
        if let horizontal { horizontalSeed = horizontal }
    }

    /// What an unticked Vertical row shows instead of the survey — only for
    /// the subtitles the cue was copied among.
    func seededVertical(for scopeIDs: [UUID]) -> Double? {
        seedScopeIDs == Set(scopeIDs) ? verticalSeed : nil
    }

    func seededHorizontal(for scopeIDs: [UUID]) -> SubtitleReformat.HorizontalPlacement? {
        seedScopeIDs == Set(scopeIDs) ? horizontalSeed : nil
    }

    /// Unticking a row is the way back to what the subtitle has now: the
    /// copied value goes with the tick, or the row would return to it forever.
    func dropSeededVertical() { verticalSeed = nil }
    func dropSeededHorizontal() { horizontalSeed = nil }

    /// The last reformat that changed something, for the footer's "Reformatted"
    /// line.
    @Published var lastOutcome: SubtitleReformatOutcome?
    /// The subtitles that reformat was aimed at — changed by it or not — and
    /// the cue content it left behind. The line is only true while both still
    /// hold: after an undo, or on another subtitle, "Undo puts everything
    /// back" would be about something else.
    private var lastOutcomeSourceIDs: Set<UUID> = []
    private var lastOutcomeRevision: Int?

    /// A successful apply: every tick is cleared (the act is deliberate each
    /// time), the scope stays where the operator put it.
    ///
    /// - Parameter sourceIDs: every subtitle the reformat was aimed at, not
    ///   only the ones it changed. With "All 3 tracks" and the track in the
    ///   header already at the size imposed, the other two were rewritten and
    ///   the footer under the first went straight to "No setting is ticked
    ///   yet.",
    ///   with no word that anything happened or could be undone.
    func recordApplied(_ outcome: SubtitleReformatOutcome, sourceIDs: [UUID], revision: Int) {
        reformat = SubtitleReformat()
        verticalSeed = nil
        horizontalSeed = nil
        seedScopeIDs = []
        lastOutcomeSourceIDs = Set(sourceIDs)
        lastOutcomeRevision = revision
        lastOutcome = outcome
    }

    /// Whether the footer may still say "Reformatted" about this subtitle.
    func showsOutcome(for sourceID: UUID, revision: Int) -> Bool {
        lastOutcome != nil && lastOutcomeRevision == revision
            && lastOutcomeSourceIDs.contains(sourceID)
    }

    /// A new project: nothing ticked for the previous one applies to it.
    func reset() {
        reformat = SubtitleReformat()
        scope = .track
        verticalSeed = nil
        horizontalSeed = nil
        seedScopeIDs = []
        lastOutcome = nil
        lastOutcomeSourceIDs = []
        lastOutcomeRevision = nil
    }
}

/// What one reformat did.
struct SubtitleReformatOutcome: Equatable {
    /// Tracks actually rewritten — never one the reformat left as it was.
    var tracksChanged: Int
    /// Every cue of those tracks — the size of what was rewritten, NOT a count
    /// of cues that came out different. A font size changes how every cue of
    /// a track looks without altering one stored cue, and a position leaves
    /// the cues placed by hand where they are; neither is this number, so it
    /// is not put in front of the operator (the dry run's own counts are).
    var cuesChanged: Int
    /// Reels that were shipping the imported file and are now written from
    /// the cues.
    var slotsTakenOver: Int
    /// Subtitles asked for and left alone: linked, locked, not safe to take
    /// over, or without cues.
    var skipped: Int
}

// MARK: The plan

/// One track a reformat would rewrite.
struct SubtitleReformatPlanEntry {
    var target: SubtitleReformatTarget
    var name: String
    /// The track as the exporter sees it today.
    var before: Track
    var after: Track
}

/// What a reformat would do to a set of subtitles, worked out without touching
/// anything. The tab's dry run, the confirmation and the apply all read the
/// same plan, so the button cannot promise one thing and do another.
struct SubtitleReformatPlan {
    /// Only the tracks that change.
    var entries: [SubtitleReformatPlanEntry] = []
    /// Subtitles left alone because they may not be reformatted.
    var skipped = 0
    /// Every subtitle the survey was taken over — the ones that may be
    /// reformatted, changed by it or not — in the order they were asked for.
    /// The band is pooled over these, so one joining or leaving changes what
    /// the others are moved to.
    var surveyedSourceIDs: [UUID] = []

    var cuesInChangedTracks: Int { entries.reduce(0) { $0 + $1.before.subtitles.count } }
    /// Reels the apply would take over from the imported file.
    var slotsToTakeOver: Int { entries.filter { $0.target.slotToTakeOver != nil }.count }
}

/// What a confirmation was worded from: the plan the operator said yes to,
/// reduced to what can be compared with the plan made when they say it.
///
/// The question stays on screen for as long as the operator likes, and from a
/// detached panel the rest of the app stays usable meanwhile. The apply plans
/// again from the store as it is then — it has to, the tracks may have moved —
/// so without this the "yes" was given to one plan and carried out on another:
/// a subtitle file dropped on the reel in that time was taken over under a
/// button that read plain "Reformat", a sibling unlinked from AlphaSUB was
/// rewritten under a title that counted one track fewer.
///
/// A plan is a function of the ticks, the cue content and how each subtitle
/// is resolved, so those are what is kept. The cue content alone
/// (`contentRevision`) sees none of the structure: reels, links and CPLs live
/// in the project, which that counter does not watch.
struct SubtitleReformatConfirmation: Equatable {
    /// `DCPProjectStore.contentRevision` — every track's cues and, since a
    /// style is only ever written together with its track, every look.
    var revision: Int
    /// The subtitles the band was pooled over (`SubtitleReformatPlan.surveyedSourceIDs`).
    var surveyedSourceIDs: [UUID]
    /// The tracks that change, in plan order, each as it was resolved: how it
    /// is carried, the reel to take over, the CPLs that carry it. Whole
    /// targets rather than the two or three facts the dialog words today, so
    /// that whatever the target learns next and the dialog comes to say is
    /// held to the same test without anyone remembering to add it here.
    var changing: [SubtitleReformatTarget]
}

extension AlphaDCPModel {

    // MARK: Which subtitle

    /// The reformat target for one source, as the Kit resolves it, with the
    /// model's own knowledge of the AlphaSUB link folded in.
    ///
    /// The Kit reads the link the project stores. `linkedSubtitles` is the set
    /// of links being watched right now, and it is the one `absorbHandoffEdits`
    /// acts on — the two are kept in step, but a reformat that an AlphaSUB save
    /// then silently replaces is exactly the failure to rule out, so either is
    /// enough to leave the subtitle alone.
    func reformatTarget(for sourceID: UUID) -> SubtitleReformatTarget? {
        guard let store,
              var target = SubtitleReformatTarget.target(for: sourceID, store: store)
        else { return nil }
        if linkedSubtitles.contains(sourceID), target.blocker != .noCues {
            target.blocker = .linkedToAlphaSub
        }
        return target
    }

    /// What the Reformat tab is about.
    ///
    /// The Assets / outline selection when it designates a subtitle — a
    /// source, a subtitle file with cues, or a subtitle file without
    /// (`.opaque`, which the tab explains rather than hides). Otherwise the
    /// track the Subtitles tab is showing: in the app's French a cue is a
    /// « sous-titre », so "a subtitle is selected" is also what someone
    /// reading cues in the tab next door believes they have done. Otherwise
    /// nothing.
    ///
    /// Resolved from the model at the moment it is asked, never held: the
    /// selection is not cleared when the operator clicks a reel or a CPL, and
    /// a detached panel's captured values are frozen at the moment it was torn
    /// off.
    func reformatTargetResolution() -> SubtitleReformatTarget.Resolution {
        reformatTargetResolution(selecting: selectedBinItemID)
    }

    /// What the Reformat tab would be about with `selectedID` selected in
    /// the Assets — asked before a click on a clip changes the selection.
    func reformatTargetResolution(selecting selectedID: UUID?) -> SubtitleReformatTarget.Resolution {
        guard let store else { return .none }
        let selected = SubtitleReformatTarget.resolution(
            selectedID: selectedID, store: store,
            preferredCompositionID: selectedComposition?.uuid)
        switch selected {
        case .target(let target):
            return reformatTarget(for: target.sourceID).map { .target($0) } ?? selected
        case .opaque:
            return selected
        case .none:
            break
        }
        if let inspected = inspectedSubtitleSourceID,
           let target = reformatTarget(for: inspected) {
            return .target(target)
        }
        return .none
    }

    /// The subtitles "Apply to" reaches: the target, and with the wide scope
    /// every sibling — blocked ones included. They are skipped at apply and
    /// counted, so the tab can say how many are left as they are instead of
    /// quietly offering a shorter list.
    func reformatScopeIDs(for target: SubtitleReformatTarget,
                          scope: SubtitleReformatDraft.Scope) -> [UUID] {
        switch scope {
        case .track:       return [target.sourceID]
        case .composition: return [target.sourceID] + target.siblingIDs
        }
    }

    /// Whether picking `id` in the Assets or the outline leaves the inspector
    /// on Reformat instead of sending it to Inspect.
    ///
    /// Reformat acts on the selected subtitle, so picking another one there is
    /// choosing its next target, not asking "what is this?". A picture or a
    /// sound still asks that, and still gets the answer. Nothing ever switches
    /// TO Reformat by itself — this only decides whether to stay.
    nonisolated static func inspectorStaysOnReformat(showingReformat: Bool,
                                                     selecting id: UUID?,
                                                     in store: DCPProjectStore?,
                                                     preferredCompositionID: UUID? = nil) -> Bool {
        guard showingReformat, let store else { return false }
        return SubtitleReformatTarget.resolution(
            selectedID: id, store: store,
            preferredCompositionID: preferredCompositionID) != .none
    }

    // MARK: The dry run

    /// The subtitles of `sourceIDs` that may be reformatted, each with the
    /// track the exporter would write today.
    ///
    /// `exportTrack`, not the stored track: `updateTrack` re-derives the whole
    /// style from the track it is given, so starting from anything but the
    /// exporter's view could drop a style key the reformat never ticked.
    func reformattableTracks(among sourceIDs: [UUID])
        -> (tracks: [(target: SubtitleReformatTarget, track: Track)], skipped: Int) {
        guard let store else { return ([], sourceIDs.count) }
        var tracks: [(target: SubtitleReformatTarget, track: Track)] = []
        var skipped = 0
        var seen = Set<UUID>()
        for id in sourceIDs where seen.insert(id).inserted {
            guard let target = reformatTarget(for: id), target.blocker == nil,
                  let track = store.exportTrack(for: id) else {
                skipped += 1
                continue
            }
            tracks.append((target, track))
        }
        return (tracks, skipped)
    }

    /// What `reformat` would rewrite among `sourceIDs`. Pure: reads the store,
    /// changes nothing.
    ///
    /// The survey is taken over every subtitle that may be reformatted, not
    /// over each alone — the band is the film's, and a reel whose only cues
    /// are a raised credit must not be pulled down as "the majority here".
    func reformatPlan(_ reformat: SubtitleReformat, sourceIDs: [UUID]) -> SubtitleReformatPlan {
        let (tracks, skipped) = reformattableTracks(among: sourceIDs)
        var plan = SubtitleReformatPlan(skipped: skipped,
                                        surveyedSourceIDs: tracks.map { $0.target.sourceID })
        guard !reformat.isEmpty, !tracks.isEmpty else { return plan }
        let survey = SubtitleReformat.survey(of: tracks.map { $0.track })
        for (target, before) in tracks {
            let after = reformat.applying(to: before, reference: survey)
            // `Track` is not Equatable; these two are all a reformat can alter.
            guard after.subtitles != before.subtitles || after.metadata != before.metadata
            else { continue }
            let name = store?.project.subtitleSource(target.sourceID)?.name ?? before.name
            plan.entries.append(SubtitleReformatPlanEntry(target: target, name: name,
                                                          before: before, after: after))
        }
        return plan
    }

    /// How many cues move only because an "also move the cues placed
    /// elsewhere" box is ticked — the cues an author placed by hand, which the
    /// confirmation names separately.
    ///
    /// Counted by Kit, on the lines the exporters write: the cues written
    /// somewhere else with the boxes than without them. Comparing the stored
    /// cues here counted every cue of a track whose default has to stay put
    /// without the boxes (it holds a top title, say) and may follow with them.
    func reformatOutliersMoved(_ reformat: SubtitleReformat, sourceIDs: [UUID]) -> Int {
        reformat.cuesPlacedElsewhereMoved(in: reformattableTracks(among: sourceIDs).tracks.map { $0.track })
    }

    // MARK: What the question was about

    /// What a confirmation worded from `plan` is agreeing to. Taken in the
    /// same pass as the plan — the dialog builds both when the button is
    /// pressed — and handed back to `reformatSubtitles(_:sourceIDs:confirmed:)`
    /// when the operator answers.
    func reformatConfirmation(for plan: SubtitleReformatPlan) -> SubtitleReformatConfirmation? {
        guard let store else { return nil }
        return SubtitleReformatConfirmation(revision: store.contentRevision,
                                            surveyedSourceIDs: plan.surveyedSourceIDs,
                                            changing: plan.entries.map(\.target))
    }

    /// The titles of the CPLs, other than the one on screen, that carry any of
    /// these subtitles — in the project's CPL order.
    ///
    /// The tab speaks of "this CPL", and there is one track per source: after
    /// Duplicate CPL the variant and the original carry the same subtitles, so
    /// a position changed for one is changed for both. Nothing refuses that —
    /// it is the multi-version workflow — but the other CPL has to be named
    /// before the operator agrees, or the original leaves with a position
    /// nobody chose for it.
    ///
    /// "Other than the one on screen" only when the one on screen carries them
    /// too. A subtitle picked in the Assets while another CPL is showing is
    /// carried by CPLs that are all "other": with several, every one is named;
    /// with one, there is no second CPL to disclose and nothing is returned.
    func reformatOtherCompositionTitles(for targets: [SubtitleReformatTarget]) -> [String] {
        guard let store else { return [] }
        var carrying = Set(targets.flatMap(\.carriedByCompositionIDs))
        if let onScreen = selectedComposition?.uuid, carrying.contains(onScreen) {
            carrying.remove(onScreen)
        } else if carrying.count < 2 {
            return []
        }
        return store.project.compositions.filter { carrying.contains($0.uuid) }.map(\.title)
    }

    // MARK: The act

    /// Reformat the cues and the look of these subtitles, once, as one undo
    /// step. Returns nil when nothing was done.
    ///
    /// - Parameter confirmed: what the confirmation was asked about
    ///   (`reformatConfirmation(for:)`), when there was one. The question
    ///   stays on screen for as long as the operator likes, and in a detached
    ///   panel the rest of the app stays usable meanwhile. If what would be
    ///   done now is not what they agreed to — the cues changed (an AlphaSUB
    ///   save, an undo), a track joined or left the ones that change, a reel
    ///   would be taken over that was not, another CPL came to carry the
    ///   subtitle — nothing is done and they are told.
    @discardableResult
    func reformatSubtitles(_ reformat: SubtitleReformat, sourceIDs: [UUID],
                           confirmed: SubtitleReformatConfirmation? = nil) -> SubtitleReformatOutcome? {
        guard let store, !reformat.isEmpty, !sourceIDs.isEmpty else { return nil }

        // Planned before anything is touched. `snapshotForUndo` clears the
        // redo stack and `markDirty` is unconditional, so a reformat that
        // turns out to change nothing must be known to be one before either:
        // it leaves no undo step, no edit and no banner.
        let plan = reformatPlan(reformat, sourceIDs: sourceIDs)

        // Before the "nothing to do" exit below, not after: a plan that has
        // become empty since the question was put is still a "yes" that was
        // not carried out, and saying nothing would leave the operator
        // believing it was.
        // "The project", not "the subtitles": the plan also differs when a
        // file was put on a reel or another CPL came to carry the subtitle,
        // with every cue as it was.
        if let confirmed, confirmed != reformatConfirmation(for: plan) {
            warn(String(localized: "The project changed while the question was on screen. Nothing was reformatted."),
                 duration: 8)
            return nil
        }
        guard !plan.entries.isEmpty else { return nil }

        store.snapshotForUndo()
        var slotsTakenOver = 0
        for entry in plan.entries {
            // A reel still shipping the imported file would go on shipping it:
            // the reformat would be reported and never leave the project. The
            // slot is taken over first — and only here, for a track that
            // changes. A subtitle the reformat leaves as it is keeps its
            // carriage, and Update DCP with it.
            if let slot = entry.target.slotToTakeOver {
                store.assign(sourceID: entry.target.sourceID,
                             toReel: slot.reelIndex, of: slot.compositionID)
                slotsTakenOver += 1
            }
            store.updateTrack(entry.after)
        }
        // Also refreshes the SDI card's subtitles.
        markDirty()

        let outcome = SubtitleReformatOutcome(tracksChanged: plan.entries.count,
                                              cuesChanged: plan.cuesInChangedTracks,
                                              slotsTakenOver: slotsTakenOver,
                                              skipped: plan.skipped)
        // Every subtitle asked for, not only the ones that changed: see
        // `recordApplied`.
        subtitleReformatDraft.recordApplied(outcome, sourceIDs: sourceIDs,
                                            revision: store.contentRevision)

        // No cue count. The one at hand is every cue of the rewritten tracks,
        // and "1 243 cues changed" after a dry run that said "1 206 cues move"
        // — or "No cue moves" — reads as the 37 raised by hand having been
        // moved too. What changed was said, row by row, before the button.
        if plan.entries.count == 1 {
            let name = plan.entries[0].name
            show(String(localized: "“\(name)” reformatted."), duration: 8)
        } else {
            // As text: an interpolated Int makes the runtime key "%lld" while
            // the catalog's is "%@".
            let tracks = plan.entries.count.formatted()
            show(String(localized: "\(tracks) subtitle tracks reformatted."), duration: 8)
        }
        return outcome
    }

    // MARK: The cue on screen

    /// Where the cue of `sourceID` under the playhead is placed, for "Use the
    /// Cue at the Playhead". Nil when none of its cues is on screen.
    func cuePlacementAtPlayhead(for sourceID: UUID)
        -> (vertical: Double?, horizontal: SubtitleReformat.HorizontalPlacement?)? {
        cuePlacementAtPlayhead(among: [sourceID])
    }

    /// The same over several subtitles: with "All tracks of this CPL" the cue
    /// on screen belongs to whichever reel the playhead is in, and that reel
    /// is rarely the one that was clicked.
    ///
    /// Reads the engine's time when called. The model does not republish the
    /// engine, so a view that shows this must observe the engine itself — or
    /// it shows the answer for the moment it was last drawn.
    ///
    /// Through the same `SubtitleTimebase` layers the overlay draws, so "the
    /// cue on screen" is the cue on screen: a reel-local cue is found at its
    /// place in the composition, not at its own zero.
    func cuePlacementAtPlayhead(among sourceIDs: [UUID])
        -> (vertical: Double?, horizontal: SubtitleReformat.HorizontalPlacement?)? {
        guard let store, let composition = selectedComposition else { return nil }
        let now = playbackEngine.currentTime
        for layer in SubtitleTimebase.layers(for: composition, store: store)
        where sourceIDs.contains(layer.id) {
            guard let track = layer.track else { continue }
            for cue in layer.cues
            where PlayerMath.isCueOn(start: cue.startTime.seconds + layer.timeOffset,
                                     end: cue.endTime.seconds + layer.timeOffset, at: now) {
                return SubtitleReformat.placement(of: cue, in: track)
            }
        }
        return nil
    }
}
