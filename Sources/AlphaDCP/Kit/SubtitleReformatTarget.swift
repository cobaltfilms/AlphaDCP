import Foundation
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite

// MARK: - What a reformat would be changing, and whether it may
//
// `SubtitleReformat` rewrites a track's cues. Whether that reaches the package
// is a different question, and it is not answered by the track: it is answered
// by the REEL SLOT that carries the subtitle.
//
//   * A slot that names the source (`sourceTrackID`) is written from the cues
//     at every export. That is every multi-reel import — the reader re-points
//     each reel at its parsed track — and every subtitle the operator put on a
//     reel. Reformatting it simply shows in the next package.
//
//   * A slot that still holds the FILE the cues were read from (a single-reel
//     import, or a subtitle file placed on a reel from the Assets) ships that
//     file. Into a SMPTE package a SMPTE MXF goes as it is, so a reformat of
//     its parsed track would be reported as done and never leave the project.
//     Such a subtitle is reformatted only together with a confirmed switch to
//     "written by AlphaDCP from its cues" — and that switch is only sound for
//     a file that feeds one reel, from its first frame, with every cue inside
//     that reel.
//
//   * A source on no reel is an asset only: its cues change, no package does.
//
// The carriage is deliberately NOT asked of `DCPReelSubtitleCarriage.decide`.
// Its answer depends on the standard, which is chosen later in the Export
// window: the same MXF slot is a passthrough for SMPTE and written from the
// cues for InterOp. A reformat applied while the answer looked like "written
// from the cues" would be dropped without a word by a SMPTE export. So the
// rule here reads the slot's shape and nothing else.
//
// WHICH source a file slot stands for is the other half, and that one IS the
// carriage's answer (`DCPReelSubtitleCarriage.parsedSource`), asked as it
// stands: it does not depend on the standard, and a second rule here would let
// the tab call a reel "this track's" while the export wrote it from another.
//
// Everything is derived from the store at the moment it is asked. Nothing here
// is worth caching, and a pane that cached it would go on describing a reel
// the operator has since changed.

public struct SubtitleReformatTarget: Equatable, Sendable {

    /// One reel slot shipping the file a source's cues were read from.
    public struct Slot: Equatable, Sendable {
        public var compositionID: UUID
        public var reelIndex: Int
        /// The file on the slot, as the composition spells it.
        public var path: String

        public init(compositionID: UUID, reelIndex: Int, path: String) {
            self.compositionID = compositionID
            self.reelIndex = reelIndex
            self.path = path
        }
    }

    public enum Carriage: Equatable, Sendable {
        /// A reel names this source: it is already written from its cues.
        case authored
        /// On no reel.
        case unplaced
        /// Reels ship the file these cues were read from. Reformatting means
        /// taking the slot over, which the operator has to be told.
        case packageFile([Slot])
    }

    /// Why this source is left as it is. One reason at a time, the first that
    /// applies in the order written: a subtitle with nothing in it is not
    /// worth explaining a lock on.
    public enum Blocker: Equatable, Sendable {
        /// No loaded track, or it has no cue.
        case noCues
        /// Open in AlphaSUB. Its next save replaces the whole track with the
        /// copy made at hand-off, so a reformat here would be undone later
        /// under a banner that says "Updated from AlphaSUB".
        case linkedToAlphaSub
        /// `Track.isLocked` — AlphaSUB's protection against exactly this.
        case locked
        /// A package file with a cue that has no text. The parser has no
        /// `<Image>` handling, so an image subtitle arrives as empty cues and
        /// writing it again from them would ship empty `<Subtitle>` elements
        /// and none of its PNGs.
        case imageSubtitles
        /// A package file on more than one reel (a cut reel, a duplicated
        /// CPL, a file placed twice). `store.assign` binds one slot and
        /// vacates the others, so one of them would go back to shipping the
        /// file as it was. The count is every reel the source is on.
        case feedsSeveralReels(Int)
        /// A package file whose take-over would change which cues ship, or
        /// when: the slot starts into the file (`entryPoint`), a cue lies
        /// outside the reel, or the cues count from the composition's start
        /// and the reel does not begin there.
        case needsTrimming
    }

    public var sourceID: UUID
    public var carriage: Carriage
    public var blocker: Blocker?
    /// The other sources of the same CPL and language — blocked or not,
    /// excluding this one — in reel order.
    public var siblingIDs: [UUID]
    /// Every composition with a reel carrying this source — named by the slot
    /// or shipped as its file — once each, in the project's CPL order.
    ///
    /// There is one track per source, so a reformat reaches all of them.
    /// Duplicate CPL copies the reels with their subtitle references: after
    /// it, the variant and the original carry the same subtitles, and moving
    /// them "in this CPL" moves them in the other. That is sound (both are
    /// written from the same cues) and is not refused; it has to be SAID, and
    /// this is what there is to say it from.
    public var carriedByCompositionIDs: [UUID]

    public init(sourceID: UUID, carriage: Carriage,
                blocker: Blocker? = nil, siblingIDs: [UUID] = [],
                carriedByCompositionIDs: [UUID] = []) {
        self.sourceID = sourceID
        self.carriage = carriage
        self.blocker = blocker
        self.siblingIDs = siblingIDs
        self.carriedByCompositionIDs = carriedByCompositionIDs
    }

    /// The reel to take over before reformatting. Nil for a source that needs
    /// no take-over, and for one that is blocked: a blocked source is not
    /// reformatted, so nothing about its reel may change either — and one file
    /// slot is not always safe to take (see `Blocker.feedsSeveralReels`).
    public var slotToTakeOver: Slot? {
        guard blocker == nil, case .packageFile(let slots) = carriage,
              slots.count == 1 else { return nil }
        return slots[0]
    }

    // MARK: From a selection

    public enum Resolution: Equatable, Sendable {
        /// Nothing a reformat applies to: no selection, a picture, a sound, an
        /// id the project no longer holds.
        case none
        /// A subtitle file AlphaDCP holds no cues for. It ships as it is.
        case opaque(name: String)
        case target(SubtitleReformatTarget)
    }

    /// What the Assets / outline selection designates.
    ///
    /// `selectedID` is whatever the Bin last selected, and that is five kinds
    /// of id. Two of them are a subtitle:
    ///
    ///   * a subtitle source — that source;
    ///   * a subtitle FILE in the Assets. The outline's Subtitle row carries
    ///     this id for a single-reel import, because its slot names a file and
    ///     no source. The cues read from that file are the target.
    ///
    /// Anything else, including an id left over from another project, is
    /// `.none`: the tab then falls back to the track the Subtitles tab shows.
    ///
    /// - Parameter preferredCompositionID: the CPL on screen. Only consulted
    ///   when one file was parsed once per CPL (two CPLs of a package naming
    ///   the same subtitle asset): the file then stands for two sources, and
    ///   the one the operator is looking at is the one meant. Without it, the
    ///   first in reel order.
    public static func resolution(selectedID: UUID?,
                                  store: DCPProjectStore,
                                  preferredCompositionID: UUID? = nil) -> Resolution {
        guard let selectedID else { return .none }
        let project = store.project
        if let target = target(for: selectedID, store: store) { return .target(target) }

        guard let asset = project.assetPool.asset(id: selectedID),
              asset.kind == .subtitle else { return .none }
        let parsed = parsedSources(forAssetAt: asset.path, in: project,
                                   preferring: preferredCompositionID)
        if let sourceID = parsed.first, let target = target(for: sourceID, store: store) {
            return .target(target)
        }
        return .opaque(name: asset.name.isEmpty ? asset.fileName : asset.name)
    }

    /// The target for one source, or nil when the project holds no such
    /// source. A source that cannot be reformatted still answers — with its
    /// `blocker` — so the tab can say why instead of going blank.
    public static func target(for sourceID: UUID, store: DCPProjectStore) -> SubtitleReformatTarget? {
        let project = store.project
        guard let source = project.subtitleSource(sourceID) else { return nil }

        let carried = carriedSlots(in: project)
        let mine = carried.filter { $0.ownerID == sourceID }
        let fileSlots = mine.filter { $0.shipsTheFile }

        let carriage: Carriage
        if !fileSlots.isEmpty {
            carriage = .packageFile(fileSlots.map {
                Slot(compositionID: $0.compositionID, reelIndex: $0.reelIndex, path: $0.path ?? "")
            })
        } else if !mine.isEmpty {
            carriage = .authored
        } else {
            carriage = .unplaced
        }

        // `carried` is in project order already, so the first sighting of each
        // composition is its place in that order.
        var carriedBy: [UUID] = []
        for slot in mine where !carriedBy.contains(slot.compositionID) {
            carriedBy.append(slot.compositionID)
        }

        return SubtitleReformatTarget(
            sourceID: sourceID,
            carriage: carriage,
            blocker: blocker(for: source, track: store.track(for: sourceID),
                             fileSlots: fileSlots, reelsCarryingIt: mine.count,
                             in: project),
            siblingIDs: siblings(of: source, carried: carried, store: store),
            carriedByCompositionIDs: carriedBy)
    }

    // MARK: Blockers

    private static func blocker(for source: DCPSubtitleSource,
                                track: Track?,
                                fileSlots: [CarriedSlot],
                                reelsCarryingIt: Int,
                                in project: DCPProject) -> Blocker? {
        guard let track, !track.subtitles.isEmpty else { return .noCues }
        // The project's own record, not the watchers armed from it: a link
        // whose archive is unreachable right now (an unmounted volume) is
        // still a document AlphaSUB may save into.
        if project.handoffLinks?[source.id.uuidString] != nil { return .linkedToAlphaSub }
        if track.isLocked { return .locked }

        // The rest only concerns a take-over. A source a reel already names,
        // or one on no reel, is rewritten from the same cues either way.
        guard !fileSlots.isEmpty else { return nil }
        if track.subtitles.contains(where: hasNoText) { return .imageSubtitles }
        // Every reel the source is on, not only the ones shipping the file:
        // `assign` leaves a source on ONE reel, so a reel that already names
        // it would be emptied by taking another one over.
        if reelsCarryingIt > 1 { return .feedsSeveralReels(reelsCarryingIt) }
        if wouldRetime(track, of: source, takingOver: fileSlots[0], in: project) {
            return .needsTrimming
        }
        return nil
    }

    /// No `<Text>` at all (what an `<Image>` cue parses to), or only blank
    /// ones.
    private static func hasNoText(_ cue: Subtitle) -> Bool {
        cue.textBlocks.allSatisfy {
            $0.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Whether binding the source to this slot would change what the reel
    /// shows, or when.
    ///
    /// `store.assign` makes the source reel-local to the slot's reel and the
    /// writer then takes the WHOLE track, counted from the reel's first frame.
    /// That is the same picture as the file only when:
    ///
    ///   * the slot plays the file from its start — with an `EntryPoint` the
    ///     cues before it are no longer skipped;
    ///   * the cues already count from that reel's start. A single-reel
    ///     import's cues are composition time, drawn from the composition's
    ///     zero; they are the reel's own times only while the reel begins
    ///     there. On a later reel the take-over would move every cue on the
    ///     viewer by the reels before it;
    ///   * no cue lies outside the reel. The file's tail past the reel's end
    ///     was simply not played; written from the cues it becomes an overrun,
    ///     which is an export blocker and a QC error.
    ///
    /// Measured the way `SubtitleReelFit` measures an overrun — rounded edit
    /// units against the reel's length, on the track as the export hands it
    /// to the writer — so this and the export agree on the same cue. "As the
    /// export hands it" matters for a 428-7 document that declared its own
    /// `StartTime`: the importer keeps its cues on that base (an hour in, as
    /// a rule) and the writer takes them back to zero. Measured raw, every
    /// such subtitle was "outside the reel" and refused with a reason that
    /// was not true.
    private static func wouldRetime(_ track: Track,
                                    of source: DCPSubtitleSource,
                                    takingOver slot: CarriedSlot,
                                    in project: DCPProject) -> Bool {
        guard let composition = project.composition(slot.compositionID),
              composition.reels.indices.contains(slot.reelIndex) else { return true }
        if slot.entryPoint != 0 { return true }
        if case .compositionTime = source.binding,
           source.compositionID == composition.uuid,
           composition.reelOffsets[slot.reelIndex] != 0 {
            return true
        }
        let rate = composition.editRate
        let duration = composition.reels[slot.reelIndex].durationEditUnits
        // The writer's own function rather than the subtraction done again
        // here: which tracks are rebased (`dcp_smpte` only — on any other the
        // offset is a resync artifact and the times ship as they are) and how
        // each cue is rounded then stay the export's, whatever it changes to.
        let written = DCPPackageWriter.rebasedForExport(track)
        return written.subtitles.contains { cue in
            let start = Int((cue.startTime.seconds * rate).rounded())
            let end = Int((cue.endTime.seconds * rate).rounded())
            // A reel of unknown length has no end to run past.
            return start < 0 || (duration > 0 && end > duration)
        }
    }

    // MARK: Which reels carry which source

    /// One subtitle slot and the source whose cues it stands for.
    private struct CarriedSlot {
        var compositionID: UUID
        var compositionIndex: Int
        var reelIndex: Int
        var ownerID: UUID
        /// True when the slot holds the file and no source: the package ships
        /// the file, not the cues.
        var shipsTheFile: Bool
        var path: String?
        var entryPoint: Int
    }

    /// Every subtitle slot of the project that stands for a source, in reel
    /// order. One pass, because the siblings ask the same question of every
    /// source.
    private static func carriedSlots(in project: DCPProject) -> [CarriedSlot] {
        var out: [CarriedSlot] = []
        for (compositionIndex, composition) in project.compositions.enumerated() {
            for (reelIndex, reel) in composition.reels.enumerated() {
                guard let ref = reel.subtitle else { continue }
                switch ref.subtitleSource {
                case .unset:
                    continue
                case .projectTrack(let id):
                    out.append(CarriedSlot(compositionID: composition.uuid,
                                           compositionIndex: compositionIndex,
                                           reelIndex: reelIndex, ownerID: id,
                                           shipsTheFile: false, path: ref.filePath,
                                           entryPoint: ref.entryPoint))
                case .file(let path):
                    // The carriage's own answer, not a rule of this file's:
                    // the source it names is the one an export writes into
                    // this reel when the file cannot ship as it is. Two CPLs
                    // naming one asset each get their own CPL's source there,
                    // so neither is "feeding two reels" — and the reel a
                    // reformat does not take over is not written from the
                    // reformatted cues.
                    guard let owner = DCPReelSubtitleCarriage.parsedSource(
                        forAssetAt: path, of: composition, in: project) else { continue }
                    out.append(CarriedSlot(compositionID: composition.uuid,
                                           compositionIndex: compositionIndex,
                                           reelIndex: reelIndex, ownerID: owner.id,
                                           shipsTheFile: true, path: path,
                                           entryPoint: ref.entryPoint))
                }
            }
        }
        return out
    }

    /// The sources read from the pool file at `path`, the likeliest first.
    ///
    /// Through the reels that ship the file, in reel order. When no reel ships
    /// it, by the path the import recorded — which covers two cases that are
    /// not "AlphaDCP holds no cues for it": a subtitle MXF added to the Assets
    /// (the import makes it both a file and a track), and a file whose reel
    /// has since been taken over. Without the second, the tab would call a
    /// subtitle opaque the moment after reformatting it.
    private static func parsedSources(forAssetAt path: String,
                                      in project: DCPProject,
                                      preferring compositionID: UUID?) -> [UUID] {
        let wanted = standardized(path)
        var onReels = carriedSlots(in: project).filter {
            $0.shipsTheFile && $0.path.map(standardized) == wanted
        }
        if let compositionID {
            // Stable: the preferred CPL's reels first, each group in reel order.
            onReels = onReels.filter { $0.compositionID == compositionID }
                + onReels.filter { $0.compositionID != compositionID }
        }
        var ids: [UUID] = []
        for slot in onReels where !ids.contains(slot.ownerID) { ids.append(slot.ownerID) }
        if !ids.isEmpty { return ids }

        return project.subtitleSources.filter { source in
            guard case .embedded = source.origin,
                  let recorded = source.sourceAssetPath else { return false }
            return standardized(recorded) == wanted
        }.map(\.id)
    }

    private static func standardized(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    // MARK: Siblings

    /// The compositions a source belongs to: the one it is bound to or was
    /// imported from, and any whose reel carries it. A composition that has
    /// been removed is not one — two leftovers of a deleted CPL are not each
    /// other's siblings.
    private static func compositions(of source: DCPSubtitleSource,
                                     carried: [CarriedSlot],
                                     in project: DCPProject) -> Set<UUID> {
        var ids = Set(carried.filter { $0.ownerID == source.id }.map(\.compositionID))
        if let own = source.binding.compositionID ?? source.compositionID,
           project.composition(own) != nil {
            ids.insert(own)
        }
        return ids
    }

    /// The other sources "All tracks of this CPL" would reach: same
    /// composition, same language, cues in memory.
    ///
    /// The language is compared without case ("fr-FR" and "fr-fr" are one),
    /// and an untagged source only matches another untagged one — an empty tag
    /// is "not stated", not "any".
    private static func siblings(of source: DCPSubtitleSource,
                                 carried: [CarriedSlot],
                                 store: DCPProjectStore) -> [UUID] {
        let project = store.project
        let mine = compositions(of: source, carried: carried, in: project)
        guard !mine.isEmpty else { return [] }
        let language = normalized(source.language)

        // Where a source sits in the film: its first reel in one of this
        // source's compositions. A source that belongs without being on a reel
        // (a single-reel import's display track) comes after those that are.
        func position(of other: DCPSubtitleSource) -> (Int, Int) {
            let slots = carried.filter { $0.ownerID == other.id && mine.contains($0.compositionID) }
            if let first = slots.min(by: {
                ($0.compositionIndex, $0.reelIndex) < ($1.compositionIndex, $1.reelIndex)
            }) {
                return (first.compositionIndex, first.reelIndex)
            }
            if case .reelLocal(let compositionID, let reelIndex) = other.binding,
               let index = project.compositions.firstIndex(where: { $0.uuid == compositionID }) {
                return (index, reelIndex)
            }
            return (Int.max, Int.max)
        }

        return project.subtitleSources.enumerated()
            .filter { _, other in
                other.id != source.id
                    && normalized(other.language) == language
                    && store.track(for: other.id) != nil
                    && !compositions(of: other, carried: carried, in: project).isDisjoint(with: mine)
            }
            .map { (order: $0.offset, position: position(of: $0.element), id: $0.element.id) }
            .sorted { a, b in
                a.position != b.position ? a.position < b.position : a.order < b.order
            }
            .map(\.id)
    }

    private static func normalized(_ language: String) -> String {
        language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
