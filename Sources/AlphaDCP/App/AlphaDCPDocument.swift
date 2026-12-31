import SwiftUI
import AppKit
import AlphaSubCore
import AlphaSubDCPNaming
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaSubDCPPlayback
import AlphaDCPKit

// MARK: - The document surface AlphaSub's DCP panels expect
//
// AlphaSub's DCP authoring UI — the authoring panel, the reel editor, the
// subtitle settings sheet — is roughly 3,900 lines of working, shipped code.
// It binds to `SubtitleDocumentViewModel` and uses exactly eighteen of its
// members.
//
// This class provides those eighteen, backed by `DCPProjectStore`. That lets
// the panels move across with a type rename instead of a rewrite, which is what
// the migration plan called for ("copy, don't move") and what I should have done
// the first time: rebuilding them from scratch produced something far thinner
// than what already worked.
//
// The adapter is deliberately dumb. Anything that decides something belongs in
// `DCPProjectStore`, which is headless and tested; this only translates shapes
// and owns the bits of UI state (selection) that a view model legitimately
// holds.

@MainActor
final class AlphaDCPDocument: ObservableObject {

    let store: DCPProjectStore
    private unowned let model: AlphaDCPModel

    /// The authoring queue. In AlphaSub the panel reached for the video
    /// export model; here the DCP write is the only kind of job there is.
    var jobs: DCPJobQueue { model.jobs }

    /// The one DCNC naming state — see AlphaDCPModel.naming.
    var naming: ISDCFNameModel { model.naming }

    /// Drafts typed but not yet written — see `PendingEdits`.
    var pendingEdits: PendingEdits { model.pendingEdits }

    /// Write every pending draft before reading the project.
    func commitPendingEdits() { model.commitPendingEdits() }

    /// The CPL selected in the main window, for panels that act on "this one".
    var selectedComposition: DCPComposition? { model.selectedComposition }

    init(store: DCPProjectStore, model: AlphaDCPModel) {
        self.store = store
        self.model = model
    }

    // MARK: Compositions
    //
    // The panels treat `dcpComposition` as "the first CPL" and `dcpCompositions`
    // as the tab set. Writing either goes straight through to the store so the
    // reel graph has one owner.

    var dcpComposition: DCPComposition? {
        get { store.project.compositions.first }
        set {
            guard let newValue else { return }
            if store.project.compositions.isEmpty {
                store.addComposition(newValue)
            } else {
                store.replaceComposition(at: 0, with: newValue)
            }
            model.markDirty()
            objectWillChange.send()
        }
    }

    var dcpCompositions: [DCPComposition] {
        get { store.project.compositions }
        set {
            store.replaceCompositions(newValue)
            model.markDirty()
            objectWillChange.send()
        }
    }

    /// The JPEG 2000 data rate, Mb/s, for pictures made from linked videos —
    /// see `DCPPackagingOptions.pictureBitRateMbps`. Held between 1 and DCI's
    /// 250; nothing chosen reads as the default of the project's pictures
    /// (`DCPProject.shownPictureBitRateMbps`), and setting that same value
    /// chooses nothing: it is what a control gives back when it was only
    /// passed through, and a project nobody touched must not become an
    /// edited one. A value the operator typed goes through
    /// `choosePictureBitRate`.
    var pictureBitRateMbps: Int {
        get { store.project.shownPictureBitRateMbps }
        set {
            let clamped = min(max(1, newValue), DCPPackagingOptions.maximumPictureBitRateMbps)
            guard clamped != pictureBitRateMbps else { return }
            store.updatePackaging { $0.pictureBitRateMbps = clamped }
            model.markDirty()
            objectWillChange.send()
        }
    }

    /// Whether a rate was set in this project. While none is, each picture
    /// takes its default; the export window offers the way back to that.
    var pictureBitRateIsChosen: Bool { store.project.packaging.pictureBitRateMbps != nil }

    /// A rate typed by the operator, chosen as it is typed. It is chosen
    /// even when it is the value that was showing: with a 2K and a 4K picture
    /// on the reels the window shows 245, and typing 245 has to mean 245 for
    /// both (Paul, 2026-12-30).
    func choosePictureBitRate(_ mbps: Int) {
        let clamped = min(max(1, mbps), DCPPackagingOptions.maximumPictureBitRateMbps)
        guard clamped != store.project.packaging.pictureBitRateMbps else { return }
        store.updatePackaging { $0.pictureBitRateMbps = clamped }
        model.markDirty()
        objectWillChange.send()
    }

    /// "Reset to Default": no rate chosen again.
    func resetPictureBitRate() {
        guard store.project.packaging.pictureBitRateMbps != nil else { return }
        store.updatePackaging { $0.pictureBitRateMbps = nil }
        model.markDirty()
        objectWillChange.send()
    }

    /// Whether the export encrypts the package. The project's choice, the
    /// same one the main window's "Encrypt DCP at Export" sets: the export
    /// window used to keep a per-Mac switch of its own beside it.
    var encryptPackage: Bool {
        get { model.encryptsAtExport }
        set {
            guard newValue != encryptPackage else { return }
            model.encryptsAtExport = newValue
            objectWillChange.send()
        }
    }

    /// Ask the window to show a CPL — the navigator's selection, which the
    /// player, the inspector and the reel editor all follow.
    ///
    /// A panel that only moved its own tab strip left the window showing one
    /// CPL and editing another; the navigator owns this, so panels route
    /// through it rather than keeping a second selection of their own.
    func selectComposition(_ id: UUID) {
        model.requestCompositionSelection(id)
        objectWillChange.send()
    }

    /// Reel spans in seconds. Same shape as AlphaSub's, because
    /// `PlaybackEngine.reelBoundaries` and the waveform's reel tinting both
    /// consume it as `(start, end)` pairs.
    var dcpReelBoundaries: [(start: Double, end: Double, index: Int)] {
        guard let composition = dcpComposition else { return [] }
        let rate = composition.editRate
        guard rate > 0 else { return [] }

        return zip(composition.reelOffsets, composition.reels).enumerated().map {
            index, pair in
            let (offset, reel) = pair
            return (Double(offset) / rate,
                    Double(offset + reel.durationEditUnits) / rate,
                    index)
        }
    }

    // MARK: Tracks
    //
    // The panels read `subtitleDocument.tracks` to populate menus and to decide
    // what can be assigned to a reel. `DCPSubtitleSource` carries everything
    // they actually read — id, name, language, cue count — so the shim
    // materialises Tracks from the store rather than keeping a second copy.

    struct SubtitleDocumentShim {
        var tracks: [Track]
    }

    /// Settable, because the settings sheet writes a whole edited track back
    /// with `subtitleDocument.tracks[i] = track`. The setter diffs by track ID
    /// rather than by position, so a reordering store never mismatches an
    /// index the sheet captured earlier.
    var subtitleDocument: SubtitleDocumentShim {
        get {
            SubtitleDocumentShim(tracks: store.project.subtitleSources.compactMap { source in
                store.track(for: source.id)
                    ?? Track(id: source.id, name: source.name,
                             language: LanguageCode(source.language))
            })
        }
        set {
            for track in newValue.tracks {
                store.updateTrack(track)
            }
            model.markDirty()
            objectWillChange.send()
        }
    }

    @Published var selectedTrackIndex: Int?

    var currentTrack: Track? {
        guard let index = selectedTrackIndex else { return nil }
        let tracks = subtitleDocument.tracks
        return tracks.indices.contains(index) ? tracks[index] : nil
    }

    @discardableResult
    func addPreparedSubtitleTrack(_ track: Track) -> UUID {
        let source = DCPSubtitleSource(
            id: track.id,
            name: track.name,
            language: track.language.rawValue,
            origin: .embedded(entry: DCPProjectArchive.embeddedEntry(for: track.id)),
            style: DCPSubtitleStyle.extract(from: track),
            cachedCueCount: track.subtitles.count)
        store.addSource(source, track: track)
        model.markDirty()
        objectWillChange.send()
        return track.id
    }

    @discardableResult
    func addEmptyDCPSubtitleTrack(language: LanguageCode, trulyEmpty: Bool = false) -> UUID {
        let tag = language.rawValue
        let id = store.addEmptySource(name: tag.uppercased(), language: tag)
        model.markDirty()
        objectWillChange.send()
        return id
    }

    func stampReelAssignment(trackID: UUID, reelIndex: Int, compositionUUID: UUID) {
        store.assign(sourceID: trackID, toReel: reelIndex, of: compositionUUID)
        model.markDirty()
        objectWillChange.send()
    }

    /// Composition markers for the composition being written, keyed by reel.
    ///
    /// Delegates to the planner's rule rather than re-deriving it here: this
    /// panel and the planner are two ways to write the same package, and when
    /// they disagreed the panel shipped a Bv2.1 DCP with no marker track that
    /// easyDCP then rejected.
    func markersForExport(composition: DCPComposition,
                          warnings: inout [String]) -> [Int: DCPMarkerSet] {
        DCPExportPlanner.markersForWriting(project: store.project,
                                           composition: composition,
                                           warnings: &warnings)
    }

    /// The project's profile, spelled the way the toolbar spells it — so the
    /// export dialog cannot describe the package differently from the window
    /// that owns it.
    var profileDisplayName: String { store.project.profile.displayName }

    /// The project's constraint profile, for the export request.
    var profile: DCPProfile { store.project.profile }

    /// The project's audio routing, which drives both the CPL's
    /// MainSoundConfiguration and the MXF's MCA labelling.
    var audioRouting: DCPAudioRouting? { store.project.audioRouting }

    /// What `slot` of `reel` holds, as the Assets bin names it (#30).
    func essence(_ slot: DCPEssenceSlot, of reel: DCPReel) -> DCPReelEssence? {
        store.project.essence(slot, of: reel)
    }

    /// The pointer is over the Bin row `id` in the Composition pane (nil:
    /// over none) — lights the row in the Assets.
    func hoverEssence(_ id: UUID?) { model.assetLink.hover(id) }

    /// The pointer left the slot of Bin row `id`.
    func endHoverEssence(_ id: UUID) { model.assetLink.endHover(id) }

    /// A slot clicked in the Composition pane selects its Bin row.
    func selectEssence(_ id: UUID) { model.assetLink.select(id, in: model) }

    /// Import Video… from a reel's picture slot: the linked video (and its
    /// sound) go on that reel only.
    func importVideo(forReel reelIndex: Int, of compositionID: UUID) {
        model.createPictureFromVideo(placingOn: ReelPlacementTarget(compositionID: compositionID,
                                                                    reelIndex: reelIndex))
    }

    /// A WAV put on a reel's sound slot: Import Audio, then onto that reel only
    /// — see `AlphaDCPModel.beginAudioImport`.
    func importSound(assetID: UUID, reelIndex: Int, compositionID: UUID) {
        guard let asset = store.project.assetPool.asset(id: assetID) else { return }
        model.importSound(of: asset, placingOn: ReelPlacementTarget(compositionID: compositionID,
                                                                    reelIndex: reelIndex))
    }

    // MARK: Fonts

    /// Font data to embed, preferring a named family and otherwise whatever the
    /// tracks ask for. Mirrors AlphaSub's resolution order so an exported
    /// package embeds the same bytes.
    func loadFontData(preferredName: String?, tracks: [Track]) -> Data? {
        var candidates: [String] = []
        if let preferredName { candidates.append(preferredName) }
        for track in tracks {
            if let id = track.metadata["dcp_font_id"] { candidates.append(id) }
            if let uri = track.metadata["dcp_font_uri"] {
                candidates.append((uri as NSString).deletingPathExtension)
            }
        }
        candidates.append("Arial")

        for family in candidates {
            guard let font = NSFont(name: family, size: 42) else { continue }
            guard let url = CTFontCopyAttribute(font, kCTFontURLAttribute) as? URL else { continue }
            if let data = try? Data(contentsOf: url) { return data }
        }
        return nil
    }

    // MARK: Naming
    //
    // The naming helper opens from the name it fills — see
    // `AlphaDCPModel+PackageName`.

    func openNamingHelper(for target: NamingTarget) { model.openNamingHelper(for: target) }

    /// The ISDCF name proposed in an unnamed CPL's empty title field.
    func proposedName(for composition: DCPComposition) -> String {
        model.proposedName(for: composition)
    }

    /// The titles copied CPLs were copied from — see
    /// `AlphaDCPModel.copiedCPLTitles`.
    var copiedCPLTitles: [UUID: String] { model.copiedCPLTitles }

    /// The reel editor copies CPLs too — see `AlphaDCPModel.noteCopy`.
    func noteCopy(_ copy: DCPComposition, of source: DCPComposition) {
        model.noteCopy(copy, of: source)
    }

    func noteNamingFocus(_ target: NamingTarget, focused: Bool) {
        model.noteNamingFocus(target, focused: focused)
    }

    /// An unnamed CPL takes the name proposed for it — see
    /// `AlphaDCPModel.useProposedName`. The Export window observes this
    /// object, not the model.
    func useProposedName(for id: UUID) {
        model.useProposedName(for: id)
        objectWillChange.send()
    }

    /// CPL titles written together — see `AlphaDCPModel.useNames`.
    func useNames(_ titles: [UUID: String]) {
        model.useNames(titles)
        objectWillChange.send()
    }

    /// A CPL's title was typed: what it states follows into the CPL's
    /// metadata — see `AlphaDCPModel.titleCommitted`.
    func titleCommitted(_ id: UUID, replacing old: String) {
        model.titleCommitted(id, replacing: old)
    }

    /// False while another sheet of the main window is up — see
    /// `AlphaDCPModel.canOpenNamingHelper`.
    var canOpenNamingHelper: Bool { model.canOpenNamingHelper }

    /// The package's name as the export writes it — see `ExportNaming`.
    var packageName: DCPPackageName.Resolution? { model.packageName }

    // MARK: Undo

    func snapshotForUndo(coalescingKey: String? = nil) {
        store.snapshotForUndo()
    }

    /// For a panel that changed the project through the store directly: the
    /// title bar, the Save state and the unsaved-changes question all hang
    /// off this, and the store itself tells nobody.
    func markDirty() {
        model.markDirty()
        objectWillChange.send()
    }

    // MARK: Import / playback
    //
    // Delegated to the app model, which owns the file-level operations and the
    // picture pipeline.

    @discardableResult
    func importDCPPackage(from url: URL) throws -> DCPPackageReader.ImportResult {
        try model.importDCPReturningResult(at: url)
    }

    func loadVideo(from url: URL) {
        // Not a package's sound: the routing goes by the file's own channels,
        // and a solo made on the package is not carried over to it.
        model.monitorSolo.follow(nil)
        model.monitorSolo.clear()
        model.playingPackageChannels = nil
        model.decodedSourceChannels = nil
        model.reextractAudio = nil
        // A load like any other: nothing emptied is to be reopened over it.
        model.emptiedByFollow = nil
        // The package's load is over once its sound is in: dropping its gate,
        // the load's token, keeps a re-read still running from putting the
        // package's sound back. A load still waiting for its sound keeps its
        // gate: that load ends the wait.
        if !model.isSoundPending { model.pictureClockGate = nil }
        model.loadReferenceMedia(from: url)
    }

    func startDCPPlayback(composition: DCPComposition,
                          contentKeys: [UUID: Data] = [:]) {
        model.startDCPPlayback(composition: composition, contentKeys: contentKeys)
    }

    /// Content keys of the package that was opened, as hex — what an export
    /// that rewraps encrypted source essence has to hand the writer.
    var sourceContentKeysHex: [UUID: String] { model.contentKeysHex }

    /// The same keys as raw bytes, for readers that try each in turn: QC has to
    /// open an encrypted subtitle asset to check its fonts, and without a key
    /// it can only report that it did not look.
    var sourceContentKeys: [Data] { Array(model.contentKeys.values) }
    /// The same keys by KeyId, for the QC to tell which ones a package needs.
    var sourceContentKeysByID: [UUID: Data] { model.contentKeys }
    /// The DCP the project was imported from, when it is still there.
    var importedPackageURL: URL? { model.importedPackageURL }

    func syncDCPPlaybackTimebase() {
        model.syncPlaybackTimebase(boundaries: dcpReelBoundaries)
    }

    /// A reel editor changed an asset (picture, sound or subtitle) on this
    /// composition: reload it in the player so the operator sees the fresh
    /// result. The model no-ops unless this CPL is the one on screen.
    func reelAssetsChanged(compositionID: UUID) {
        model.reloadCompositionPlaybackIfPlaying(compositionID)
    }

    // MARK: Appearance
    //
    // AlphaDCP has no house display settings, so these read the same
    // UserDefaults keys AlphaSub writes. A shared machine therefore shows the
    // same defaults in both apps, which is the least surprising behaviour.

    struct AppearanceShim { var fontName: String }
    struct DisplaySettingsShim { var lineSpacing: Double }

    var appearance: AppearanceShim {
        AppearanceShim(fontName: UserDefaults.standard.string(forKey: "SubtitleFontName") ?? "Arial")
    }

    var displaySettings: DisplaySettingsShim {
        let stored = UserDefaults.standard.double(forKey: "DCPLineHeight")
        return DisplaySettingsShim(lineSpacing: stored > 0 ? stored : 1.2)
    }
}
