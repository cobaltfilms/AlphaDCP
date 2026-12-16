import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AlphaSubDCPRead
import AlphaDCPKit

// MARK: - The Bin
//
// The asset pool as direct manipulation: media the user has
// brought into the project, before any of it is placed on a reel. Rows come
// straight from `store.project.assetPool.assets`; every mutation goes through
// the store with the standard `markDirty(); snapshotForUndo(); mutate()`
// sequence, so undo snapshots the batch import as one step.
//
// Two drag directions:
//   - In: Finder file URLs dropped anywhere on the view are imported through
//     `DCPAssetImporter`, which is batch-tolerant by design — one unreadable
//     file never aborts the batch. Failures are reported through the model's
//     warnings channel (the same one `importPoolAssets` uses), never a modal.
//   - Out: each row drags the asset's UUID under the `PoolAssetDrag` type, so
//     timeline essence lanes and reel slots can accept it — and can tell it
//     apart from a subtitle-source UUID, which travels as plain `.text`.

/// The drag payload shared by the Bin (source) and the timeline lanes and
/// reel slots (targets). Defined here so receivers match on one identifier.
enum PoolAssetDrag {

    /// In-app-only type; nothing is exported to other apps. Receivers should
    /// construct the same `UTType` from this identifier string.
    static let identifier = "be.cobaltfilms.alphadcp.poolasset"
    static let utType = UTType(exportedAs: identifier)

    /// Everything a receiver should declare it accepts. Plain text is in the
    /// list because a subtitle SOURCE is dragged by the same gesture and the
    /// receiver resolves which it is by id, not by type.
    static let acceptedTypes: [UTType] = [utType, .utf8PlainText, .plainText, .text]

    private static let acceptedIdentifiers: [String] =
        acceptedTypes.map(\.identifier)

    /// One payload shape for everything the Bin drags: the UUID as raw UTF-8,
    /// registered under BOTH the private type and plain text.
    ///
    /// This used to be `NSItemProvider(item:typeIdentifier:)` with an
    /// `NSString`, which lets Foundation choose the encoding — and for a
    /// private type it writes a property-list blob. The timeline reads its
    /// drag pasteboard synchronously (an AppKit view, not `.onDrop`), so
    /// `string(forType:)` came back nil, the id was lost, and the drop landed
    /// on a fallback path that could never resolve it: the reel highlighted
    /// and then nothing happened. `registerDataRepresentation` writes the
    /// bytes verbatim, so both a SwiftUI and an AppKit receiver read the same
    /// thing.
    static func provider(forID id: UUID) -> NSItemProvider {
        let provider = NSItemProvider()
        let data = Data(id.uuidString.utf8)
        for identifier in [utType.identifier, UTType.utf8PlainText.identifier] {
            // `.all`, not `.ownProcess`: an own-process item is provided
            // lazily and an AppKit drop reads its pasteboard synchronously
            // while the drag is still in flight. The payload is a UUID under a
            // private type — there is nothing to keep from other apps, and
            // nothing they could do with it.
            provider.registerDataRepresentation(forTypeIdentifier: identifier,
                                                visibility: .all) { completion in
                completion(data, nil)
                return nil
            }
        }
        return provider
    }

    static func provider(for asset: DCPPoolAsset) -> NSItemProvider {
        provider(forID: asset.id)
    }

    /// Whether a drop payload is one of ours at all — for `.onDrop`'s
    /// validation closure, which must answer before the id can be loaded.
    static func carriesID(_ providers: [NSItemProvider]) -> Bool {
        providers.contains { provider in
            acceptedIdentifiers.contains { provider.hasItemConformingToTypeIdentifier($0) }
        }
    }

    /// Pull a dragged UUID out of a drop payload: the id is the whole
    /// payload; the store resolves and validates it.
    static func loadID(from providers: [NSItemProvider],
                       then apply: @escaping (UUID) -> Void) -> Bool {
        for provider in providers {
            guard let identifier = acceptedIdentifiers.first(where: {
                provider.hasItemConformingToTypeIdentifier($0)
            }) else { continue }
            provider.loadDataRepresentation(forTypeIdentifier: identifier) { data, _ in
                guard let data, let id = decodeID(data) else { return }
                DispatchQueue.main.async { apply(id) }
            }
            return true
        }
        return false
    }

    /// A UUID out of raw drag bytes, tolerant of both spellings: the UTF-8
    /// `provider(forID:)` writes, and the property-list blob Foundation
    /// produces when something registers an `NSString` under a private type.
    static func decodeID(_ data: Data) -> UUID? {
        if let text = String(data: data, encoding: .utf8),
           let id = UUID(uuidString: text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return id
        }
        if let plist = try? PropertyListSerialization.propertyList(
            from: data, options: [], format: nil) as? String {
            return UUID(uuidString: plist)
        }
        return nil
    }

    /// Whether a dragged asset may land on a picture/sound essence target.
    /// Mirrors `DCPProjectStore.placePoolAsset`'s own rule: essence lanes
    /// take picture and sound, never subtitle — subtitles bind to reels as
    /// `DCPSubtitleSource`s instead. Receivers should check this at canDrop
    /// time so a refused drag shows the no-drop cursor, not a silent failure.
    static func canDropOnEssenceLane(_ kind: DCPAssetKind) -> Bool {
        kind != .subtitle
    }
}

// MARK: - Bin view

struct BinView: View {
    let store: DCPProjectStore
    @ObservedObject var model: AlphaDCPModel
    /// "Place on reel…" from a row's context menu: (assetID, reelIndex).
    /// The reel index is within a composition; the caller resolves which one
    /// (there is no per-view "current composition" state yet — see report).
    var onPlaceAsset: (UUID, Int, UUID) -> Void = { _, _, _ in }

    // Kind-differentiated import (user feedback: video, audio and subtitles
    // are imported through different flows). The Bin only OFFERS the actions;
    // the host owns what they do:
    //   - video/subtitles: `AssetImportService.openVideoPanel()` /
    //     `openSubtitlePanel()`, then `DCPAssetImporter.importAssets(at:)`.
    //   - audio: open the MCA settings sheet (`AudioImportSheet`), not a
    //     bare panel.
    // Defaults are no-ops so an unwired call site still compiles.
    var onImportVideo: () -> Void = {}
    var onImportAudio: () -> Void = {}
    var onImportSubtitles: () -> Void = {}
    var onRemoveSource: (UUID) -> Void = { _ in }
    /// Folder import stays in the view (it needs no host state); pass a
    /// closure to override. Nil falls back to the built-in folder panel.
    var onImportFolder: (() -> Void)?

    @State private var isFileDropTargeted = false
    /// The row the user last clicked: "this is the thing I am about to drag or
    /// place", and also what the Inspect tab shows. Held on the model rather
    /// than here, so the inspector on the far side of the window can read it.
    private var selectedAssetID: UUID? {
        get { model.selectedBinItemID }
        nonmutating set {
            model.selectedBinItemID = newValue
            // Every way a row is chosen passes here; the list then takes the
            // keyboard, for Delete.
            if newValue != nil, !rename.isEditing { listFocused = true }
        }
    }
    @FocusState private var listFocused: Bool
    /// The row currently being dragged. `.onDrag` gives no "ended" callback,
    /// so this is cleared when the drag's preview is released — see the
    /// comment at the call site.
    @State private var draggingAssetID: UUID?
    /// The asset whose name is being edited in place, and the text so far —
    /// a pending edit until it is written (see `AssetRenameDraft`).
    @StateObject private var rename = AssetRenameDraft()
    @FocusState private var renameFieldFocused: Bool
    /// The timeline's and the Composition pane's pointer into this list
    /// (#30). NOT observed here: each row's ground listens for its own row
    /// (`BinRowGround`), so a hover redraws one or two grounds and never
    /// this list's body.
    private let link: AssetLink
    /// The rows on screen, kept by their grounds as they appear and go —
    /// a plain box, so keeping it current redraws nothing.
    @State private var visibleRows = BinVisibleRows()

    init(store: DCPProjectStore,
         model: AlphaDCPModel,
         onPlaceAsset: @escaping (UUID, Int, UUID) -> Void = { _, _, _ in },
         onImportVideo: @escaping () -> Void = {},
         onImportAudio: @escaping () -> Void = {},
         onImportSubtitles: @escaping () -> Void = {},
         onRemoveSource: @escaping (UUID) -> Void = { _ in },
         onImportFolder: (() -> Void)? = nil) {
        self.store = store
        self.model = model
        self.link = model.assetLink
        self.onPlaceAsset = onPlaceAsset
        self.onImportVideo = onImportVideo
        self.onImportAudio = onImportAudio
        self.onImportSubtitles = onImportSubtitles
        self.onRemoveSource = onRemoveSource
        self.onImportFolder = onImportFolder
    }

    private var assets: [DCPPoolAsset] { store.project.assetPool.assets }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if assets.isEmpty && store.project.subtitleSources.isEmpty
                && (store.project.soundSources ?? []).isEmpty
                && (store.project.pictureSources ?? []).isEmpty {
                emptyState
            } else {
                // Worked out once per redraw and handed to every row: each row
                // asking for it walked every reel of every CPL again.
                assetList(encrypted: model.exportEncryptedItems)
            }
        }
        // The whole pane is the drop target — dropping on a row, a section
        // header, or the empty state all mean the same thing: import.
        .onDrop(of: [.fileURL], isTargeted: $isFileDropTargeted) { providers in
            importDroppedFiles(providers)
        }
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack {
            // Everything the pane lists: linked sound and picture sources are
            // rows too, and leaving them out made the count disagree with the
            // list under it.
            let total = assets.count + store.project.subtitleSources.count
                + (store.project.soundSources ?? []).count
                + (store.project.pictureSources ?? []).count
            Text(total == 1 ? "1 asset" : "\(total) assets")
                .foregroundStyle(.secondary)
                .font(.callout)
            Spacer()
            Menu {
                // Import is differentiated by kind: video and subtitles use
                // the regular open panels, audio goes through the MCA
                // settings sheet — the host decides, the Bin only offers.
                Button("Import Video…", action: onImportVideo)
                Button("Import Audio…", action: onImportAudio)
                Button("Import Subtitles…", action: onImportSubtitles)
                Divider()
                Button("Import Folder…") {
                    if let onImportFolder {
                        onImportFolder()
                    } else {
                        importViaPanel(directories: true)
                    }
                }
            } label: {
                Image(systemName: "plus")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(Text("Import video, audio, or subtitle assets into the bin"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    // MARK: Asset list

    /// - Parameter encrypted: what the export will encrypt — the project's
    ///   "Encrypt DCP at Export" applied to what sits on the reels (GitHub
    ///   issue cobaltfilms/AlphaDCP#9).
    private func assetList(encrypted: DCPExportEncryption.EncryptedItems) -> some View {
        ScrollViewReader { proxy in
        List {
            ForEach(DCPPoolAssetSection.allCases) { section in
                let sectionAssets = assets.filter { $0.kind == section.kind }
                // Sound sources are the sound an operator imported: linked
                // WAVs, written as a track file per reel at export. They list
                // with the sound they are, not in a section of their own.
                let soundSources = section.kind == .sound ? (store.project.soundSources ?? []) : []
                let pictureSources = section.kind == .picture ? (store.project.pictureSources ?? []) : []
                if !sectionAssets.isEmpty || !soundSources.isEmpty || !pictureSources.isEmpty {
                    // A mix delivered as mono stems is one asset, shown as one
                    // row with its stems inside — see `stemGroupRow`.
                    let groups = section.kind == .sound ? store.project.assetPool.stemGroups() : []
                    let grouped = Set(groups.flatMap { $0.assets.map(\.id) })
                    let loose = sectionAssets.filter { !grouped.contains($0.id) }
                    Section {
                        ForEach(pictureSources) { source in
                            pictureSourceRow(source, encrypted: encrypted)
                        }
                        ForEach(soundSources) { source in
                            soundSourceRow(source, encrypted: encrypted)
                        }
                        ForEach(loose) { asset in
                            row(for: asset, encrypted: encrypted)
                        }
                        ForEach(groups) { group in
                            stemGroupRow(group, encrypted: encrypted)
                        }
                    } header: {
                        HStack {
                            Image(systemName: section.symbol)
                                .foregroundStyle(section.colour)
                            Text(section.title)
                            Spacer()
                            Text(verbatim: "\(pictureSources.count + soundSources.count + loose.count + groups.count)")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            subtitleSourcesSection(encrypted: encrypted)
        }
        .listStyle(.sidebar)
        // A sidebar list paints the window's vibrant material behind its rows,
        // so the pane let whatever was behind the window show through — the
        // only panel that did (#1). Hidden, the navigator's own panel surface
        // shows.
        .scrollContentBackground(.hidden)
        .background(Theme.panel)
        // Delete (⌫) or forward delete removes the selected row — what each
        // row's "Remove from…" item does. The rows select by a tap, not
        // through the List, so the tap also gives the list the keyboard: no
        // Delete reaches a list that never had it. A name being typed keeps
        // its own Delete, the text field being the one with the keyboard.
        .focusable()
        .focusEffectDisabled()
        .focused($listFocused)
        .onDeleteCommand { removeSelectedItem() }
        // A clip clicked on the timeline or in the Composition pane brings
        // its row into view — only when it is not in view already, and by as
        // little as it takes (no anchor), so clicking clip after clip does
        // not re-centre the list each time.
        .onReceive(link.$revealSerial.dropFirst()) { _ in
            guard let id = link.revealID, visibleRows.needsScroll(to: id) else { return }
            withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id) }
        }
        // The Bin is not there while the navigator shows another tab: a clip
        // clicked then selected (or pointed at) a row nobody could see.
        // Coming back to Assets shows it.
        .onAppear {
            guard let id = BinVisibleRows.rowToShow(revealed: link.revealedID, selected: selectedAssetID)
            else { return }
            // Once the list has laid its first rows out.
            DispatchQueue.main.async {
                if visibleRows.needsScroll(to: id) { proxy.scrollTo(id) }
            }
        }
        // Leaving the Bin with a name half typed writes it, as clicking
        // elsewhere does.
        .onDisappear {
            if rename.isEditing { rename.commit() }
        }
        }
    }

    /// A row's ground: the selection — accent fill and outline — or, when the
    /// row's essence is under the pointer on the timeline or in the
    /// Composition pane, a lighter accent fill and a thinner outline (#30).
    private func rowBackground(for id: UUID) -> some View {
        BinRowGround(id: id, selected: selectedAssetID == id, link: link, visibleRows: visibleRows)
    }

    /// Authored subtitle sources.
    ///
    /// These are not pool assets — a source is a project entity with cues,
    /// whereas the pool holds files — but they belong here rather than in the
    /// Reels outline, because from the user's side both answer "what do I have
    /// to place on a reel?". The outline is for package structure.
    @ViewBuilder
    private func subtitleSourcesSection(encrypted: DCPExportEncryption.EncryptedItems) -> some View {
        let sources = store.project.subtitleSources
        if !sources.isEmpty {
            Section {
                ForEach(sources) { source in
                    HStack(spacing: 8) {
                        Image(systemName: source.origin.isPassthrough
                              ? "lock.doc" : "captions.bubble.fill")
                            .foregroundStyle(source.origin.isPassthrough
                                             ? AnyShapeStyle(DCPPalette.passthrough)
                                             : AnyShapeStyle(DCPPalette.subtitle))
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(source.name)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(sourceDetail(source))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if encrypted.contains(sourceID: source.id) {
                            ExportEncryptionBadge()
                        }
                    }
                    .padding(.vertical, 2)
                    .padding(.horizontal, 6)
                    .background { rowBackground(for: source.id) }
                    .scaleEffect(draggingAssetID == source.id ? 1.02 : 1)
                    .shadow(color: .black.opacity(draggingAssetID == source.id ? 0.45 : 0),
                            radius: draggingAssetID == source.id ? 8 : 0, y: 3)
                    .opacity(draggingAssetID == source.id ? 0.85 : 1)
                    .animation(.easeOut(duration: 0.12), value: draggingAssetID)
                    .animation(.easeOut(duration: 0.12), value: selectedAssetID)
                    .contentShape(Rectangle())
                    .onTapGesture { selectedAssetID = source.id }
                    // The findings strip can say "spot 19 is 13 frames long";
                    // it cannot fix it. This is where a finding leads
                    // somewhere — the track opens in AlphaSUB and every save
                    // over there lands back in this project.
                    .contextMenu {
                        // The same "Place on Reel" the pool assets offer.
                        // Without it a subtitle source could only be bound
                        // inside the reel editor sheet: right-clicking the
                        // subtitle you wanted to add to a CPL offered no way to
                        // add it, and dragging it reported that it could not go
                        // there. Assigning a subtitle to a CPL is the app's
                        // central gesture — it needs to work where the subtitle
                        // is.
                        placeOnReelMenu(sourceID: source.id)

                        // Font, size, colour, outline and position — what an
                        // SRT never states and a DCP subtitle must. Offered
                        // here as well as after an import, because the look
                        // is usually judged once the cues are on a picture.
                        Button {
                            model.formatSubtitles([source.id])
                        } label: {
                            Label("Subtitle Formatting…", systemImage: "textformat")
                        }
                        // Only when the cues really are an hour (or ten) past
                        // a film that starts at zero.
                        if model.subtitleHourOffset(for: source.id) != nil {
                            Button {
                                model.rebaseSubtitleTimebase(source.id)
                            } label: {
                                Label("Rebase Timecode to 00:00:00:00", systemImage: "clock.arrow.circlepath")
                            }
                        }

                        // Subtitles are essence like any other, and this is
                        // where the question is asked. The Bin's picture and
                        // sound assets have offered it all along; the subtitle
                        // rows are a different row type and never got it, so
                        // the one asset whose insides you actually want to read
                        // — the 428-7 XML, its fonts and its PNGs — was the one
                        // you could not unwrap.
                        if let mxf = source.unwrappableMXF(in: store.project) {
                            Divider()
                            Button("Unwrap Essence\u{2026}") {
                                model.unwrapEssence(ofAssetAt: mxf)
                            }
                        }

                        Divider()
                        if model.linkedSubtitles.contains(source.id) {
                            Label("Editing in AlphaSUB", systemImage: "link")
                            Button("Stop Taking Corrections") {
                                model.stopEditingInAlphaSub(sourceID: source.id)
                            }
                        } else if model.alphaSubIsInstalled {
                            Button("Edit in AlphaSUB…") {
                                model.editInAlphaSub(sourceID: source.id)
                            }
                        } else {
                            // Never a dead menu item: the moment the user
                            // wants the other app is the moment to offer it.
                            Button("Get AlphaSUB to Edit Subtitles…") {
                                if let url = URL(string: "https://alpha-sub.com") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                        }
                        Divider()
                        EncryptAtExportMenuItem(model: model)
                        Divider()
                        Button("Remove from Project", role: .destructive) {
                            onRemoveSource(source.id)
                        }
                    }
                    // Drag onto a reel's subtitle slot to bind it. The id is
                    // the whole payload; the store resolves and validates.
                    .onDrag {
                        selectedAssetID = source.id
                        draggingAssetID = source.id
                        // The same payload a pool asset travels as, so every
                        // receiver has one code path and the id survives an
                        // AppKit pasteboard read.
                        return PoolAssetDrag.provider(forID: source.id)
                    } preview: {
                        sourceDragPreview(source)
                    }
                }
            } header: {
                HStack {
                    Image(systemName: "captions.bubble")
                        .foregroundStyle(DCPPalette.subtitle)
                    Text("Subtitle Sources")
                    Spacer()
                    Text(verbatim: "\(sources.count)")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// "DCP SMPTE · EN · 48 cues · reel 2"
    private func sourceDetail(_ source: DCPSubtitleSource) -> String {
        var parts: [String] = []
        if let format = source.formatLabel { parts.append(format) }
        if !source.language.isEmpty { parts.append(source.language.uppercased()) }
        let cueCount = "\(source.cachedCueCount)"
        parts.append(String(localized: "\(cueCount) cues"))
        if let reel = source.binding.reelIndex {
            let number = "\(reel + 1)"
            parts.append(String(localized: "reel \(number)"))
        }
        return parts.joined(separator: " · ")
    }

    private func row(for asset: DCPPoolAsset,
                     encrypted: DCPExportEncryption.EncryptedItems) -> some View {
        HStack(spacing: 8) {
            Image(systemName: DCPPoolAssetSection.symbol(for: asset.kind))
                .foregroundStyle(DCPPoolAssetSection.colour(for: asset.kind))
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                if rename.assetID == asset.id {
                    TextField("", text: $rename.text)
                        .textFieldStyle(.roundedBorder)
                        .font(.body)
                        .focused($renameFieldFocused)
                        .onSubmit { rename.commit() }
                        .onExitCommand { rename.cancel() }
                        .onChange(of: renameFieldFocused) { _, focused in
                            if !focused && rename.assetID == asset.id { rename.commit() }
                        }
                } else {
                    Text(asset.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                // The probe's own essence string ("JPEG 2000 pictures", "PCM
                // audio") — shown for transparency, per the pool's design.
                // Once the asset has been renamed the file it stands for is
                // shown beside it: a friendlier name must not hide which
                // essence is actually being referenced.
                if asset.isRenamed {
                    Text(asset.fileName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else if !asset.essenceTypeLabel.isEmpty {
                    Text(asset.localizedEssenceTypeLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 1) {
                Text(asset.formattedDuration)
                    .font(.caption.monospacedDigit())
                Text(rateLabel(for: asset))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if asset.isEncrypted {
                // A lock glyph, never a tint: encryption is a state, and
                // colour already means kind. The key-ID prefix identifies the
                // content key a KDM would need to cover — never key material.
                HStack(spacing: 3) {
                    Image(systemName: "lock.fill")
                    if let keyID = asset.keyID {
                        Text(String(keyID.uuidString.prefix(8)))
                            .font(.caption2.monospaced())
                    }
                }
                .foregroundStyle(.secondary)
                .help(Text("Encrypted — content key ID \(asset.keyID?.uuidString ?? "unknown")"))
            }
            if encrypted.contains(path: asset.path) {
                ExportEncryptionBadge()
            }
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 6)
        .background { rowBackground(for: asset.id) }
        // The row lifts and casts a shadow while it is being dragged, so the
        // thing under the cursor is visibly the thing you picked up. Without
        // it the list looks inert and a drag reads as a failed click.
        .scaleEffect(draggingAssetID == asset.id ? 1.02 : 1)
        .shadow(color: .black.opacity(draggingAssetID == asset.id ? 0.45 : 0),
                radius: draggingAssetID == asset.id ? 8 : 0, y: 3)
        .opacity(draggingAssetID == asset.id ? 0.85 : 1)
        .animation(.easeOut(duration: 0.12), value: draggingAssetID)
        .animation(.easeOut(duration: 0.12), value: selectedAssetID)
        .contentShape(Rectangle())
        // A click selects; the second click of a double-click renames, as
        // Rename… does (#16). Read off the event rather than with a
        // count-2 gesture, which would hold every single click back until
        // the double-click interval had passed.
        .onTapGesture {
            selectedAssetID = asset.id
            if BinRowClick.action(clickCount: BinRowClick.clickCount(of: NSApp.currentEvent)) == .rename {
                beginRename(asset)
            }
        }
        .onDrag {
            // Dragging implies selecting: you cannot drag something you have
            // not picked, and doing both makes the source obvious once the
            // row is under the cursor rather than under the pointer.
            selectedAssetID = asset.id
            draggingAssetID = asset.id
            return PoolAssetDrag.provider(for: asset)
        } preview: {
            dragPreview(for: asset)
        }
        .contextMenu { contextMenu(for: asset) }
    }

    /// A mix delivered as mono stems — "…_A01_L.wav" to "…_A01_Rs.wav" — as the
    /// one sound asset it is, with the stems inside.
    ///
    /// The stems sat here as six sounds of the same length, next to MXFs that
    /// each were a whole soundtrack; nothing said the six were one 5.1.
    /// Dragging the group drags its first stem, and a stem dropped on a sound
    /// slot brings its whole set into Import Audio for that reel.
    @ViewBuilder
    private func stemGroupRow(_ group: DCPStemGroup,
                              encrypted: DCPExportEncryption.EncryptedItems) -> some View {
        let lead = group.assets[0]
        let layout = group.layout.displayName
        let stemsText = "\(group.assets.count)"
        DisclosureGroup {
            ForEach(group.assets) { asset in
                row(for: asset, encrypted: encrypted)
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "square.stack.3d.up.fill")
                    .foregroundStyle(DCPPoolAssetSection.colour(for: .sound))
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: group.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(String(localized: "\(layout) · \(stemsText) mono WAV stems"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 1) {
                    Text(lead.formattedDuration)
                        .font(.caption.monospacedDigit())
                    Text(verbatim: layout)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
            .onTapGesture { selectedAssetID = lead.id }
            .onDrag {
                selectedAssetID = lead.id
                return PoolAssetDrag.provider(for: lead)
            } preview: {
                stemGroupDragPreview(group)
            }
            .help(String(localized: "One mix delivered as mono WAVs named by channel. Import it as a sound asset, or drag it onto a reel's sound slot to import it for that reel."))
            .contextMenu {
                Button("Import as Sound Asset…") { model.importSound(of: lead) }
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting(
                        group.assets.map { URL(fileURLWithPath: $0.path) })
                }
                Divider()
                Button(String(localized: "Remove All \(stemsText) Stems from Assets")) {
                    store.snapshotForUndo()
                    for asset in group.assets { store.removePoolAsset(asset.id) }
                    model.markDirty()
                }
            }
        }
    }

    /// A sound source: the WAVs Import Audio routed, linked into the project.
    /// Dragged onto a reel's sound slot it goes on that reel; the track file
    /// is written for that reel's span when the DCP is exported.
    /// A linked video: what it becomes, and that it is encoded at export.
    /// Settings… re-opens Import Video on it — nothing was encoded, so a
    /// colour or crop changed now costs nothing.
    private func pictureSourceRow(_ source: DCPPictureSource,
                                  encrypted: DCPExportEncryption.EncryptedItems) -> some View {
        let size = source.aspect.size(in: source.container)
        let shape = "\(source.container.namingTag) \(source.aspect.namingTag) \(size.width)×\(size.height)"
        return HStack(spacing: 8) {
            Image(systemName: "link")
                .foregroundStyle(DCPPoolAssetSection.colour(for: .picture))
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: source.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(String(localized: "Video → \(shape) · encoded at export"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Text(verbatim: Self.clock(source.durationSeconds))
                .font(.caption.monospacedDigit())
            if encrypted.contains(sourceID: source.id) {
                ExportEncryptionBadge()
            }
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 6)
        .background { rowBackground(for: source.id) }
        .contentShape(Rectangle())
        .onTapGesture { selectedAssetID = source.id }
        .onDrag {
            selectedAssetID = source.id
            return PoolAssetDrag.provider(forID: source.id)
        }
        .contextMenu {
            placeOnReelMenu(sourceID: source.id)
            Button("Settings…") { model.editPictureSource(source.id) }
            Divider()
            EncryptAtExportMenuItem(model: model)
            Divider()
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: source.path)])
            }
            Divider()
            Button("Remove from Project", role: .destructive) {
                store.snapshotForUndo()
                store.removePictureSource(source.id)
                model.markDirty()
            }
        }
    }

    private func soundSourceRow(_ source: DCPSoundSource,
                                encrypted: DCPExportEncryption.EncryptedItems) -> some View {
        let files = source.routing.sourceFiles()
        let filesText = "\(files.count)"
        let layout = source.layout.displayName
        let fromVideo = files.first.map { DCPVideoAudio.isVideoContainer($0.path) } ?? false
        let videoName = files.first?.lastPathComponent ?? ""
        return HStack(spacing: 8) {
            Image(systemName: "link")
                .foregroundStyle(DCPPoolAssetSection.colour(for: .sound))
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: source.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(fromVideo
                     ? String(localized: "\(layout) · from “\(videoName)” · written at export")
                     : String(localized: "\(layout) · \(filesText) WAV · written at export"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Text(verbatim: Self.clock(source.durationSeconds))
                .font(.caption.monospacedDigit())
            if encrypted.contains(sourceID: source.id) {
                ExportEncryptionBadge()
            }
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 6)
        .background { rowBackground(for: source.id) }
        .contentShape(Rectangle())
        .onTapGesture { selectedAssetID = source.id }
        .onDrag {
            selectedAssetID = source.id
            return PoolAssetDrag.provider(forID: source.id)
        }
        .contextMenu {
            placeOnReelMenu(sourceID: source.id)
            // Which file feeds each channel, and the layout: Import Audio,
            // reopened on this sound (#18). Not "routing": that word is the
            // monitoring matrix of the Audio Routing window, which changes
            // what is heard and nothing in the package.
            Button("Edit Audio Channels…") { model.editChannels(of: source.id) }
                .help(String(localized: "Change which file feeds each channel, replace a file, or change the layout. Every reel this sound is on keeps it."))
            Divider()
            EncryptAtExportMenuItem(model: model)
            Divider()
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting(source.routing.sourceFiles())
            }
            Divider()
            Button("Remove from Project", role: .destructive) {
                store.snapshotForUndo()
                store.removeSoundSource(source.id)
                model.markDirty()
            }
        }
    }

    /// "1:19:00" — a source's length before it has an edit rate.
    private static func clock(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
    }

    private func stemGroupDragPreview(_ group: DCPStemGroup) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "square.stack.3d.up.fill")
                .foregroundStyle(DCPPoolAssetSection.colour(for: .sound))
            Text(verbatim: "\(group.name) — \(group.layout.displayName)")
                .lineLimit(1)
                .truncationMode(.middle)
                .font(.callout)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
        .overlay {
            Capsule().strokeBorder(DCPPoolAssetSection.colour(for: .sound).opacity(0.6), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
    }

    /// What travels under the cursor.
    ///
    /// A named, kind-coloured chip rather than a snapshot of the row: the row
    /// is full-width and mostly empty space, so its snapshot reads as a grey
    /// smear over the timeline it is being dropped onto.
    @ViewBuilder
    private func dragPreview(for asset: DCPPoolAsset) -> some View {
        HStack(spacing: 6) {
            Image(systemName: DCPPoolAssetSection.symbol(for: asset.kind))
                .foregroundStyle(DCPPoolAssetSection.colour(for: asset.kind))
            Text(asset.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .font(.callout)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
        .overlay {
            Capsule().strokeBorder(DCPPoolAssetSection.colour(for: asset.kind).opacity(0.6),
                                   lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
        // AppKit gives no drag-ended callback through `.onDrag`, so the lift
        // is cleared when the preview goes away. Missing it would leave a row
        // permanently raised after a cancelled drag.
        .onDisappear { draggingAssetID = nil }
    }

    /// Same chip as a pool asset's, in the subtitle hue.
    @ViewBuilder
    private func sourceDragPreview(_ source: DCPSubtitleSource) -> some View {
        HStack(spacing: 6) {
            Image(systemName: source.origin.isPassthrough ? "lock.doc" : "captions.bubble.fill")
                .foregroundStyle(DCPPalette.subtitle)
            Text(source.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .font(.callout)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
        .overlay { Capsule().strokeBorder(DCPPalette.subtitle.opacity(0.6), lineWidth: 1) }
        .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
        .onDisappear { draggingAssetID = nil }
    }

    /// The rate line under the duration, per kind.
    ///
    /// - Picture: edit rate IS the frame rate, so "fps" is honest. Ideally
    ///   this row would also carry resolution/aspect, but neither
    ///   `DCPPoolAsset` nor `MXFProbe.Result` exposes them — the essence
    ///   label on the left ("JPEG 2000 pictures"…) is the most specific
    ///   thing known about a picture asset today.
    /// - Sound: a loose WAV records its sampling rate (48 000/1), so it reads
    ///   in Hz. A sound MXF is wrapped at the package's picture rate, so it
    ///   reads in fps like everything else — see
    ///   `DCPPoolAsset.editRateIsSamplingRate`. Channel count is likewise not
    ///   probed into the model, so it cannot be shown.
    private func rateLabel(for asset: DCPPoolAsset) -> String {
        // "fps" is translated (French writes i/s, as every other rate in the
        // app does); Hz is Hz everywhere.
        let unit = asset.editRateIsSamplingRate ? "Hz" : String(localized: "fps")
        return "\(asset.editRateNum)/\(asset.editRateDen) \(unit)"
    }

    /// "Place on Reel ▸ …" for anything the host's `onPlaceAsset` can bind —
    /// a pool asset or a subtitle source. The composition id travels with the
    /// choice, because placing on the merely-selected CPL put things on the
    /// wrong one.
    @ViewBuilder
    private func placeOnReelMenu(sourceID: UUID) -> some View {
        Menu("Place on Reel") {
            let compositions = store.project.compositions
            ForEach(compositions, id: \.uuid) { composition in
                // A CPL with no reels yet still offers reel 1: the host
                // appends the reel and places onto it. Listing nothing meant
                // the one CPL you most want to fill — a freshly created,
                // empty one — was the one the menu ignored.
                let count = max(composition.reels.count, 1)
                ForEach(0..<count, id: \.self) { reelIndex in
                    let isNew = reelIndex >= composition.reels.count
                    Button(reelLabel(reelIndex, composition: composition,
                                     isNew: isNew, showTitle: compositions.count > 1)) {
                        onPlaceAsset(sourceID, reelIndex, composition.uuid)
                    }
                }
            }
        }
        .disabled(store.project.compositions.isEmpty)
    }

    /// "Reel 2", "Reel 1 (new) — CPL 3 (EN)" — the CPL name only when there
    /// is more than one to tell apart.
    private func reelLabel(_ index: Int, composition: DCPComposition,
                           isNew: Bool, showTitle: Bool) -> String {
        let title = composition.title.isEmpty
            ? String(localized: "Untitled CPL") : composition.title
        // Whole sentences, not assembled fragments: the separator and the
        // order are a translator's choice, not ours.
        switch (isNew, showTitle) {
        case (true, true):   return String(localized: "Reel \(index + 1) (new) — \(title)")
        case (true, false):  return String(localized: "Reel \(index + 1) (new)")
        case (false, true):  return String(localized: "Reel \(index + 1) — \(title)")
        case (false, false): return String(localized: "Reel \(index + 1)")
        }
    }

    /// Delete on the selected row: the same removal as that row's context
    /// menu, whichever kind of row it is — one undo step.
    private func removeSelectedItem() {
        guard let id = selectedAssetID, !rename.isEditing else { return }
        let project = store.project
        if project.subtitleSources.contains(where: { $0.id == id }) {
            onRemoveSource(id)
        } else if (project.pictureSources ?? []).contains(where: { $0.id == id }) {
            store.snapshotForUndo()
            store.removePictureSource(id)
            model.markDirty()
        } else if (project.soundSources ?? []).contains(where: { $0.id == id }) {
            store.snapshotForUndo()
            store.removeSoundSource(id)
            model.markDirty()
        } else if let group = project.assetPool.stemGroups().first(where: { $0.assets.first?.id == id }) {
            // A stem group's row selects its lead stem and stands for all of
            // them, as its context menu's "Remove All … Stems" does.
            store.snapshotForUndo()
            for asset in group.assets { store.removePoolAsset(asset.id) }
            model.markDirty()
        } else if assets.contains(where: { $0.id == id }) {
            model.markDirty()
            store.snapshotForUndo()
            store.removePoolAsset(id)
        } else {
            return
        }
        model.selectedBinItemID = nil
    }

    @ViewBuilder
    private func contextMenu(for asset: DCPPoolAsset) -> some View {
        // Subtitles place as passthrough file references (the export ships
        // the MXF verbatim or rewrapped) — the store flags them authored so
        // they drive the composition-based export. An unwrapped WAV is
        // refused: it is a routing source, not reel essence
        // (`DCPPoolAsset.canPlaceOnReel`). The composition id travels with
        // the choice — the menu lists every CPL's reels, and placing on the
        // merely-selected one put the asset on the wrong CPL.
        if asset.canPlaceOnReel {
            placeOnReelMenu(sourceID: asset.id)
                .disabled(store.project.compositions.isEmpty)
                // A disabled item with no reason is a dead end.
                .help(store.project.compositions.isEmpty
                      ? String(localized: "There is no composition to place it on yet.")
                      : String(localized: "Place this asset on a reel."))
        } else {
            // A WAV becomes a sound asset through Import Audio, then goes on
            // the reels the operator puts it on. This item used to be greyed
            // out, pointing at a menu somewhere else.
            Button("Import as Sound Asset…") { model.editChannels(of: asset.id) }
                .help(String(localized: "Open Import Audio with this file: its channels are wrapped into one sound track file and added to Assets, ready to place on a reel."))
        }
        // A sound track file's channels are inside it (#18): said here, where
        // the question is asked, rather than by a missing entry.
        let channels = SoundChannelEditing.forBinItem(asset.id, in: store)
        if channels == .wrappedTrackFile {
            Button("Edit Audio Channels…") { model.editChannels(of: asset.id) }
                .disabled(!channels.isEnabled)
                .help(String(localized: "This sound track file is already wrapped: its channels and their layout are inside it. Unwrap Essence… gives its WAV back, to import again with another layout."))
        }

        Divider()

        // Essence files inside a DCP are named after a UUID. A project-local
        // name is the only way to tell "reel 3 VF mix" from
        // "AUDIO_4c603bb2-c94c-4f2f-8dc5-dd414071a548.mxf" at a glance. It
        // stays in the project — the package keeps the file names it has.
        Button("Rename\u{2026}") { beginRename(asset) }
        if asset.isRenamed {
            Button("Reset Name to File Name") { applyRename(asset.id, to: "") }
        }

        Divider()

        // Package-wide, and the item says so: the writer encrypts every track
        // file a package writes and has no per-asset choice. Offered on the
        // asset because that is where an easyDCP user looks for it.
        EncryptAtExportMenuItem(model: model)

        Divider()

        // Offered where the asset lives, because that is where the question is
        // asked: picture as a JPEG 2000 frame sequence, sound as WAV,
        // subtitles as their XML plus the fonts and PNGs they reference.
        Button("Unwrap Essence\u{2026}") {
            model.unwrapEssence(ofAssetAt: URL(fileURLWithPath: asset.path))
        }
        .disabled(URL(fileURLWithPath: asset.path).pathExtension.lowercased() != "mxf")

        Button("Reveal in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting(
                [URL(fileURLWithPath: asset.path)])
        }
        Button("Remove from Assets") {
            model.markDirty()
            store.snapshotForUndo()
            store.removePoolAsset(asset.id)
        }
    }

    // MARK: Renaming

    /// Rename… and a double-click on the row: one path. The draft is a
    /// pending edit from the moment the field opens, so a save, an export or
    /// quitting with the field still open writes what was typed.
    private func beginRename(_ asset: DCPPoolAsset) {
        let store = store
        let model = model
        rename.begin(assetID: asset.id, name: asset.name, registry: model.pendingEdits) { id, name in
            BinView.applyRename(id, to: name, store: store, model: model)
        }
        // The field has to exist before it can take focus.
        DispatchQueue.main.async { renameFieldFocused = true }
    }

    private func applyRename(_ id: UUID, to newName: String) {
        Self.applyRename(id, to: newName, store: store, model: model)
    }

    /// An empty name resets to the file name — `DCPAssetPool.rename` decides
    /// that, so the menu's "Reset" and an emptied field agree. An unchanged
    /// name is not an edit: no undo step, no dirty document.
    static func applyRename(_ id: UUID, to newName: String, store: DCPProjectStore, model: AlphaDCPModel) {
        guard let asset = store.project.assetPool.assets.first(where: { $0.id == id }),
              newName.trimmingCharacters(in: .whitespacesAndNewlines) != asset.name else { return }
        store.snapshotForUndo()
        store.renamePoolAsset(id, to: newName)
        model.markDirty()
    }

    // MARK: Empty state

    private var emptyState: some View {
        VStack(spacing: 16) {
            ContentUnavailableView {
                Label("No Assets", systemImage: "shippingbox")
            } description: {
                Text("Import video, audio, or subtitle files to place them on reels.")
            } actions: {
                Button("Import Video…", action: onImportVideo)
                Button("Import Audio…", action: onImportAudio)
                Button("Import Subtitles…", action: onImportSubtitles)
            }

            // The empty state is the first thing a new user sees; the dashed
            // zone teaches the drag workflow before there is a list to aim at.
            VStack(spacing: 6) {
                Image(systemName: "arrow.down.doc")
                    .font(.title2)
                Text("Drop video, audio, or subtitle files here")
                    .font(.callout)
            }
            .foregroundStyle(isFileDropTargeted ? Color.accentColor : .secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .stroke(
                        isFileDropTargeted ? Color.accentColor : Color.secondary.opacity(0.6),
                        style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
            }
            .padding(.horizontal, 20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Import

    private func importViaPanel(directories: Bool) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = directories
        panel.canChooseFiles = !directories
        panel.prompt = String(localized: "Import")
        panel.message = directories
            ? String(localized: "Choose folders whose MXF and timed-text files should be added to the bin.")
            : String(localized: "Choose MXF or timed-text files to add to the bin.")
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        importFiles(panel.urls.flatMap(expandedToImportableFiles))
    }

    private func importDroppedFiles(_ providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        guard !fileProviders.isEmpty else { return false }
        for provider in fileProviders {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                DispatchQueue.main.async {
                    self.importFiles(self.expandedToImportableFiles(url))
                }
            }
        }
        return true
    }

    private func expandedToImportableFiles(_ url: URL) -> [URL] {
        AssetImportService.expandedToImportableFiles(url)
    }

    private func importFiles(_ dropped: [URL]) {
        model.importFiles(dropped)
    }
}

// MARK: - Clicks on a row

/// What a click on a Bin row does. Before #16 a double-click did nothing a
/// single click did not: it selected the row (and showed it in Inspect) twice.
/// Selecting stays on every click; the second click of a double-click also
/// opens the name for editing.
enum BinRowClick: Equatable {
    case select
    case rename

    static func action(clickCount: Int) -> BinRowClick {
        clickCount == 2 ? .rename : .select
    }

    /// The click count of `event` when it is a mouse click, 1 otherwise.
    /// A row is also activated from the keyboard or by VoiceOver, and
    /// `clickCount` raises on any event that is not a mouse event.
    static func clickCount(of event: NSEvent?) -> Int {
        guard let event else { return 1 }
        switch event.type {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
            return event.clickCount
        default:
            return 1
        }
    }
}

// MARK: - Rows lit from elsewhere (#30)

/// The rows of the Bin on screen. A box rather than state: the rows report
/// as they appear and go, and that must not redraw the list.
final class BinVisibleRows {
    private(set) var ids: Set<UUID> = []

    func appeared(_ id: UUID) { ids.insert(id) }
    func disappeared(_ id: UUID) { ids.remove(id) }

    /// Whether bringing `id` into view needs a scroll.
    func needsScroll(to id: UUID) -> Bool { !ids.contains(id) }

    /// The row to bring into view when the Bin comes back: the one a click
    /// on a clip pointed at, else the selection.
    static func rowToShow(revealed: UUID?, selected: UUID?) -> UUID? {
        revealed ?? selected
    }
}

/// A Bin row's ground: the selection — accent fill and outline — or, when
/// the row's essence is under the pointer on the timeline or in the
/// Composition pane, or a click there pointed at it, a lighter fill and a
/// thinner outline.
///
/// It listens to `AssetLink` for its own row only and keeps the answer in
/// its own state: a hover crossing clips redraws the two grounds concerned,
/// not the list.
private struct BinRowGround: View {
    let id: UUID
    let selected: Bool
    let link: AssetLink
    let visibleRows: BinVisibleRows
    @State private var lit = false

    var body: some View {
        let linked = lit && !selected
        RoundedRectangle(cornerRadius: 6)
            .fill(selected ? AnyShapeStyle(Color.accentColor.opacity(0.22))
                  : linked ? AnyShapeStyle(Color.accentColor.opacity(0.12))
                  : AnyShapeStyle(Color.clear))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color.accentColor.opacity(selected ? 1 : 0.55),
                                  lineWidth: selected || linked ? 1 : 0)
            }
            .animation(.easeOut(duration: 0.1), value: linked)
            .onReceive(link.isLit(id)) { lit = $0 }
            .onAppear { visibleRows.appeared(id) }
            .onDisappear { visibleRows.disappeared(id) }
    }
}

// MARK: - Sections

/// The Bin's grouping: one section per asset kind, in package order. Kind
/// icon and colour come from `DCPPalette` so a row reads the same as the
/// timeline lane the asset will land on.
private enum DCPPoolAssetSection: CaseIterable, Identifiable {
    case picture, sound, subtitle

    var id: Self { self }

    var kind: DCPAssetKind {
        switch self {
        case .picture: return .picture
        case .sound: return .sound
        case .subtitle: return .subtitle
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .picture: return "Picture"
        case .sound: return "Sound"
        case .subtitle: return "Subtitles"
        }
    }

    var symbol: String { Self.symbol(for: kind) }
    var colour: Color { Self.colour(for: kind) }

    /// Icons match the timeline lane headers: film frame,
    /// waveform, text bubble — colour is never the only signal.
    static func symbol(for kind: DCPAssetKind) -> String {
        switch kind {
        case .picture: return "film"
        case .sound: return "waveform"
        case .subtitle: return "text.bubble"
        }
    }

    static func colour(for kind: DCPAssetKind) -> Color {
        switch kind {
        case .picture: return DCPPalette.picture
        case .sound: return DCPPalette.sound
        case .subtitle: return DCPPalette.subtitle
        }
    }
}

// MARK: - Essence label, translated

extension DCPPoolAsset {
    /// `essenceTypeLabel` in the interface language.
    ///
    /// The label is saved in the project in English ("MXF picture track",
    /// asdcp-info's "JPEG 2000 pictures"), so it cannot be translated where it
    /// is made without freezing one language into the file. It is looked up
    /// here instead; a label the catalog does not know is shown as it is.
    var localizedEssenceTypeLabel: String {
        Bundle.main.localizedString(forKey: essenceTypeLabel, value: essenceTypeLabel, table: nil)
    }
}
