import Foundation
import AlphaSubCore
import AlphaSubDCPNaming
import AlphaSubDCPRead

// MARK: - The mutation layer
//
// Everything the authoring UI is allowed to do to a `DCPProject`, in one
// plain class. This replaces the DCP methods that previously lived on
// `SubtitleDocumentViewModel` in the app target, where they could not be
// unit-tested. It is deliberately *not* an `ObservableObject` and not
// `@MainActor` — the SwiftUI wrapper is a separate, later layer.
//
// The class owns two pieces of state that must never disagree:
//
//   1. `project` — the Codable document (compositions, sources, bindings).
//   2. `tracks` — the in-memory cue content for `.embedded` sources, keyed by
//      source id. This is exactly the dictionary `DCPProjectArchive.write`
//      expects, and what `DCPProjectMigrator.Result` produces.
//
// The invariants enforced here are the ones whose violation exports a broken
// package silently:
//
//   * A reel asset ref's `sourceTrackID` and the referenced source's
//     `Binding` are two spellings of one fact. `assign` / `unassignReel` set
//     both sides together, and `assign` releases whichever source previously
//     held the reel so two sources can never claim one slot.
//   * `removeSource` clears any `sourceTrackID` pointing at the removed
//     source, so a reel can never reference a dead id and export empty.
//   * Undo snapshots cover *both* the project and the tracks — undoing an
//     "add empty source" must not leave an orphan `Track` behind.
//
// Undo is opt-in per action: mutators do NOT snapshot themselves. Callers
// invoke `snapshotForUndo()` once before a user-visible action, matching how
// `SubtitleDocumentViewModel` drives `UndoManager` today.

public final class DCPProjectStore {

    /// The document. Readable by the UI, writable only through this store.
    public private(set) var project: DCPProject

    /// Cue content for `.embedded` sources, keyed by source id.
    private var tracks: [UUID: Track] {
        didSet { contentRevision &+= 1 }
    }

    /// Bumped by every change to cue content.
    ///
    /// `project` is a value type, so SwiftUI can watch it with `.onChange` and
    /// see any structural edit. Cue content is NOT in it — the cues live in
    /// `tracks` — so a correction that only moves timings changes nothing an
    /// observer of `project` can detect.
    ///
    /// That is not hypothetical. Fixing a spot's out-time in AlphaSUB and
    /// saving updated the store correctly and the findings strip went on
    /// showing the warning, because its only trigger was `project` and the
    /// project was byte-identical. Anything that displays cue-derived state
    /// must observe this too.
    public private(set) var contentRevision: Int = 0

    /// The file's `manifest.json` as opened, so the next save keeps who created
    /// the project. Nil for a project that has never been saved.
    public var fileManifest: DCPProjectArchive.Manifest?

    /// JSON from a newer AlphaDCP that this build has no field for, carried to
    /// the next save of THIS project. It lives here, with the project it came
    /// from, so it can never leak into another document's save.
    public var preservedFields = DCPProjectArchive.PreservedFields()

    public init(project: DCPProject, tracks: [UUID: Track] = [:]) {
        self.project = project
        self.tracks = tracks
    }

    // MARK: Subtitle sources

    /// Add a source to the pool. If a `track` is supplied it becomes the
    /// source's in-memory content (expected for `.embedded` origins).
    @discardableResult
    public func addSource(_ source: DCPSubtitleSource, track: Track?) -> UUID {
        project.subtitleSources.append(source)
        if let track { tracks[source.id] = track }
        return source.id
    }

    /// Create an `.embedded` source with a fresh, empty `Track` — the
    /// "New Empty Subtitle" action in the reel editor. The archive entry path
    /// is derived from the id, so write and read stay symmetric.
    @discardableResult
    public func addEmptySource(name: String, language: String) -> UUID {
        let id = UUID()
        let source = DCPSubtitleSource(
            id: id,
            name: name,
            language: language,
            origin: .embedded(entry: DCPProjectArchive.embeddedEntry(for: id)))
        project.subtitleSources.append(source)
        tracks[id] = Track(id: id, name: name, language: LanguageCode(language))
        return id
    }

    /// Remove a source, its in-memory track, and — critically — every reel
    /// `sourceTrackID` that referenced it. Without the last step a reel would
    /// keep pointing at a dead id and export with no subtitles.
    public func removeSource(_ id: UUID) {
        guard let index = project.subtitleSources.firstIndex(where: { $0.id == id }) else { return }
        project.subtitleSources.remove(at: index)
        tracks.removeValue(forKey: id)
        for c in project.compositions.indices {
            for r in project.compositions[c].reels.indices {
                if project.compositions[c].reels[r].subtitle?.sourceTrackID == id {
                    project.compositions[c].reels[r].subtitle?.sourceTrackID = nil
                    project.compositions[c].reels[r].subtitle?.isAuthored = false
                }
            }
        }
    }

    /// Edit the CPL metadata in place.
    ///
    /// A closure rather than a setter per field: `DCPCPLMetadata` has ~20
    /// fields whose `nil` means *omit the element* (RDD 52 §8.6.1), which is
    /// not the same as writing its default. Exposing one mutator keeps that
    /// distinction in the caller's hands instead of spreading twenty
    /// almost-identical accessors that each have to remember it.
    public func updateCPLMetadata(_ change: (inout DCPCPLMetadata) -> Void) {
        updateCPLMetadata(for: nil, change)
    }

    /// The same, for one composition. The first composition's metadata is the
    /// project's `cplMetadata`; a later one's is its own entry, started from
    /// what it was already being written with so that a first edit changes one
    /// field rather than resetting the other eighteen.
    public func updateCPLMetadata(for compositionID: UUID?,
                                  _ change: (inout DCPCPLMetadata) -> Void) {
        var metadata = project.cplMetadata(for: compositionID)
        change(&metadata)
        // The CPL's AnnotationText is not an independent value: ClairMeta fails
        // a CPL whose AnnotationText differs from its ContentTitleText, and
        // easyDCP writes the two identical. Keeping them in step here means the
        // editor cannot produce a project that exports a package it will then
        // report as broken — and the operator does not have to type the same
        // long DCNC name twice.
        metadata.annotationText = metadata.contentTitleText
        if let compositionID, project.hasOwnMetadataSlot(compositionID) {
            var all = project.compositionMetadata ?? [:]
            all[compositionID] = metadata
            project.compositionMetadata = all
        } else {
            project.cplMetadata = metadata
        }
    }

    /// Packaging settings — what the export writes, as opposed to what the CPL
    /// says about it. Same shape as `updateCPLMetadata` so the two read alike.
    public func updatePackaging(_ change: (inout DCPPackagingOptions) -> Void) {
        change(&project.packaging)
    }

    /// The package's own name — `naming.manualOverride`, the field that has
    /// always meant "the package's name, entire". Nil (or empty) leaves the
    /// name to `DCPPackageName.resolve`: the one CPL's name, or the naming
    /// helper's for several. Not an undo step by itself; the caller opens one.
    /// Stored as given — a name still being typed keeps its spaces until the
    /// typing ends (`DCPPackageName.folderNameBeingTyped`); `resolve` reads
    /// it trimmed.
    public func setPackageName(_ name: String?) {
        project.naming.manualOverride = DCPPackageName.explicitName(name) == nil ? nil : name
    }

    /// Rename one CPL. False when there is no such CPL or the name is the same.
    @discardableResult
    public func setCompositionTitle(_ title: String, of compositionID: UUID) -> Bool {
        guard let index = project.compositions.firstIndex(where: { $0.uuid == compositionID }),
              project.compositions[index].title != title else { return false }
        project.compositions[index].title = title
        return true
    }

    /// The in-memory content of an `.embedded` source, if loaded.
    public func track(for id: UUID) -> Track? {
        tracks[id]
    }

    /// Replace the in-memory content of a source (e.g. after a re-import).
    public func setTrack(_ track: Track, for id: UUID) {
        tracks[id] = track
    }

    /// Write back a track the UI has edited, keyed by its own id.
    ///
    /// This also re-extracts the typed style, because the subtitle settings
    /// sheet edits `dcp_font_*` in `Track.metadata` directly. Without the
    /// re-extraction the typed `DCPSubtitleStyle` — which is what survives a
    /// save, and what `apply(to:)` writes back at export — would silently
    /// revert every change the sheet made.
    public func updateTrack(_ track: Track) {
        guard let index = project.subtitleSources.firstIndex(where: { $0.id == track.id })
        else { return }

        tracks[track.id] = track
        project.subtitleSources[index].style = DCPSubtitleStyle.extract(from: track)
        project.subtitleSources[index].cachedCueCount = track.subtitles.count
        if !track.language.rawValue.isEmpty {
            project.subtitleSources[index].language = track.language.rawValue
        }
    }

    /// Every loaded track, keyed by source id — the shape `DCPProjectArchive`
    /// and `DCPExportPlanner` both expect. Returned as a copy so a caller
    /// cannot mutate the store's state behind its back.
    public func allTracks() -> [UUID: Track] {
        tracks
    }

    // MARK: Reel binding

    /// Change a source's binding, reconciling the reel graph so the two
    /// spellings of the fact cannot drift.
    ///
    /// Setting a source back to `.compositionTime` from the source list must
    /// also vacate whatever reel was naming it — otherwise the reel still
    /// claims a source that no longer considers itself assigned, and the export
    /// emits the subtitle anyway. This is the same invariant `assign` and
    /// `unassignReel` maintain; it is enforced here too rather than left as a
    /// caller responsibility, because "the low-level primitive that skips the
    /// invariant" is how the inconsistency gets in.
    ///
    /// Setting `.reelLocal` is delegated to `assign`, which is the only place
    /// that knows how to create or retarget a reel's subtitle slot.
    /// Unknown ids are ignored rather than trapping.
    public func bind(sourceID: UUID, to binding: DCPSubtitleSource.Binding) {
        guard let index = project.subtitleSources.firstIndex(where: { $0.id == sourceID }) else { return }

        if case .reelLocal(let compositionID, let reelIndex) = binding {
            assign(sourceID: sourceID, toReel: reelIndex, of: compositionID)
            return
        }

        // .compositionTime — release any reel that still names this source.
        for c in project.compositions.indices {
            for r in project.compositions[c].reels.indices
            where project.compositions[c].reels[r].subtitle?.sourceTrackID == sourceID {
                project.compositions[c].reels[r].subtitle?.sourceTrackID = nil
                project.compositions[c].reels[r].subtitle?.isAuthored = false
            }
        }
        project.subtitleSources[index].binding = binding
    }

    /// Bind whatever the Bin can drag onto a reel: a pool asset, or a subtitle
    /// source. Returns false when the id is neither, or the reel does not exist.
    ///
    /// The Bin makes both draggable and both carry a bare id, so the drop
    /// handler cannot tell them apart — it has to ask. It used to try only
    /// `placePoolAsset`, which resolves against the asset pool alone, so
    /// dragging a subtitle source anywhere reported "that asset can't go on
    /// this reel". Most visibly onto an XX CPL, which is the one CPL you drag a
    /// subtitle onto: the one that has none yet.
    ///
    /// Here rather than in the drop handler because the handler is a SwiftUI
    /// view and the app target has no tests — the same reason the timeline's
    /// edge rules live outside it.
    @discardableResult
    public func placeDraggedItem(_ id: UUID, onReel reelIndex: Int,
                                 of compositionID: UUID) -> Bool {
        if placePoolAsset(id, onReel: reelIndex, of: compositionID) { return true }
        if placeSoundSource(id, onReel: reelIndex, of: compositionID) { return true }
        if placePictureSource(id, onReel: reelIndex, of: compositionID) { return true }
        guard project.subtitleSources.contains(where: { $0.id == id }),
              let compIndex = project.compositions.firstIndex(where: { $0.uuid == compositionID }),
              project.compositions[compIndex].reels.indices.contains(reelIndex)
        else { return false }
        assign(sourceID: id, toReel: reelIndex, of: compositionID)
        return true
    }

    /// Assign a source to a reel's subtitle slot. Sets BOTH spellings of the
    /// fact — the reel's `DCPAssetRef.sourceTrackID` and the source's
    /// `.reelLocal` binding — and releases any source that previously held the
    /// reel, so the two sides cannot drift apart. Out-of-range reel indexes,
    /// unknown compositions and unknown sources are no-ops.
    public func assign(sourceID: UUID, toReel reelIndex: Int, of compositionID: UUID) {
        guard let sourceIndex = project.subtitleSources.firstIndex(where: { $0.id == sourceID }),
              let compIndex = project.compositions.firstIndex(where: { $0.uuid == compositionID }),
              project.compositions[compIndex].reels.indices.contains(reelIndex) else { return }

        // One source per slot: release the previous occupant, if any.
        if let previousID = project.compositions[compIndex].reels[reelIndex].subtitle?.sourceTrackID,
           previousID != sourceID,
           let previousIndex = project.subtitleSources.firstIndex(where: { $0.id == previousID }) {
            project.subtitleSources[previousIndex].binding = .compositionTime
        }

        // …and one slot per source: vacate wherever this source was previously
        // assigned. Without this, moving an already-assigned source to another
        // reel leaves the old reel still naming it, so the source is claimed by
        // two reels at once while its own binding names only the newer. The
        // export then emits the same subtitle on both reels.
        for c in project.compositions.indices {
            for r in project.compositions[c].reels.indices {
                guard project.compositions[c].reels[r].subtitle?.sourceTrackID == sourceID,
                      !(c == compIndex && r == reelIndex) else { continue }
                project.compositions[c].reels[r].subtitle?.sourceTrackID = nil
                project.compositions[c].reels[r].subtitle?.isAuthored = false
            }
        }

        let reel = project.compositions[compIndex].reels[reelIndex]
        if reel.subtitle != nil {
            project.compositions[compIndex].reels[reelIndex].subtitle?.sourceTrackID = sourceID
            project.compositions[compIndex].reels[reelIndex].subtitle?.isAuthored = true
        } else {
            // No subtitle slot yet: create one that draws from this source,
            // using the composition's edit rate and the reel's duration.
            let comp = project.compositions[compIndex]
            let language = project.subtitleSources[sourceIndex].language
            project.compositions[compIndex].reels[reelIndex].subtitle = DCPAssetRef.projectSubtitle(
                trackID: sourceID,
                editRateNum: comp.editRateNum,
                editRateDen: comp.editRateDen,
                duration: reel.durationEditUnits,
                language: language.isEmpty ? nil : language)
        }
        project.subtitleSources[sourceIndex].binding =
            .reelLocal(compositionID: compositionID, reelIndex: reelIndex)
    }

    /// Detach whatever source a reel's subtitle slot was bound to: clears the
    /// reel's `sourceTrackID` AND resets the source's binding to
    /// `.compositionTime`. Out-of-range indexes and unknown compositions are
    /// no-ops.
    public func unassignReel(_ reelIndex: Int, of compositionID: UUID) {
        guard let compIndex = project.compositions.firstIndex(where: { $0.uuid == compositionID }),
              project.compositions[compIndex].reels.indices.contains(reelIndex) else { return }

        if project.compositions[compIndex].reels[reelIndex].subtitle?.sourceTrackID != nil {
            project.compositions[compIndex].reels[reelIndex].subtitle?.sourceTrackID = nil
            project.compositions[compIndex].reels[reelIndex].subtitle?.isAuthored = false
        }
        for index in project.subtitleSources.indices
        where project.subtitleSources[index].binding
                == .reelLocal(compositionID: compositionID, reelIndex: reelIndex) {
            project.subtitleSources[index].binding = .compositionTime
        }
    }

    // MARK: Export bridging

    /// The track exactly as the exporters should see it: the in-memory content
    /// with the source's `DCPSubtitleStyle` projected onto it (keys written
    /// verbatim, absent keys removed). Returns nil for unknown sources,
    /// passthrough MXF sources and sources whose content is not loaded.
    public func exportTrack(for sourceID: UUID) -> Track? {
        guard let source = project.subtitleSource(sourceID),
              let track = tracks[sourceID] else { return nil }
        return source.style.applied(to: track)
    }

    // MARK: Composition helpers

    /// Cumulative reel start offsets in edit units — reel *i* starts at the
    /// sum of the durations of reels `0..<i`. Empty for unknown compositions.
    public func reelBoundaries(of compositionID: UUID) -> [Int] {
        project.composition(compositionID)?.reelOffsets ?? []
    }

    // MARK: Asset pool

    /// Add media to the bin, ignoring a file already there.
    ///
    /// Identity is the path: re-importing the same file should not produce two
    /// bin entries pointing at one MXF, which would let a user place "both" on
    /// different reels and be surprised when they turn out to be the same
    /// essence.
    @discardableResult
    public func addPoolAsset(_ asset: DCPPoolAsset) -> UUID {
        if let existing = project.assetPool.assets.first(where: { $0.path == asset.path }) {
            return existing.id
        }
        project.assetPool.assets.append(asset)
        return asset.id
    }

    /// Give a pooled asset a name of the operator's choosing. Project state,
    /// not package state: nothing written into a DCP reads it.
    public func renamePoolAsset(_ id: UUID, to newName: String) {
        project.assetPool.rename(id: id, to: newName)
    }

    /// The name to show for the essence at `path` — the operator's, when they
    /// gave it one.
    public func displayName(forAssetPath path: String) -> String {
        project.assetPool.displayName(forPath: path)
    }

    public func removePoolAsset(_ id: UUID) {
        project.assetPool.assets.removeAll { $0.id == id }
    }

    /// Give the project the edit rate of the first picture brought into it
    /// (#34), before `assets` are added to the bin.
    ///
    /// A new project starts at the rate picked in the New Project sheet, 24
    /// unless changed. Made from existing essence, it kept that rate whatever
    /// the picture ran at, and the first export stopped on a rate mismatch.
    /// The picture is the only essence whose rate is the composition's, so it
    /// decides — but only while there is nothing to disagree with it (see
    /// `editRateToAdopt`). After that the rate is never changed behind the
    /// operator's back; a picture at another rate is the conformance finding
    /// it already is.
    ///
    /// - Returns: the rate adopted, or nil when nothing changed.
    @discardableResult
    public func adoptEditRate(ofFirstPictureIn assets: [DCPPoolAsset]) -> (num: Int, den: Int)? {
        guard let picture = assets.first(where: { $0.kind == .picture }),
              let rate = Self.editRateToAdopt(in: project, pictureRateNum: picture.editRateNum,
                                              pictureRateDen: picture.editRateDen)
        else { return nil }
        for index in project.compositions.indices {
            project.compositions[index].editRateNum = rate.num
            project.compositions[index].editRateDen = rate.den
        }
        return rate
    }

    /// The rate a picture at `pictureRateNum/pictureRateDen` would give
    /// `project`, or nil when it gives none.
    ///
    /// Only a project that holds nothing whose timing was already counted at
    /// the current rate: at least one composition (New Project makes one), no
    /// picture in the bin, nothing placed on any reel, and no subtitle, sound
    /// or picture source — imported subtitles are conformed to the rate in
    /// force when they arrive, so once there are some the rate stays. Nil too
    /// when the rate is already the picture's.
    public static func editRateToAdopt(in project: DCPProject,
                                       pictureRateNum: Int,
                                       pictureRateDen: Int) -> (num: Int, den: Int)? {
        guard pictureRateNum > 0, pictureRateDen > 0,
              !project.compositions.isEmpty,
              !project.assetPool.assets.contains(where: { $0.kind == .picture }),
              project.subtitleSources.isEmpty,
              (project.soundSources ?? []).isEmpty,
              (project.pictureSources ?? []).isEmpty,
              project.compositions.allSatisfy({ composition in
                  composition.reels.allSatisfy {
                      $0.picture == nil && $0.sound == nil && $0.subtitle == nil
                  }
              }),
              project.compositions.contains(where: {
                  $0.editRateNum != pictureRateNum || $0.editRateDen != pictureRateDen
              })
        else { return nil }
        return (pictureRateNum, pictureRateDen)
    }

    // MARK: Audio routing

    /// Replace the project's audio routing (one per project — RDD 52
    /// §10.3.1's constant-layout rule). `nil` removes it. The value is
    /// document state: it persists with the project and drives the CPL's
    /// MainSoundConfiguration at export.
    public func setAudioRouting(_ routing: DCPAudioRouting?) {
        project.audioRouting = routing
    }

    // MARK: Sound sources
    //
    // Linked into the project, placed on reels by the operator, written as a
    // sound track file per reel at export (DCPSourceMaterializer).

    @discardableResult
    public func addSoundSource(_ source: DCPSoundSource) -> UUID {
        project.soundSources = (project.soundSources ?? []) + [source]
        return source.id
    }

    public func soundSource(_ id: UUID) -> DCPSoundSource? {
        project.soundSources?.first { $0.id == id }
    }

    /// Give an existing sound source a new routing — other files, another
    /// channel order, a different layout — keeping its id, so every reel it is
    /// on goes on naming it. Returns false when the project holds no such
    /// source or the routing names nothing to write.
    @discardableResult
    public func updateSoundSource(_ id: UUID, routing: DCPAudioRouting) -> Bool {
        guard let index = project.soundSources?.firstIndex(where: { $0.id == id }),
              let rebuilt = DCPSoundSource(routing: routing) else { return false }
        // The name stays: it is what the operator knows the sound by, and the
        // reels' own labels were taken from it.
        let name = project.soundSources?[index].name ?? rebuilt.name
        project.soundSources?[index] = DCPSoundSource(id: id, name: name,
                                                      routing: routing,
                                                      durationSeconds: rebuilt.durationSeconds)
        return true
    }

    /// Reels whose sound slot asks a source for more than it now holds:
    /// (composition title, 1-based reel number). An export of any of them
    /// would stop on "source too short".
    public func reelsOutrunning(soundSource id: UUID) -> [(composition: String, reel: Int)] {
        guard let source = soundSource(id) else { return [] }
        var short: [(String, Int)] = []
        for composition in project.compositions where composition.editRate > 0 {
            for (index, reel) in composition.reels.enumerated()
            where reel.soundSourceID == id {
                guard let ref = reel.sound else { continue }
                let needed = Double(ref.entryPoint + ref.duration) / composition.editRate
                if needed > source.durationSeconds + 0.5 / composition.editRate {
                    short.append((composition.title, index + 1))
                }
            }
        }
        return short
    }

    /// Give a duplicated composition the metadata of the one it was copied
    /// from. A composition list change keeps every EXISTING composition's
    /// metadata, but a copy is new and would otherwise start from the first
    /// CPL's — so duplicating the trailer produced a second trailer described
    /// as the feature.
    public func copyCPLMetadata(from sourceID: UUID, to copyID: UUID) {
        guard project.hasOwnMetadataSlot(copyID) else { return }
        var all = project.compositionMetadata ?? [:]
        all[copyID] = project.cplMetadata(for: sourceID)
        project.compositionMetadata = all
    }

    /// Removing a source empties every sound slot that named it: a slot naming
    /// nothing would export no sound under a CPL that claims some.
    public func removeSoundSource(_ id: UUID) {
        project.soundSources?.removeAll { $0.id == id }
        if project.soundSources?.isEmpty == true { project.soundSources = nil }
        for c in project.compositions.indices {
            for r in project.compositions[c].reels.indices
            where project.compositions[c].reels[r].soundSourceID == id {
                project.compositions[c].reels[r].sound = nil
            }
        }
    }

    // MARK: Picture sources
    //
    // Video linked into the project, placed by the operator, encoded per reel
    // at export (DCPSourceMaterializer).

    @discardableResult
    public func addPictureSource(_ source: DCPPictureSource) -> UUID {
        project.pictureSources = (project.pictureSources ?? []) + [source]
        return source.id
    }

    public func pictureSource(_ id: UUID) -> DCPPictureSource? {
        project.pictureSources?.first { $0.id == id }
    }

    /// New settings for a linked video. Every reel it is on is re-described —
    /// its length at the new rate handling, its geometry — keeping the slot's
    /// identity, its duration and, where it still fits, its entry point.
    public func updatePictureSource(_ source: DCPPictureSource) {
        guard let index = project.pictureSources?.firstIndex(where: { $0.id == source.id }) else { return }
        project.pictureSources?[index] = source
        for c in project.compositions.indices {
            let composition = project.compositions[c]
            for r in composition.reels.indices where composition.reels[r].pictureSourceID == source.id {
                guard let old = composition.reels[r].picture else { continue }
                var ref = source.assetRef(editRateNum: composition.editRateNum,
                                          editRateDen: composition.editRateDen,
                                          reelDuration: old.duration)
                ref.uuid = old.uuid
                ref.entryPoint = min(old.entryPoint, max(0, ref.intrinsicDuration - ref.duration))
                project.compositions[c].reels[r].picture = ref
            }
        }
    }

    /// Removing a video empties every picture slot that named it.
    public func removePictureSource(_ id: UUID) {
        project.pictureSources?.removeAll { $0.id == id }
        if project.pictureSources?.isEmpty == true { project.pictureSources = nil }
        for c in project.compositions.indices {
            for r in project.compositions[c].reels.indices
            where project.compositions[c].reels[r].pictureSourceID == id {
                project.compositions[c].reels[r].picture = nil
            }
        }
    }

    /// Put a linked video on ONE reel's picture slot, from its start, windowed
    /// to the reel when the reel already has a length.
    @discardableResult
    public func placePictureSource(_ id: UUID, onReel reelIndex: Int,
                                   of compositionID: UUID) -> Bool {
        guard let source = pictureSource(id),
              let c = project.compositions.firstIndex(where: { $0.uuid == compositionID }),
              project.compositions[c].reels.indices.contains(reelIndex) else { return false }
        let composition = project.compositions[c]
        project.compositions[c].reels[reelIndex].picture = source.assetRef(
            editRateNum: composition.editRateNum,
            editRateDen: composition.editRateDen,
            reelDuration: composition.reels[reelIndex].durationEditUnits)
        return true
    }

    /// Put a sound source on ONE reel's sound slot, from the source's start,
    /// windowed to the reel when the reel already has a length.
    @discardableResult
    public func placeSoundSource(_ id: UUID, onReel reelIndex: Int,
                                 of compositionID: UUID) -> Bool {
        guard let source = soundSource(id),
              let c = project.compositions.firstIndex(where: { $0.uuid == compositionID }),
              project.compositions[c].reels.indices.contains(reelIndex) else { return false }
        let composition = project.compositions[c]
        project.compositions[c].reels[reelIndex].sound = source.assetRef(
            editRateNum: composition.editRateNum,
            editRateDen: composition.editRateDen,
            reelDuration: composition.reels[reelIndex].durationEditUnits)
        return true
    }

    // MARK: AlphaSUB handoff links
    //
    // Which sources are open in AlphaSUB, kept with the project rather than in
    // memory: quitting AlphaDCP used to sever the link with nothing said, and
    // AlphaSUB went on saving into an archive nobody was reading.

    public func setHandoffLink(sourceID: UUID, archive: URL) {
        var links = project.handoffLinks ?? [:]
        links[sourceID.uuidString] = archive.path
        project.handoffLinks = links
    }

    public func removeHandoffLink(sourceID: UUID) {
        guard var links = project.handoffLinks else { return }
        links.removeValue(forKey: sourceID.uuidString)
        project.handoffLinks = links.isEmpty ? nil : links
    }

    /// The stored links as ids and URLs, skipping any whose archive has been
    /// deleted — a link to a file that is gone is not a link, and re-arming a
    /// watcher for it would keep a dead entry alive for ever.
    public func handoffLinks() -> [UUID: URL] {
        var out: [UUID: URL] = [:]
        for (key, path) in project.handoffLinks ?? [:] {
            guard let id = UUID(uuidString: key),
                  FileManager.default.fileExists(atPath: path) else { continue }
            out[id] = URL(fileURLWithPath: path)
        }
        return out
    }

    /// Fill in a picture asset's FrameRate/ScreenAspectRatio from the file
    /// when the pool never captured them.
    ///
    /// Assets imported as loose MXFs before this was fixed are saved with both
    /// nil, and every reel they are placed on inherits the gap — a MainPicture
    /// missing two elements ST 429-7 requires, which fails schema validation.
    /// Healing here rather than only at import means an existing project is
    /// repaired by the next placement instead of needing a re-import nobody
    /// would think to do.
    public func repairPictureGeometry(of assetID: UUID) {
        guard let index = project.assetPool.assets.firstIndex(where: { $0.id == assetID }),
              let probed = project.assetPool.assets[index].probedPictureGeometry()
        else { return }
        project.assetPool.assets[index].aspectRaw = probed.aspect
        project.assetPool.assets[index].frameRateRaw = probed.frameRate
    }

    /// Place a pool asset into a reel's picture or sound slot.
    ///
    /// Place a pool asset on a reel slot. Subtitle MXFs place as passthrough
    /// references (the file ships verbatim); authoring an *editable* track
    /// from the file is a different operation (`addSource`). An unwrapped
    /// WAV is refused (`DCPPoolAsset.canPlaceOnReel`): it is a routing
    /// source, and copying its bytes into a sound slot would ship a WAV
    /// renamed as MXF — exactly the silent wrongness this method exists to
    /// prevent.
    @discardableResult
    public func placePoolAsset(_ assetID: UUID,
                               onReel reelIndex: Int,
                               of compositionID: UUID) -> Bool {
        guard let asset = project.assetPool.asset(id: assetID),
              asset.canPlaceOnReel,
              let compIndex = project.compositions.firstIndex(where: { $0.uuid == compositionID }),
              project.compositions[compIndex].reels.indices.contains(reelIndex) else { return false }

        repairPictureGeometry(of: assetID)
        var ref = (project.assetPool.asset(id: assetID) ?? asset).assetRef()
        // A reel already establishes how long it is; a placed asset is windowed
        // to fit rather than silently redefining the reel's length, which would
        // break RDD 52 §8.2's equal-Duration rule against the other tracks.
        let reelDuration = project.compositions[compIndex].reels[reelIndex].durationEditUnits
        if reelDuration > 0 {
            ref.duration = min(ref.duration, reelDuration)
        }

        switch asset.kind {
        case .picture: project.compositions[compIndex].reels[reelIndex].picture = ref
        case .sound:   project.compositions[compIndex].reels[reelIndex].sound = ref
        case .subtitle:
            // Placed as a passthrough reference — the reel points at the file
            // and the writer carries it through untouched.
            //
            // This used to return false, which made every subtitle in the Bin
            // permanently unplaceable: you could import a timed-text XML, see
            // it listed, and have no way to attach it to anything.
            //
            // The slot is flagged authored: dropping a file on a reel is a
            // deliberate authoring action (the same flag the reel editor's
            // "Reference MXF…" sets), so it drives the composition-based
            // export. Without the flag the placed subtitle was display-only
            // and the export silently dropped it.
            ref.isAuthored = true
            project.compositions[compIndex].reels[reelIndex].subtitle = ref
        }
        return true
    }

    // MARK: Compositions

    /// Add a CPL to the project.
    @discardableResult
    public func addComposition(_ composition: DCPComposition) -> UUID {
        project.compositions.append(composition)
        return composition.uuid
    }

    /// Replace one CPL in place, keeping everything keyed to it intact.
    public func replaceComposition(at index: Int, with composition: DCPComposition) {
        guard project.compositions.indices.contains(index) else { return }
        project.compositions[index] = composition
    }

    /// Replace the whole CPL set.
    ///
    /// Markers and bindings survive for compositions still present and are
    /// dropped for those that are gone — a reference to a CPL that no longer
    /// exists would otherwise sit in the document pointing at nothing.
    public func replaceCompositions(_ compositions: [DCPComposition]) {
        let surviving = Set(compositions.map(\.uuid))
        keepingEachCompositionsMetadata { project.compositions = compositions }
        project.markers.removeAll { !surviving.contains($0.compositionID) }
        for index in project.subtitleSources.indices {
            if let bound = project.subtitleSources[index].binding.compositionID,
               !surviving.contains(bound) {
                project.subtitleSources[index].binding = .compositionTime
            }
        }
    }

    /// Remove a CPL, along with everything keyed to it — its marker sets, and
    /// any subtitle binding that named one of its reels. Leaving either behind
    /// would point at a composition that no longer exists.
    public func removeComposition(_ compositionID: UUID) {
        keepingEachCompositionsMetadata {
            project.compositions.removeAll { $0.uuid == compositionID }
        }
        project.markers.removeAll { $0.compositionID == compositionID }
        project.cplNameOverrides.removeValue(forKey: compositionID)
        for index in project.subtitleSources.indices
        where project.subtitleSources[index].binding.compositionID == compositionID {
            project.subtitleSources[index].binding = .compositionTime
        }
    }

    /// Create a new, empty CPL.
    ///
    /// It inherits the project's standard and edit rate: a package whose CPLs
    /// disagree on either is not deliverable, and defaulting to something else
    /// would silently produce one.
    @discardableResult
    public func addComposition(title: String, editRateNum: Int, editRateDen: Int = 1) -> UUID {
        var composition = DCPComposition(uuid: UUID(),
                                         standard: project.profile.standard,
                                         title: title)
        composition.editRateNum = editRateNum
        composition.editRateDen = max(1, editRateDen)
        project.compositions.append(composition)
        return composition.uuid
    }

    /// Reorder CPLs.
    ///
    /// Everything keyed to a composition is keyed by its UUID, not its
    /// position, so unlike reel moves this needs no remapping — the order is
    /// presentation only, plus the order CPLs are written in.
    public func moveComposition(from: Int, to: Int) {
        guard project.compositions.indices.contains(from),
              to >= 0, to < project.compositions.count,
              from != to else { return }
        keepingEachCompositionsMetadata {
            let composition = project.compositions.remove(at: from)
            project.compositions.insert(composition, at: to)
        }
    }

    /// Runs a change to the composition list and leaves every surviving
    /// composition with the metadata it had.
    ///
    /// `cplMetadata` is the FIRST composition's, so reordering or removing
    /// compositions changes whose it is: without this, moving CPL 2 in front
    /// of CPL 1 would have handed each the other's title, kind and ratings.
    private func keepingEachCompositionsMetadata(_ change: () -> Void) {
        var before: [UUID: DCPCPLMetadata] = [:]
        for composition in project.compositions {
            before[composition.uuid] = project.cplMetadata(for: composition.uuid)
        }
        let hadOwn = Set((project.compositionMetadata ?? [:]).keys)
        let oldFirst = project.compositions.first?.uuid

        change()

        // No composition left: the project keeps its metadata for the next one.
        guard let newFirst = project.compositions.first?.uuid else {
            project.compositionMetadata = nil
            return
        }
        if newFirst != oldFirst, let metadata = before[newFirst] {
            project.cplMetadata = metadata
        }
        var own: [UUID: DCPCPLMetadata] = [:]
        for composition in project.compositions.dropFirst() {
            // A composition that did not exist before has nothing to keep and
            // starts from the first one's, like any new CPL.
            guard let metadata = before[composition.uuid] else { continue }
            if hadOwn.contains(composition.uuid) || composition.uuid == oldFirst
                || metadata != project.cplMetadata {
                own[composition.uuid] = metadata
            }
        }
        project.compositionMetadata = own.isEmpty ? nil : own
    }

    // MARK: Timeline editing
    //
    // `DCPReelEditing` does the reel arithmetic; this applies the result and —
    // the part that actually matters — remaps everything keyed by reel index.
    // `DCPMarkerSet.reelIndex` and `DCPSubtitleSource.Binding.reelLocal` both
    // hold indices, and an edit that shifts them without remapping moves a
    // marker onto the wrong reel and renders a subtitle against the wrong
    // picture. Neither fails loudly.

    /// Cut the reel under a composition-relative offset in two.
    @discardableResult
    public func cutReel(atCompositionOffset offset: Int,
                        of compositionID: UUID) -> DCPReelEditing.EditError? {
        apply(compositionID) { try DCPReelEditing.cut($0, atCompositionOffset: offset) }
    }

    /// Cut one reel at an offset relative to that reel's start.
    @discardableResult
    public func cutReel(_ reelIndex: Int,
                        atLocalOffset local: Int,
                        of compositionID: UUID) -> DCPReelEditing.EditError? {
        apply(compositionID) { try DCPReelEditing.cut($0, reel: reelIndex, atLocalOffset: local) }
    }

    /// Merge a consecutive run of reels into one.
    @discardableResult
    public func mergeReels(_ indices: [Int], of compositionID: UUID) -> DCPReelEditing.EditError? {
        apply(compositionID) { try DCPReelEditing.merge($0, indices: indices) }
    }

    /// Move a reel to a new position.
    @discardableResult
    public func moveReel(from: Int, to: Int, of compositionID: UUID) -> DCPReelEditing.EditError? {
        apply(compositionID) { try DCPReelEditing.move($0, from: from, to: to) }
    }

    /// Change the package profile.
    ///
    /// Every composition follows: a package whose CPLs disagree on the schema
    /// is not deliverable. Markers are dropped when moving away from Bv2.1,
    /// because InterOp has no marker asset and this app only authors one under
    /// Bv2.1 — keeping them would mean carrying edits that can never be
    /// written. Returns the number of marker sets discarded so the caller can
    /// warn before doing it.
    @discardableResult
    public func setProfile(_ profile: DCPProfile) -> Int {
        project.profile = profile
        for index in project.compositions.indices {
            project.compositions[index].standard = profile.standard
        }
        guard !profile.allowsMarkers else { return 0 }
        let dropped = project.markers.count
        project.markers = []
        return dropped
    }

    /// How many marker sets would be lost by switching to this profile.
    public func markersLost(switchingTo profile: DCPProfile) -> Int {
        profile.allowsMarkers ? 0 : project.markers.count
    }

    /// Append an empty reel to a composition.
    @discardableResult
    public func addReel(to compositionID: UUID) -> DCPReelEditing.EditError? {
        apply(compositionID) { DCPReelEditing.appendEmpty($0) }
    }

    /// Remove a reel. Markers on it are dropped and any subtitle bound to it
    /// degrades to composition time — see `remap`. Subtitles on composition
    /// time stay where they are, so this is not what the timeline calls: see
    /// `deleteReels`.
    @discardableResult
    public func removeReel(_ index: Int, of compositionID: UUID) -> DCPReelEditing.EditError? {
        apply(compositionID) { try DCPReelEditing.remove($0, at: index) }
    }

    /// Delete whole reels and close the gap — a piece of film taken out, a
    /// leader cut off with ⌘B and deleted. The same edit as a trim, for a part
    /// that may be in the middle: what played after a deleted reel plays
    /// earlier by its length, picture, sound, markers and subtitles together.
    ///
    /// Removing a reel used to leave the subtitles on composition time where
    /// they were, late by the deleted length against the picture that had
    /// moved, and to keep the cues of a track bound to the deleted reel, which
    /// then played from the composition's first frame.
    ///
    /// Nil when none of `indices` is a reel of the composition.
    public func deleteReels(_ indices: [Int], of compositionID: UUID) -> TrimReport? {
        guard let compIndex = project.compositions.firstIndex(where: { $0.uuid == compositionID })
        else { return nil }
        let old = project.compositions[compIndex]
        let doomed = Set(indices.filter { old.reels.indices.contains($0) })
        guard !doomed.isEmpty else { return nil }
        let rate = max(old.editRate, 1)
        let oldOffsets = old.reelOffsets
        let durations = old.reels.map(\.durationEditUnits)
        // Which composition-time sources play here, asked before the reels
        // change (it reads their subtitle slots).
        let compositionTimeSources = Set(project.subtitleSources.filter {
            $0.binding == .compositionTime && SubtitleTimebase.offset(for: $0, in: old, store: self) != nil
        }.map(\.id))

        // What stays, as windows of the old composition; neighbours are one
        // window, so a cue running over a reel boundary is not cut there.
        var kept: [Range<Int>] = []
        var mapping: [Int: Int?] = [:]
        var reels: [DCPReel] = []
        for (index, reel) in old.reels.enumerated() {
            guard !doomed.contains(index) else { mapping[index] = Int?.none; continue }
            mapping[index] = reels.count
            reels.append(reel)
            let window = oldOffsets[index]..<(oldOffsets[index] + durations[index])
            if let last = kept.last, last.upperBound == window.lowerBound {
                kept[kept.count - 1] = last.lowerBound..<window.upperBound
            } else if !window.isEmpty {
                kept.append(window)
            }
        }
        project.compositions[compIndex].reels = reels
        var report = TrimReport(removedFrames: doomed.reduce(0) { $0 + durations[$1] })
        report.markersDropped = project.markers
            .filter { $0.compositionID == compositionID && doomed.contains($0.reelIndex) }
            .reduce(0) { $0 + $1.markers.count }
        // Something moved earlier only if a reel that stays came after one
        // that went.
        let movedEarlier = (doomed.min() ?? 0) < (old.reels.indices.last { !doomed.contains($0) } ?? -1)

        for index in project.subtitleSources.indices {
            let source = project.subtitleSources[index]
            switch source.binding {
            case .compositionTime:
                guard compositionTimeSources.contains(source.id) else { continue }
                if source.origin.isPassthrough { report.passthroughUntouched += 1; continue }
                guard let track = tracks[source.id] else { continue }
                let (closed, dropped) = Self.closingGaps(track, keeping: kept, editRate: rate)
                tracks[source.id] = closed
                project.subtitleSources[index].cachedCueCount = closed.subtitles.count
                report.cuesDropped += dropped
                if movedEarlier { report.subtitleTracksShifted += 1 }
            case .reelLocal(let boundComposition, let reelIndex):
                // A track on a reel that stays is timed from that reel's own
                // start and needs nothing; `remap` gives it its new number.
                guard boundComposition == compositionID, doomed.contains(reelIndex) else { continue }
                // Its reel is gone; so are its cues (as in a trim).
                if let track = tracks[source.id] {
                    report.cuesDropped += track.subtitles.count
                    var empty = track
                    empty.subtitles = []
                    tracks[source.id] = empty
                }
                project.subtitleSources[index].cachedCueCount = 0
            }
        }
        // Markers and reel bindings onto the new reel numbers; a set or a
        // binding on a deleted reel goes with it.
        remap(DCPReelEditing.IndexMap(mapping), of: compositionID)
        return report
    }

    // MARK: Sound against picture

    /// What a slip of the sound did, for telling the operator.
    public struct SoundSlipReport: Equatable, Sendable {
        /// Frames asked for; positive is later.
        public var requested = 0
        /// Frames the sound moved. Less than `requested` when a sound file
        /// ran out; zero when nothing moved (and then nothing changed).
        public var applied = 0
        /// How many reels' sound moved.
        public var reelsMoved = 0
        /// A reel was cut first, so that the slip starts at the playhead.
        public var cutFirst = false
        /// How much further the same reels could still go, each way.
        public var roomEarlier = 0
        public var roomLater = 0

        public init(requested: Int = 0, applied: Int = 0, reelsMoved: Int = 0, cutFirst: Bool = false,
                    roomEarlier: Int = 0, roomLater: Int = 0) {
            self.requested = requested
            self.applied = applied
            self.reelsMoved = reelsMoved
            self.cutFirst = cutFirst
            self.roomEarlier = roomEarlier
            self.roomLater = roomLater
        }
    }

    /// Slide the sound of some reels — all of them when `indices` is nil —
    /// under the picture, `frames` later (negative: earlier). The picture,
    /// the markers and the subtitles do not move. Nil when the composition
    /// is not in the project or none of these reels has sound.
    public func slipSound(later frames: Int, reels indices: [Int]? = nil,
                          of compositionID: UUID) -> SoundSlipReport? {
        guard let compIndex = project.compositions.firstIndex(where: { $0.uuid == compositionID })
        else { return nil }
        let reels = project.compositions[compIndex].reels
        let targets = indices ?? Array(reels.indices)
        guard DCPReelEditing.soundSlipRoom(reels, indices: targets) != nil else { return nil }
        let outcome = DCPReelEditing.slipSound(reels, indices: targets, later: frames)
        if outcome.applied != 0 { project.compositions[compIndex].reels = outcome.reels }
        let room = DCPReelEditing.soundSlipRoom(outcome.reels, indices: targets)
        return SoundSlipReport(requested: frames, applied: outcome.applied, reelsMoved: outcome.moved.count,
                               cutFirst: false, roomEarlier: room?.earlier ?? 0, roomLater: room?.later ?? 0)
    }

    /// Slide the sound under the picture from a composition offset to the
    /// end — a sound that runs out of step from one point on. The reel the
    /// offset falls in is cut there first (picture and sound, as any cut), so
    /// what comes before keeps its sound as it is. When the sound cannot move
    /// at all nothing changes, the cut included.
    public func slipSound(later frames: Int, fromCompositionOffset offset: Int,
                          of compositionID: UUID) -> SoundSlipReport? {
        guard let compIndex = project.compositions.firstIndex(where: { $0.uuid == compositionID })
        else { return nil }
        var reels = project.compositions[compIndex].reels
        // On a boundary, or at zero, there is nothing to cut.
        let cut = offset > 0 ? try? DCPReelEditing.cut(reels, atCompositionOffset: offset) : nil
        if let cut { reels = cut.reels }
        var start = 0
        var targets: [Int] = []
        for (index, reel) in reels.enumerated() {
            if start >= offset { targets.append(index) }
            start += reel.durationEditUnits
        }
        guard DCPReelEditing.soundSlipRoom(reels, indices: targets) != nil else { return nil }
        let outcome = DCPReelEditing.slipSound(reels, indices: targets, later: frames)
        if outcome.applied != 0 {
            project.compositions[compIndex].reels = outcome.reels
            if let cut { remap(cut.indexMap, of: compositionID) }
        }
        let room = DCPReelEditing.soundSlipRoom(outcome.reels, indices: targets)
        return SoundSlipReport(requested: frames, applied: outcome.applied, reelsMoved: outcome.moved.count,
                               cutFirst: cut != nil && outcome.applied != 0,
                               roomEarlier: room?.earlier ?? 0, roomLater: room?.later ?? 0)
    }

    /// What a trim did besides removing picture and sound, for telling the
    /// operator: nothing here should vanish without them hearing about it.
    public struct TrimReport: Equatable, Sendable {
        public var removedFrames = 0
        public var markersDropped = 0
        public var cuesDropped = 0
        /// Composition-time subtitle tracks moved earlier with the picture.
        public var subtitleTracksShifted = 0
        /// Passthrough subtitle MXFs, which can't be re-timed here.
        public var passthroughUntouched = 0
    }

    /// Delete everything before a composition offset — a leader, say. Picture,
    /// sound, markers and subtitles all move earlier together, so what played
    /// at the offset plays at zero afterwards. Nil when there is nothing to
    /// delete.
    public func trimStart(atCompositionOffset offset: Int, of compositionID: UUID) -> TrimReport? {
        guard let total = project.composition(compositionID)?.reels.reduce(0, { $0 + $1.durationEditUnits }),
              offset > 0, offset < total else { return nil }
        return trim(compositionID, keeping: offset..<total)
    }

    /// Delete everything from a composition offset to the end.
    public func trimEnd(atCompositionOffset offset: Int, of compositionID: UUID) -> TrimReport? {
        guard let total = project.composition(compositionID)?.reels.reduce(0, { $0 + $1.durationEditUnits }),
              offset > 0, offset < total else { return nil }
        return trim(compositionID, keeping: 0..<offset)
    }

    private func trim(_ compositionID: UUID, keeping range: Range<Int>) -> TrimReport? {
        guard let compIndex = project.compositions.firstIndex(where: { $0.uuid == compositionID })
        else { return nil }
        let old = project.compositions[compIndex]
        let rate = max(old.editRate, 1)
        let oldOffsets = old.reelOffsets
        // Which composition-time sources play here, asked before the reels
        // change (it reads their subtitle slots).
        let compositionTimeSources = Set(project.subtitleSources.filter {
            $0.binding == .compositionTime && SubtitleTimebase.offset(for: $0, in: old, store: self) != nil
        }.map(\.id))

        let outcome = DCPReelEditing.trim(old.reels, keeping: range)
        project.compositions[compIndex].reels = outcome.reels
        let newOffsets = project.compositions[compIndex].reelOffsets
        let newDurations = outcome.reels.map(\.durationEditUnits)
        var report = TrimReport(removedFrames: old.reels.reduce(0) { $0 + $1.durationEditUnits } - range.count)

        // Markers, by absolute position: a marker in the kept window lands on
        // whichever new reel now holds that frame.
        var kept: [DCPMarkerSet] = []
        for set in project.markers {
            guard set.compositionID == compositionID else { kept.append(set); continue }
            let base = oldOffsets.indices.contains(set.reelIndex) ? oldOffsets[set.reelIndex] : 0
            for marker in set.markers {
                let absolute = base + marker.offsetEditUnits
                guard range.contains(absolute) else { report.markersDropped += 1; continue }
                let moved = absolute - range.lowerBound
                let reel = newOffsets.lastIndex(where: { $0 <= moved }) ?? 0
                var m = marker
                m.offsetEditUnits = moved - newOffsets[reel]
                if let i = kept.firstIndex(where: { $0.compositionID == compositionID && $0.reelIndex == reel }) {
                    kept[i].markers.append(m)
                } else {
                    var newSet = set
                    newSet.reelIndex = reel
                    newSet.markers = [m]
                    kept.append(newSet)
                }
            }
        }
        project.markers = kept

        // Subtitles.
        for index in project.subtitleSources.indices {
            let source = project.subtitleSources[index]
            switch source.binding {
            case .compositionTime:
                guard compositionTimeSources.contains(source.id) else { continue }
                if source.origin.isPassthrough { report.passthroughUntouched += 1; continue }
                guard let track = tracks[source.id] else { continue }
                let (trimmed, dropped) = Self.window(track, from: Double(range.lowerBound) / rate,
                                                     length: Double(range.count) / rate)
                tracks[source.id] = trimmed
                project.subtitleSources[index].cachedCueCount = trimmed.subtitles.count
                report.cuesDropped += dropped
                if range.lowerBound > 0 { report.subtitleTracksShifted += 1 }
            case .reelLocal(let boundComposition, let reelIndex):
                guard boundComposition == compositionID else { continue }
                guard let newIndex = outcome.indexMap.newIndex(for: reelIndex) else {
                    // Its reel is gone entirely; so are its cues.
                    if let track = tracks[source.id] {
                        report.cuesDropped += track.subtitles.count
                        var empty = track
                        empty.subtitles = []
                        tracks[source.id] = empty
                    }
                    project.subtitleSources[index].cachedCueCount = 0
                    project.subtitleSources[index].binding = .compositionTime
                    continue
                }
                project.subtitleSources[index].binding = .reelLocal(compositionID: boundComposition,
                                                                    reelIndex: newIndex)
                guard !source.origin.isPassthrough, let track = tracks[source.id] else { continue }
                let skip = outcome.headCut[reelIndex] ?? 0
                let (trimmed, dropped) = Self.window(track, from: Double(skip) / rate,
                                                     length: Double(newDurations[newIndex]) / rate)
                tracks[source.id] = trimmed
                project.subtitleSources[index].cachedCueCount = trimmed.subtitles.count
                report.cuesDropped += dropped
            }
        }
        return report
    }

    /// The cues of `track` inside [from, from + length) seconds, moved so
    /// `from` is zero. Cues straddling an edge are clipped; cues outside are
    /// dropped and counted.
    static func window(_ track: Track, from: Double, length: Double) -> (Track, Int) {
        var out = track
        var dropped = 0
        out.subtitles = track.subtitles.compactMap { cue in
            let fps = cue.startTime.frameRate
            let shift = Int64((from * fps.value).rounded())
            let limit = Int64((length * fps.value).rounded())
            let start = cue.startTime.totalFrames - shift
            let end = cue.endTime.totalFrames - shift
            guard end > 0, start < limit else { dropped += 1; return nil }
            var c = cue
            c.startTime = Timecode(totalFrames: max(0, start), frameRate: fps)
            c.endTime = Timecode(totalFrames: min(limit, end), frameRate: cue.endTime.frameRate)
            return c
        }
        return (out, dropped)
    }

    /// The cues of `track` that play inside the kept windows (edit units of
    /// the composition before the edit, ascending, apart), each moved earlier
    /// by what was deleted before it. A cue running into a deleted part is
    /// clipped to what is left of it; a cue wholly inside one is dropped and
    /// counted.
    static func closingGaps(_ track: Track, keeping windows: [Range<Int>], editRate: Double) -> (Track, Int) {
        var out = track
        var dropped = 0
        out.subtitles = track.subtitles.compactMap { cue in
            let fps = cue.startTime.frameRate
            func frames(_ editUnits: Int) -> Int64 { Int64((Double(editUnits) / editRate * fps.value).rounded()) }
            let spans = windows.map { (lo: frames($0.lowerBound), hi: frames($0.upperBound)) }
            let start = cue.startTime.totalFrames, end = cue.endTime.totalFrames
            guard spans.contains(where: { end > $0.lo && start < $0.hi }) else { dropped += 1; return nil }
            // Where a frame of the old composition plays now: the kept
            // frames before it.
            func moved(_ t: Int64) -> Int64 {
                spans.reduce(0) { $0 + min(max(t - $1.lo, 0), $1.hi - $1.lo) }
            }
            var c = cue
            c.startTime = Timecode(totalFrames: moved(start), frameRate: fps)
            c.endTime = Timecode(totalFrames: moved(end), frameRate: cue.endTime.frameRate)
            return c
        }
        return (out, dropped)
    }

    /// Duplicate a reel in place, sharing the original's asset references.
    @discardableResult
    public func duplicateReel(_ index: Int, of compositionID: UUID) -> DCPReelEditing.EditError? {
        apply(compositionID) { try DCPReelEditing.duplicate($0, at: index) }
    }

    /// Empty one track slot on a reel.
    @discardableResult
    public func clearAsset(_ kind: DCPAssetKind,
                           onReel index: Int,
                           of compositionID: UUID) -> DCPReelEditing.EditError? {
        apply(compositionID) { try DCPReelEditing.clear($0, at: index, kind: kind) }
    }

    /// Why a merge would be refused, without performing it — for disabling a
    /// menu item and saying why.
    public func mergeability(_ indices: [Int], of compositionID: UUID) -> DCPReelEditing.EditError? {
        guard let composition = project.composition(compositionID) else { return nil }
        return DCPReelEditing.mergeability(composition.reels, indices: indices)
    }

    /// Run an edit and reconcile the document. Returns nil on success.
    private func apply(_ compositionID: UUID,
                       _ edit: ([DCPReel]) throws -> DCPReelEditing.Outcome)
    -> DCPReelEditing.EditError? {
        guard let compIndex = project.compositions.firstIndex(where: { $0.uuid == compositionID })
        else { return nil }

        let outcome: DCPReelEditing.Outcome
        do { outcome = try edit(project.compositions[compIndex].reels) }
        catch let error as DCPReelEditing.EditError { return error }
        catch { return nil }

        project.compositions[compIndex].reels = outcome.reels
        remap(outcome.indexMap, of: compositionID)
        return nil
    }

    /// Move every reel-index-keyed reference onto its new reel.
    private func remap(_ map: DCPReelEditing.IndexMap, of compositionID: UUID) {
        // Markers. A set whose reel vanished follows the reel it merged into,
        // rather than being dropped — losing a marker the user placed is worse
        // than putting it somewhere they can see and move.
        var rebuilt: [DCPMarkerSet] = []
        for set in project.markers {
            guard set.compositionID == compositionID else { rebuilt.append(set); continue }
            guard let newIndex = map.newIndex(for: set.reelIndex) else { continue }
            var moved = set
            moved.reelIndex = newIndex
            rebuilt.append(moved)
        }
        // A merge can land two sets on one reel; fold them together so there is
        // still exactly one MainMarkers asset per reel.
        var folded: [DCPMarkerSet] = []
        for set in rebuilt {
            if let existing = folded.firstIndex(where: {
                $0.compositionID == set.compositionID && $0.reelIndex == set.reelIndex
            }) {
                folded[existing].markers.append(contentsOf: set.markers)
            } else {
                folded.append(set)
            }
        }
        project.markers = folded

        // Subtitle bindings.
        for index in project.subtitleSources.indices {
            guard case .reelLocal(let boundComposition, let reelIndex) =
                    project.subtitleSources[index].binding,
                  boundComposition == compositionID else { continue }
            if let newIndex = map.newIndex(for: reelIndex) {
                project.subtitleSources[index].binding =
                    .reelLocal(compositionID: boundComposition, reelIndex: newIndex)
            } else {
                project.subtitleSources[index].binding = .compositionTime
            }
        }
    }

    // MARK: Markers
    //
    // Markers are stored per (composition, reel) as `DCPMarkerSet`. The store
    // owns the set lifecycle so callers never have to decide whether a set
    // already exists, and so an emptied set is removed rather than left behind
    // as a `MainMarkers` asset with no markers in it — which would be legal XML
    // but pointless, and would make the reel look annotated when it is not.

    /// Markers on one reel, in playback order.
    public func markers(reel reelIndex: Int, of compositionID: UUID) -> [DCPMarker] {
        project.markers
            .first { $0.compositionID == compositionID && $0.reelIndex == reelIndex }?
            .ordered ?? []
    }

    /// Add a marker. Out-of-range reels and unknown compositions are no-ops, and
    /// the offset is clamped into the reel rather than rejected: a marker one
    /// frame past the end is a slip, not a reason to discard the user's action.
    @discardableResult
    public func addMarker(_ label: DCPMarkerLabel,
                          at offsetEditUnits: Int,
                          reel reelIndex: Int,
                          of compositionID: UUID,
                          annotation: String? = nil) -> UUID? {
        guard let composition = project.composition(compositionID),
              composition.reels.indices.contains(reelIndex) else { return nil }

        let duration = composition.reels[reelIndex].durationEditUnits
        let clamped = max(0, min(offsetEditUnits, max(0, duration - 1)))
        let marker = DCPMarker(label: label, offsetEditUnits: clamped, annotation: annotation)

        if let index = markerSetIndex(reelIndex, compositionID) {
            project.markers[index].markers.append(marker)
        } else {
            project.markers.append(DCPMarkerSet(compositionID: compositionID,
                                                reelIndex: reelIndex,
                                                markers: [marker]))
        }
        return marker.id
    }

    /// Move an existing marker, clamped into its reel.
    public func moveMarker(_ id: UUID, to offsetEditUnits: Int) {
        guard let setIndex = project.markers.firstIndex(where: { $0.markers.contains { $0.id == id } }),
              let markerIndex = project.markers[setIndex].markers.firstIndex(where: { $0.id == id })
        else { return }

        let set = project.markers[setIndex]
        let duration = project.composition(set.compositionID)?
            .reels[safe: set.reelIndex]?.durationEditUnits ?? 0
        project.markers[setIndex].markers[markerIndex].offsetEditUnits =
            max(0, min(offsetEditUnits, max(0, duration - 1)))
    }

    /// Remove a marker, dropping its set if that leaves it empty.
    public func removeMarker(_ id: UUID) {
        guard let setIndex = project.markers.firstIndex(where: { $0.markers.contains { $0.id == id } })
        else { return }
        project.markers[setIndex].markers.removeAll { $0.id == id }
        if project.markers[setIndex].markers.isEmpty {
            project.markers.remove(at: setIndex)
        }
    }

    /// Seed the markers RDD 52 §8.5 requires of a `feature`, for reels that do
    /// not already carry them.
    ///
    /// Placed on the LAST reel, because end and moving credits are at the end of
    /// a composition — putting them on reel 1 would be conformant but absurd,
    /// and the operator would have to move both by hand every time.
    /// RDD 52's own note allows FFEC and FFMC to share a frame when only one
    /// kind of credit exists, so seeding both at the same offset is a legitimate
    /// starting point rather than a placeholder hack.
    @discardableResult
    public func seedFeatureMarkers(of compositionID: UUID) -> [UUID] {
        guard let composition = project.composition(compositionID),
              !composition.reels.isEmpty else { return [] }

        let reelIndex = composition.reels.count - 1
        let existing = markers(reel: reelIndex, of: compositionID)
        let duration = composition.reels[reelIndex].durationEditUnits
        // A little before the end, so both are visible and draggable rather than
        // stacked on the final frame.
        let offset = max(0, duration - max(1, duration / 10))

        return Bv21MarkerRules
            .placeholdersForFeature(existing: existing, atOffset: offset)
            .compactMap { addMarker($0.label, at: $0.offsetEditUnits,
                                    reel: reelIndex, of: compositionID) }
    }

    /// Place FFOC and LFOC where RDD 52 §8.5 recommends.
    ///
    /// Distinct from `seedFeatureMarkers`, which seeds FFEC and FFMC — the two
    /// §8.5 *requires* for a feature, deliberately stacked because RDD 52's own
    /// note allows them to share a frame when there is only one kind of credit.
    /// Those are different markers answering a different question, and an
    /// action offering "FFOC and LFOC" must not quietly create them.
    ///
    /// FFOC is frame 1 of the FIRST reel; LFOC is the last frame of the LAST
    /// reel (its Duration − 1). Existing FFOC/LFOC are left alone — the caller
    /// removes them first if it means to replace.
    @discardableResult
    public func seedCompositionMarkers(of compositionID: UUID) -> [UUID] {
        guard let composition = project.composition(compositionID),
              !composition.reels.isEmpty else { return [] }

        var created: [UUID] = []
        let lastReel = composition.reels.count - 1

        let hasFFOC = project.markers
            .filter { $0.compositionID == compositionID }
            .flatMap(\.markers).contains { $0.label == .ffoc }
        if !hasFFOC, let id = addMarker(.ffoc, at: 1, reel: 0, of: compositionID) {
            created.append(id)
        }

        let hasLFOC = project.markers
            .filter { $0.compositionID == compositionID }
            .flatMap(\.markers).contains { $0.label == .lfoc }
        let lastDuration = composition.reels[lastReel].durationEditUnits
        if !hasLFOC, lastDuration > 0,
           let id = addMarker(.lfoc, at: lastDuration - 1, reel: lastReel, of: compositionID) {
            created.append(id)
        }
        return created
    }

    /// Put `label`'s marker at (reel, offset) — what ticking a credits-detection
    /// proposal does.
    ///
    /// A composition carries one marker per label, so any marker of that label
    /// already there is taken out, and returned: `unsetMarker` puts it back
    /// exactly as it was when the proposal is unticked. Other labels are never
    /// touched. The caller wraps it in one undo step.
    @discardableResult
    public func setMarker(_ label: DCPMarkerLabel, reel: Int, offset: Int, in compositionID: UUID)
        -> (placed: UUID?, displaced: [(reel: Int, marker: DCPMarker)]) {
        guard project.composition(compositionID) != nil else { return (nil, []) }
        let displaced = project.markers
            .filter { $0.compositionID == compositionID }
            .flatMap { set in set.markers.filter { $0.label == label }.map { (reel: set.reelIndex, marker: $0) } }
        displaced.map(\.marker.id).forEach(removeMarker)
        return (addMarker(label, at: offset, reel: reel, of: compositionID), displaced)
    }

    /// Take out a marker `setMarker` placed and put back what it displaced —
    /// same id, same annotation, same place (clamped into its reel, should the
    /// reel have been shortened since).
    public func unsetMarker(_ id: UUID, restoring displaced: [(reel: Int, marker: DCPMarker)],
                            in compositionID: UUID) {
        removeMarker(id)
        guard let composition = project.composition(compositionID) else { return }
        for (reel, marker) in displaced where composition.reels.indices.contains(reel) {
            var restored = marker
            let duration = composition.reels[reel].durationEditUnits
            restored.offsetEditUnits = max(0, min(marker.offsetEditUnits, max(0, duration - 1)))
            if let index = markerSetIndex(reel, compositionID) {
                project.markers[index].markers.append(restored)
            } else {
                project.markers.append(DCPMarkerSet(compositionID: compositionID, reelIndex: reel,
                                                    markers: [restored]))
            }
        }
    }

    private func markerSetIndex(_ reelIndex: Int, _ compositionID: UUID) -> Int? {
        project.markers.firstIndex {
            $0.compositionID == compositionID && $0.reelIndex == reelIndex
        }
    }

    /// Auto-place FFOC/LFOC on EVERY composition at once.
    ///
    /// All CPLs of a package share the same picture essence — a VF references
    /// the OV's reels — so the RDD 52 §8.5 targets computed for one are valid
    /// for all, and placing them per CPL is pure repetition for the operator.
    /// With `replacing`, existing FFOC/LFOC are first removed (they are
    /// re-seeded at the recommended values); the other labels are never
    /// touched, matching the single-CPL path's discipline.
    @discardableResult
    public func seedCompositionMarkersOnAll(replacing: Bool) -> Int {
        var created = 0
        for composition in project.compositions {
            if replacing {
                let owned: Set<DCPMarkerLabel> = [.ffoc, .lfoc]
                let doomed = project.markers
                    .filter { $0.compositionID == composition.uuid }
                    .flatMap(\.markers)
                    .filter { owned.contains($0.label) }
                    .map(\.id)
                doomed.forEach(removeMarker)
            }
            created += seedCompositionMarkers(of: composition.uuid).count
        }
        return created
    }

    /// Copy one composition's markers onto another specific composition.
    ///
    /// Used when a composition is duplicated: the copy must carry the same
    /// marker track — a duplicated CPL that silently lost its FFOC/LFOC would
    /// fail the RDD 52 §8.5 checks the original passed, and re-placing every
    /// marker by hand is exactly the work duplication exists to avoid.
    @discardableResult
    public func copyMarkers(from sourceID: UUID, to targetID: UUID) -> Int {
        let source = project.markers.filter { $0.compositionID == sourceID }
        guard !source.isEmpty,
              project.compositions.contains(where: { $0.uuid == targetID }) else { return 0 }
        var copied = 0
        for set in source {
            for marker in set.markers {
                if addMarker(marker.label, at: marker.offsetEditUnits,
                             reel: set.reelIndex, of: targetID,
                             annotation: marker.annotation) != nil {
                    copied += 1
                }
            }
        }
        return copied
    }

    /// Clamp every marker offset into its reel's frame range. Import-time
    /// repair: a marker past the last frame is a slip — typically an LFOC
    /// authored as the reel's Duration rather than Duration − 1 — not a
    /// reason to drop the marker. Returns how many were clamped so the
    /// caller can tell the user.
    @discardableResult
    public func clampMarkersToReels() -> Int {
        var clamped = 0
        for setIndex in project.markers.indices {
            let set = project.markers[setIndex]
            guard let comp = project.composition(set.compositionID),
                  comp.reels.indices.contains(set.reelIndex) else { continue }
            let lastFrame = comp.reels[set.reelIndex].durationEditUnits - 1
            guard lastFrame >= 0 else { continue }
            for mIndex in project.markers[setIndex].markers.indices
            where project.markers[setIndex].markers[mIndex].offsetEditUnits > lastFrame {
                project.markers[setIndex].markers[mIndex].offsetEditUnits = lastFrame
                clamped += 1
            }
        }
        return clamped
    }

    /// Replace a `MainSoundConfiguration` naming channels no symbol register
    /// defines with the one it meant. Import-time repair, for the same reason
    /// as `clampMarkersToReels`: the bad value is *stored*, so leaving it
    /// alone means re-exporting another tool's defect under our name — and the
    /// Metadata tab would offer it back as a legitimate "(custom)" layout.
    ///
    /// Only a complete repair is applied. A string we can only partly resolve
    /// is left exactly as imported, so what reaches the operator is the
    /// package's own claim rather than a half-corrected invention.
    /// Returns what was changed, for the caller to report.
    @discardableResult
    public func repairSoundConfiguration() -> DCPSoundConfiguration.Repair? {
        guard let repair = DCPSoundConfiguration
            .repair(project.cplMetadata.mainSoundConfiguration) else { return nil }
        guard repair.isComplete else { return repair }
        project.cplMetadata.mainSoundConfiguration = repair.corrected
        return repair
    }

    /// Copy one composition's markers onto every other composition.
    ///
    /// Same shared-essence premise as `seedCompositionMarkersOnAll`: reel
    /// index and offset transfer verbatim. `addMarker`'s own guards protect
    /// a target whose reel structure genuinely differs (the marker lands
    /// clamped, or not at all on a missing reel). With `replacing`, a
    /// target's existing markers are removed first — the result is an exact
    /// mirror of the source. Without it, only the labels a target lacks are
    /// copied.
    ///
    /// Returns the number of markers actually created.
    @discardableResult
    public func duplicateMarkers(from sourceID: UUID, replacing: Bool) -> Int {
        let source = project.markers.filter { $0.compositionID == sourceID }
        guard !source.isEmpty else { return 0 }
        var copied = 0
        for composition in project.compositions where composition.uuid != sourceID {
            if replacing {
                let doomed = project.markers
                    .filter { $0.compositionID == composition.uuid }
                    .flatMap(\.markers)
                    .map(\.id)
                doomed.forEach(removeMarker)
            }
            for set in source {
                for marker in set.markers {
                    if !replacing {
                        let exists = project.markers
                            .filter { $0.compositionID == composition.uuid }
                            .flatMap(\.markers)
                            .contains { $0.label == marker.label }
                        if exists { continue }
                    }
                    if addMarker(marker.label, at: marker.offsetEditUnits,
                                 reel: set.reelIndex, of: composition.uuid,
                                 annotation: marker.annotation) != nil {
                        copied += 1
                    }
                }
            }
        }
        return copied
    }

    // MARK: Undo

    /// One undo step: the whole project plus the in-memory tracks. Cheap,
    /// because `DCPProject` is a single Codable value and tracks are only
    /// present for embedded sources.
    private struct State {
        var project: DCPProject
        var tracks: [UUID: Track]
    }

    private var undoStack: [State] = []
    private var redoStack: [State] = []

    /// Call BEFORE a user-visible mutation. Clears the redo stack, as any new
    /// action invalidates the redo future.
    public func snapshotForUndo() {
        undoStack.append(State(project: project, tracks: tracks))
        redoStack.removeAll()
    }

    /// Restore the most recent snapshot. Returns false when there is nothing
    /// to undo. Restores the tracks too, so undoing "add empty source" does
    /// not leave an orphan `Track` in the store.
    @discardableResult
    public func undo() -> Bool {
        guard let state = undoStack.popLast() else { return false }
        redoStack.append(State(project: project, tracks: tracks))
        project = state.project
        tracks = state.tracks
        return true
    }

    /// Re-apply the most recently undone state. Returns false when there is
    /// nothing to redo.
    @discardableResult
    public func redo() -> Bool {
        guard let state = redoStack.popLast() else { return false }
        undoStack.append(State(project: project, tracks: tracks))
        project = state.project
        tracks = state.tracks
        return true
    }

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }
}

/// Bounds-checked indexing, used where a stale index is a normal outcome rather
/// than a programming error — a reel index can outlive the reel it named.
extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
