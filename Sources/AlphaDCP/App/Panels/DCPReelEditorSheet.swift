import SwiftUI
import AppKit
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaSubLanguage
import AlphaDCPKit

// MARK: - DCP Reel & Asset Editor Sheet
//
// Authors or repairs the reel/asset graphs of the project's DCP compositions
// — one composition per CPL, edited through the CPL tabs at the top. The
// graph normally comes from importing a DCP folder (DCPPackageReader builds
// it from the CPL), but a user may also need to:
//   - assemble a multi-reel composition from loose MXF track files (no CPL),
//   - author several CPLs in one package (e.g. a language version per CPL),
//   - swap an asset's file (e.g. a re-rendered picture),
//   - split a long reel into two at a frame boundary,
//   - merge adjacent reels,
//   - reorder or remove reels.
//
// The sheet edits a working set of DCPCompositions, but every mutation
// writes straight through to `document.dcpCompositions` (persisted into the
// project's featureMetadata under DCPComposition.featureMetadataSetKey; the
// first composition also mirrors into the legacy singular key), so the DCP
// Authoring panel reflects assignments immediately — there is no Apply step
// to miss. Cancel restores the set captured when the editor opened. The
// export pipeline consumes arbitrary reels from each composition, so no
// writer changes are needed.

// MARK: - The reel / CPL editor
//
// One editor, two places to put it. It lives in the main window's centre pane
// (`DCPReelEditorPane`) and is also presented as a sheet from the DCP
// authoring panel, which is itself a window and cannot host it inline.
//
// There used to be a SECOND, thinner reel editor in the centre pane with its
// own add/move/duplicate buttons. Two editors for one job meant two places to
// look, two behaviours to keep in step, and a user who found the CPL tabs in
// one of them and not the other. This is the survivor because it is the
// superset: CPL tabs, content title, edit rate, language, split and merge.

/// The editor itself, with no window chrome. Both owners below render this;
/// neither adds or removes a control, so the two places cannot drift apart.
///
/// The model is passed IN rather than created here: whoever owns the window
/// owns the edit session, and Cancel has to act on the same model the user was
/// editing. A view that made its own would hand Cancel a fresh one.
struct ReelEditorContent: View {
    @ObservedObject var document: AlphaDCPDocument
    @ObservedObject var model: ReelEditorModel
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    /// One reel slot, for the drop highlight.
    struct DropSlot: Equatable {
        let reel: Int
        let kind: DCPAssetKind?
    }

    /// Which slot (or whole reel, `kind == nil`) a drag is currently over.
    @State var dropTargetSlot: DropSlot?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("DCP Reels, Assets & CPLs")
                    .font(.title3).bold()
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    // The standard belongs to the PROJECT, not to this editor.
                    // This used to be a second two-valued picker, and since the
                    // project distinguishes SMPTE 429 from SMPTE Bv2.1 it could
                    // silently drop a Bv2.1 project to plain 422: it wrote
                    // `composition.standard` and never touched `profile`, so the
                    // package went out without the constraint profile it claimed.
                    // Same defect the export panel had. One control, in the
                    // toolbar; every other place shows it.
                    HStack(spacing: 5) {
                        Text(document.profileDisplayName)
                            .font(.callout.weight(.medium))
                        Image(systemName: "lock.fill")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .help(String(localized: "Set in the toolbar — it applies to the whole package, so it is not a per-CPL choice."))
                    Text(verbatim: "\(model.composition.reels.count) reel(s) · \(totalDurationLabel)")
                        .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                }
            }

            // The tabs open into the page they edit: the selected tab is the
            // page's colour and is laid over its top edge (#44).
            VStack(alignment: .leading, spacing: 0) {
                cplTabStrip
                    .padding(.bottom, -CPLTabStrip.pageOverlap)
                    .zIndex(1)

                VStack(alignment: .leading, spacing: 14) {
                    compositionHeader

                    reelsList

                    Divider().padding(.vertical, 2)

                    addReelRow
                }
                .padding(12)
                .background {
                    UnevenRoundedRectangle(bottomLeadingRadius: 6, bottomTrailingRadius: 6,
                                           topTrailingRadius: 6)
                        .fill(CPLTabStrip.pageFill)
                    UnevenRoundedRectangle(bottomLeadingRadius: 6, bottomTrailingRadius: 6,
                                           topTrailingRadius: 6)
                        .strokeBorder(CPLTabStrip.edge, lineWidth: Theme.Metrics.hairline)
                }
            }

            if let probeError = model.probeError {
                Label(probeError, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
            if let probeInfo = model.probeInfo {
                Label(probeInfo, systemImage: "checkmark.circle.fill")
                    .font(.caption).foregroundStyle(.green).textSelection(.enabled)
            }

            Text("Edits here replace the imported DCP's reel structure for this project. The source files on disk are never modified — the composition only records references (UUIDs, paths, durations).")
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            // Undo, not Cancel: the editor is part of the window now, and
            // every edit here goes through the document's undo stack.
            Text("Changes take effect immediately. Undo (⌘Z) steps back through them.")
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

}

/// In the main window's centre pane. No Cancel: the editor is part of the
/// window, every edit goes through the document's undo stack, and ⌘Z is the
/// non-modal equivalent.
struct DCPReelEditorPane: View {
    @ObservedObject var document: AlphaDCPDocument

    /// The composition the navigator has selected. The pane keeps its own CPL
    /// tabs — it is the CPL editor — but follows the navigator so the two
    /// cannot silently disagree about which CPL is being edited.
    var selectedCompositionID: UUID?

    @StateObject private var model: ReelEditorModel

    init(document: AlphaDCPDocument, selectedCompositionID: UUID? = nil) {
        self.document = document
        self.selectedCompositionID = selectedCompositionID
        _model = StateObject(wrappedValue: ReelEditorModel(initial: document.dcpCompositions,
                                                           document: document))
    }

    var body: some View {
        ScrollView {
            ReelEditorContent(document: document, model: model)
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        // Both, and by id: `onAppear` alone missed a selection made while the
        // Timeline tab was showing, and matching on an index missed one made
        // while a CPL was being added or removed.
        .onAppear { model.showComposition(selectedCompositionID) }
        .onChange(of: selectedCompositionID) { _, id in model.showComposition(id) }
    }
}

/// For callers with no pane to host it — the DCP authoring panel, which is
/// itself a window. Cancel restores here, because a modal that kept its
/// changes after an explicit Cancel would be a surprise.
struct DCPReelEditorSheet: View {
    @ObservedObject var document: AlphaDCPDocument
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: ReelEditorModel

    init(document: AlphaDCPDocument) {
        self.document = document
        _model = StateObject(wrappedValue: ReelEditorModel(initial: document.dcpCompositions,
                                                           document: document))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                ReelEditorContent(document: document, model: model).padding(20)
            }
            HStack {
                Button("Cancel") { model.cancel(); dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
        }
        .frame(width: 720, height: 620)
    }
}

extension ReelEditorContent {

    // MARK: CPL tabs

    /// One tab per composition (CPL). The selected tab drives the whole page
    /// below (title, edit rate, reels). "+" duplicates the selected
    /// composition — the multi-CPL case: same media, another language's
    /// subtitles assigned per reel. Dragging a tab reorders the CPLs.
    private var cplTabStrip: some View {
        let compositions = model.compositions
        let labels = model.tabLabels
        let selected = model.selectedCPL
        return CPLTabStrip(
            // One label per CPL, in the same order.
            tabs: zip(compositions, labels).map { CPLTabStrip.Tab(id: $0.uuid, label: $1) },
            selectedID: compositions.indices.contains(selected) ? compositions[selected].uuid : nil,
            onSelect: { model.selectedCPL = $0 },
            onMove: { model.moveCPL(from: $0, to: $1) },
            onMoveBy: { model.moveCPL(at: $0, by: $1) },
            onDuplicate: { model.addCPL(at: $0) },
            onRemove: { model.removeCPL(at: $0) },
            onDuplicateSelected: { model.addCPL() },
            onAddEmpty: { model.addEmptyCPL() })
    }

    // MARK: Composition header

    private var compositionHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Content Title")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(width: 100, alignment: .leading)
                // Committed after a pause in typing, on Return, on leaving
                // the field, on switching CPL and before anything reads the
                // project — not per keystroke. Each keystroke used to be a project
                // edit, and every project edit redraws the whole window, so a
                // rename typed at ~100 ms a letter (#35).
                //
                // A CPL that has not been named ("CPL 2") shows an empty field
                // under the ISDCF name the helper would propose — the place
                // the name goes, said in the name's own form (#10) — and the
                // helper opens from here, writing back into this field (#8).
                let composition = model.composition
                CommittedTitleField(title: composition.title,
                                    compositionID: composition.uuid,
                                    pendingEdits: document.pendingEdits,
                                    placeholder: document.proposedName(for: composition),
                                    onFocusChange: { focused in
                                        document.noteNamingFocus(.composition(composition.uuid),
                                                                 focused: focused)
                                    }) { id, title in
                    model.setTitle(title, ofComposition: id)
                }
                NamingHelperButton(help: String(localized: "Name this CPL with the naming helper — the name it builds is written into this field.")) {
                    document.openNamingHelper(for: .composition(composition.uuid))
                }
                // Not from the Export window's reel editor: the helper is a
                // sheet of the main window, which cannot show it from there.
                .disabled(!document.canOpenNamingHelper)
            }
            HStack(spacing: 8) {
                Text("Edit Rate")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(width: 100, alignment: .leading)
                TextField("", value: $model.composition.editRateNum, format: .number,
                          prompt: Text(verbatim: "24"))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 60)
                Text(verbatim: "/")
                    .font(.caption).foregroundStyle(.secondary)
                TextField("", value: $model.composition.editRateDen, format: .number,
                          prompt: Text(verbatim: "1"))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 60)
                Text("fps")
                    .font(.caption).foregroundStyle(.secondary)
                if model.composition.editRate > 0 {
                    Text(verbatim: String(format: "(%.3f ", model.composition.editRate)
                         + String(localized: "fps") + ")")
                        .font(.caption2).foregroundStyle(.tertiary).monospacedDigit()
                }
            }
            HStack(spacing: 8) {
                // "Language" under the edit rate read as the audio's. It
                // is the subtitles' language (the second half of the ISDCF
                // language field), and on Auto the code found is shown.
                Text("Subtitle Language")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(width: 100, alignment: .leading)
                Picker(String(localized: "Subtitle Language"), selection: $model.cplLanguage) {
                    Text(String(localized: "Auto (from tracks): \(model.autoSubtitleDCNC)")).tag("auto")
                    Text("XX").tag("XX")
                    ForEach(cplLanguageOptions, id: \.self) { code in
                        Text(code).tag(code)
                    }
                }
                .labelsHidden()
                .frame(width: 190, alignment: .leading)
                .help(String(localized: "The CPL's subtitle language, not its audio language — drives the ISDCF name and the language of empty subtitles created here. Auto derives it from the assigned tracks; XX marks a deliberately subtitle-free composition."))
            }
        }
    }

    /// DCNC language codes offered for the CPL (text languages of the ISDCF
    /// registry, deduplicated, sorted).
    private var cplLanguageOptions: [String] {
        Array(Set(ISDCFLanguageTable.allTextLanguages.compactMap(\.dcncTag))).sorted()
    }

    // MARK: Reels list

    private var reelsList: some View {
        ScrollView {
            VStack(spacing: 8) {
                if model.composition.reels.isEmpty {
                    // Also a drop target: dropping the first asset on a CPL
                    // with no reels makes the reel and puts the asset on it,
                    // rather than telling the user to go and create a reel
                    // first and then come back.
                    Text("No reels yet. Drop an asset here, add one from a loose MXF, or add an empty reel and assign assets below.")
                        .font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                        .contentShape(Rectangle())
                        .background {
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(dropTargetSlot == DropSlot(reel: 0, kind: nil)
                                              ? Color.accentColor : Color.secondary.opacity(0.5),
                                              style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                                .padding(.horizontal, 8)
                        }
                        .onDrop(of: PoolAssetDrag.acceptedTypes,
                                isTargeted: Binding(
                                    get: { dropTargetSlot == DropSlot(reel: 0, kind: nil) },
                                    set: { dropTargetSlot = $0 ? DropSlot(reel: 0, kind: nil) : nil })) { providers in
                            PoolAssetDrag.loadID(from: providers) { id in
                                model.addEmptyReel()
                                model.acceptDrop(id: id, reelIndex: 0)
                            }
                        }
                }
                ForEach(Array(model.composition.reels.enumerated()), id: \.element.uuid) { idx, reel in
                    reelRow(index: idx, reel: reel)
                }
            }
            .padding(2)
        }
        .frame(maxWidth: .infinity)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func reelRow(index: Int, reel: DCPReel) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            reelHeader(index: index, reel: reel)
            assetSlotRow(index: index, kind: .picture, asset: reel.picture)
                .modifier(EssenceLink(essence: document.essence(.picture, of: reel), document: document))
            assetSlotRow(index: index, kind: .sound, asset: reel.sound)
                .modifier(EssenceLink(essence: document.essence(.sound, of: reel), document: document))
            if let ref = reel.sound, ref.sourceTrackID != nil {
                soundSpanRow(index: index, ref: ref)
            }
            assetSlotRow(index: index, kind: .subtitle, asset: reel.subtitle)
                .modifier(EssenceLink(essence: document.essence(.subtitle, of: reel), document: document))
        }
        .padding(8)
        .padding(.leading, 4)
        .background {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .controlBackgroundColor))
        }
        .overlay(alignment: .leading) {
            // Reel-identity spine, the same device the timeline and the
            // Compositions navigator use: the card's left edge in the reel
            // hue, so the block itself is findable at a glance rather than
            // only its badge.
            RoundedRectangle(cornerRadius: 1.5)
                .fill(DCPPalette.reel(index))
                .frame(width: 3)
                .padding(.vertical, 6)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.accentColor,
                              lineWidth: dropTargetSlot == DropSlot(reel: index, kind: nil) ? 2 : 0)
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    /// The reel's title line — and the drop target that means "this reel",
    /// routed by the asset's own kind.
    ///
    /// On the header rather than the whole card: the slot rows inside are drop
    /// targets of their own, and two nested targets writing the same highlight
    /// state fight over it as the cursor moves.
    private func reelHeader(index: Int, reel: DCPReel) -> some View {
            HStack(spacing: 6) {
                reelBadge(index)
                VStack(alignment: .leading, spacing: 1) {
                    Text(String(localized: "Reel \(index + 1)"))
                        .font(.caption.bold())
                        .foregroundStyle(DCPPalette.reel(index))
                    HStack(spacing: 5) {
                        Text(verbatim: String(reel.uuid.uuidString.prefix(8)))
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Text(verbatim: "·")
                            .font(.caption2).foregroundStyle(.secondary)
                        EditUnitDurationLabel(editUnits: reel.durationEditUnits,
                                              editRate: model.composition.editRate)
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button {
                    model.moveReel(at: index, by: -1)
                } label: {
                    Image(systemName: "chevron.up")
                }
                .buttonStyle(.borderless)
                .disabled(index == 0)
                .help(String(localized: "Move reel up"))
                Button {
                    model.moveReel(at: index, by: 1)
                } label: {
                    Image(systemName: "chevron.down")
                }
                .buttonStyle(.borderless)
                .disabled(index == model.composition.reels.count - 1)
                .help(String(localized: "Move reel down"))
                Button {
                    model.splitReel(at: index)
                } label: {
                    Label(String(localized: "Split"), systemImage: CutSymbol.name)
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .disabled(reel.durationEditUnits < 2)
                .help(String(localized: "Split this reel into two at its midpoint. The picture/sound/subtitle assets are truncated and a second reel is appended with the remainder."))
                Button {
                    model.mergeReel(at: index)
                } label: {
                    Label(String(localized: "Merge ↓"), systemImage: "arrow.down.to.line.compact")
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .disabled(index == model.composition.reels.count - 1)
                .help(String(localized: "Merge this reel with the next. Durations are summed; the next reel's assets replace empty slots."))
                Button(role: .destructive) {
                    model.removeReel(at: index)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help(String(localized: "Remove this reel"))
            }
            .contentShape(Rectangle())
            .onDrop(of: PoolAssetDrag.acceptedTypes,
                    isTargeted: Binding(
                        get: { dropTargetSlot == DropSlot(reel: index, kind: nil) },
                        set: { dropTargetSlot = $0 ? DropSlot(reel: index, kind: nil) : nil })) { providers in
                PoolAssetDrag.loadID(from: providers) { id in
                    model.acceptDrop(id: id, reelIndex: index)
                }
            }
    }

    /// The reel number in its own hue. Colour never carries identity alone:
    /// with Differentiate Without Color on, the badge gains a heavier numeral
    /// and an outline so it survives greyscale and colour-vision deficiency.
    private func reelBadge(_ index: Int) -> some View {
        let colour = DCPPalette.reel(index)
        return ZStack {
            RoundedRectangle(cornerRadius: 5).fill(DCPPalette.wash(colour))
            Text(verbatim: "\(index + 1)")
                .font(.callout.weight(differentiateWithoutColor ? .heavy : .semibold))
                .monospacedDigit()
                .foregroundStyle(colour)
        }
        .frame(width: 26, height: 26)
        .overlay {
            if differentiateWithoutColor {
                RoundedRectangle(cornerRadius: 5).strokeBorder(colour, lineWidth: 1.5)
            }
        }
    }

    @ViewBuilder
    private func assetSlotRow(index: Int, kind: DCPAssetKind, asset: DCPAssetRef?) -> some View {
        let present = asset != nil
        let kindColour = colourFor(kind)
        return HStack(spacing: 6) {
            // Kind rail then kind glyph — the Assets bin's vocabulary, so a
            // picture slot reads the same green here as it does there.
            RoundedRectangle(cornerRadius: 2)
                .fill(present ? kindColour : Color.secondary.opacity(0.25))
                .frame(width: 3)
            Image(systemName: iconFor(kind))
                .font(.caption2)
                .foregroundStyle(present ? AnyShapeStyle(kindColour)
                                         : AnyShapeStyle(Color.secondary.opacity(0.5)))
                .frame(width: 14)
            Text(labelFor(kind))
                .font(.caption2)
                .frame(width: 60, alignment: .leading)
            if let asset {
                // Subtitle project-track / empty slots have no file identity —
                // show their source instead of the file UUID/duration.
                if kind == .subtitle, case .projectTrack = asset.subtitleSource {
                    Image(systemName: "text.badge.checkmark")
                        .font(.caption2).foregroundStyle(.blue)
                    Text(model.subtitleSourceLabel(asset))
                        .font(.caption2)
                        .lineLimit(1).truncationMode(.tail)
                    if let lang = asset.language, !lang.isEmpty {
                        Text(lang)
                            .font(.caption2)
                            .padding(.horizontal, 4)
                            .background(.quaternary)
                            .clipShape(Capsule())
                    }
                } else if kind == .picture, let sourceID = asset.sourceTrackID {
                    // A linked video: encoded for this reel's span at export.
                    Image(systemName: "link")
                        .font(.caption2).foregroundStyle(kindColour)
                    Text(model.pictureSourceLabel(sourceID))
                        .font(.caption2)
                        .lineLimit(1).truncationMode(.middle)
                    EditUnitDurationLabel(editUnits: asset.duration, editRate: model.composition.editRate)
                        .font(.caption2).foregroundStyle(.secondary)
                    Text("encoded at export")
                        .font(.caption2).foregroundStyle(.tertiary)
                } else if kind == .sound, let sourceID = asset.sourceTrackID {
                    // A linked source: no file yet — it is written for this
                    // reel's span when the DCP is exported.
                    Image(systemName: "link")
                        .font(.caption2).foregroundStyle(kindColour)
                    Text(model.soundSourceLabel(sourceID))
                        .font(.caption2)
                        .lineLimit(1).truncationMode(.middle)
                    EditUnitDurationLabel(editUnits: asset.duration, editRate: model.composition.editRate)
                        .font(.caption2).foregroundStyle(.secondary)
                    Text("written at export")
                        .font(.caption2).foregroundStyle(.tertiary)
                } else {
                    Text(verbatim: String(asset.uuid.uuidString.prefix(8)))
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                    EditUnitDurationLabel(editUnits: asset.duration, editRate: model.composition.editRate)
                        .font(.caption2).foregroundStyle(.secondary)
                    if asset.isEncrypted {
                        let keyLabel = asset.keyID?.uuidString.prefix(8) ?? "—"
                        Image(systemName: "lock.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .help(Text("Encrypted — KeyId \(keyLabel)"))
                    }
                    if let lang = asset.language, !lang.isEmpty {
                        Text(lang)
                            .font(.caption2)
                            .padding(.horizontal, 4)
                            .background(.quaternary)
                            .clipShape(Capsule())
                    }
                    Text(filePathLabel(asset))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                if kind == .subtitle {
                    subtitleSourceMenu(index: index, isSwap: true)
                } else {
                    essenceSourceMenu(index: index, kind: kind, isSwap: true)
                }
                Button(role: .destructive) {
                    model.clearAsset(reelIndex: index, kind: kind)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless).font(.caption2)
                .help(String(localized: "Take this asset off the reel — the slot goes back to empty"))
            } else {
                Text("none")
                    .font(.caption2).foregroundStyle(.tertiary)
                Spacer()
                if kind == .subtitle {
                    subtitleSourceMenu(index: index, isSwap: false)
                } else {
                    essenceSourceMenu(index: index, kind: kind, isSwap: false)
                }
            }
        }
        .padding(.vertical, 1)
        .contentShape(Rectangle())
        // Drop straight from the Assets bin. The slot was file-panel-only, so
        // the media already in the project could not be put on a reel by
        // dragging it there — the one gesture everyone tries first.
        .background {
            RoundedRectangle(cornerRadius: 4)
                .fill(dropTargetSlot == DropSlot(reel: index, kind: .some(kind))
                      ? kindColour.opacity(0.22) : Color.clear)
                .overlay {
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(kindColour,
                                      lineWidth: dropTargetSlot == DropSlot(reel: index, kind: .some(kind)) ? 1 : 0)
                }
        }
        .onDrop(of: PoolAssetDrag.acceptedTypes,
                isTargeted: Binding(
                    get: { dropTargetSlot == DropSlot(reel: index, kind: .some(kind)) },
                    set: { targeted in
                        dropTargetSlot = targeted ? DropSlot(reel: index, kind: .some(kind)) : nil
                    })) { providers in
            PoolAssetDrag.loadID(from: providers) { id in
                model.acceptDrop(id: id, reelIndex: index, kind: kind)
            }
        }
    }

    /// Where in its source a linked sound starts: the reel plays its own
    /// length from there. "Continue from Reel N" is the explicit form of one
    /// mix cut across reels — the sound used to be carried on automatically,
    /// onto reels nobody had put it on.
    private func soundSpanRow(index: Int, ref: DCPAssetRef) -> some View {
        let rate = model.composition.editRate
        let length = Timecode(totalFrames: Int64(ref.intrinsicDuration),
                              frameRate: FrameRate.closest(to: rate)).smpteString
        let continuation = model.composition.continuationEntryPoint(forSoundOf: index)
        return HStack(spacing: 6) {
            Spacer().frame(width: 3 + 6 + 14 + 6 + 60)
            Text("Starts at")
                .font(.caption2).foregroundStyle(.secondary)
            FrameTimecodeField(frames: ref.entryPoint, rate: rate) {
                model.setSoundEntryPoint(reelIndex: index, frames: $0)
            }
            .help(String(localized: "Where in its source this reel's sound starts. The reel plays its own length from here."))
            Text(verbatim: "/ \(length)")
                .font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
            if let continuation, continuation != ref.entryPoint {
                let previous = "\(index)"
                Button(String(localized: "Continue from Reel \(previous)")) {
                    model.setSoundEntryPoint(reelIndex: index, frames: continuation)
                }
                .buttonStyle(.link)
                .font(.caption2)
                .help(String(localized: "Start where reel \(previous) stops in the same source — one continuous mix cut across reels."))
            }
            Spacer()
        }
    }

    /// The picture/sound slot's source picker: an asset already in the
    /// project, or an MXF from disk.
    ///
    /// This was a bare "Assign MXF…" button that could only open a file panel,
    /// so the way to put the project's own picture on a second CPL's reel was
    /// to find the same MXF on disk again — with no indication that the file
    /// was already imported.
    private func essenceSourceMenu(index: Int, kind: DCPAssetKind, isSwap: Bool) -> some View {
        let assets = model.poolAssets(ofKind: kind)
        let wavs = kind == .sound ? model.routableSoundSources : []
        let linked = kind == .sound ? model.soundSources : []
        let videos = kind == .picture ? model.pictureSources : []
        return Menu {
            if assets.isEmpty && wavs.isEmpty && linked.isEmpty && videos.isEmpty {
                Text("No \(kindName(kind)) assets in this project")
                    .font(.caption)
            }
            if !videos.isEmpty {
                Menu(String(localized: "From Linked Videos")) {
                    ForEach(videos) { source in
                        Button(source.name) {
                            model.assignPictureSource(reelIndex: index, sourceID: source.id)
                        }
                    }
                }
            }
            if !linked.isEmpty {
                Menu(String(localized: "From Sound Sources")) {
                    ForEach(linked) { source in
                        Button(source.name) {
                            model.assignSoundSource(reelIndex: index, sourceID: source.id)
                        }
                    }
                }
            }
            if !assets.isEmpty {
                Menu(String(localized: "From Assets")) {
                    ForEach(assets) { asset in
                        Button("\(asset.name) — \(asset.formattedDuration)") {
                            model.assignPoolAsset(reelIndex: index, kind: kind,
                                                  assetID: asset.id)
                        }
                    }
                }
            }
            // WAVs are listed rather than hidden: they are what an operator
            // with one mix reaches for, and Import Audio is their way in —
            // for THIS reel.
            if !wavs.isEmpty {
                Menu(String(localized: "Import WAV as Sound Asset")) {
                    ForEach(wavs) { asset in
                        Button("\(asset.name) — \(asset.formattedDuration)") {
                            model.importSound(asset, reelIndex: index)
                        }
                    }
                }
            }
            Divider()
            if kind == .picture {
                // Import and place in one gesture: the video (and its sound)
                // go on this reel, and nothing is encoded until export.
                Button {
                    model.importVideo(forReel: index)
                } label: {
                    Label(String(localized: "Import Video…"), systemImage: "film")
                }
            }
            Button {
                model.assignAsset(reelIndex: index, kind: kind)
            } label: {
                Label(String(localized: "Import MXF…"), systemImage: "shippingbox")
            }
        } label: {
            Label(isSwap ? String(localized: "Swap…") : String(localized: "Assign…"),
                  systemImage: isSwap ? "arrow.triangle.2.circlepath" : "plus.circle")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .font(.caption2)
    }

    /// The subtitle slot's source picker: a project track, a fresh empty track,
    /// or an existing subtitle MXF. Shared by the assign (empty slot) and swap
    /// (occupied slot) affordances.
    private func subtitleSourceMenu(index: Int, isSwap: Bool) -> some View {
        Menu {
            let tracks = model.projectSubtitleTracks
            Menu(String(localized: "Import from Project")) {
                if tracks.isEmpty {
                    Text("No subtitle tracks in this project").font(.caption)
                } else {
                    ForEach(tracks) { t in
                        Button(t.label) {
                            model.assignProjectSubtitle(reelIndex: index, trackID: t.id)
                        }
                    }
                }
            }
            // Subtitle MXFs already imported into the Bin: attaching one to an
            // existing CPL (e.g. turning the imported XX CPL into the FR-EN
            // version) must not require delete-and-recreate — which would also
            // throw the CPL's markers away.
            let poolSubs = model.poolSubtitleAssets
            if !poolSubs.isEmpty {
                Menu(String(localized: "From Assets")) {
                    ForEach(poolSubs) { asset in
                        Button(asset.name) {
                            model.assignPoolSubtitle(reelIndex: index, assetID: asset.id)
                        }
                    }
                }
            }
            // One click, like "Add Empty Reel": create a reel-sized empty track
            // with a default language (change it later in the editor). A nested
            // 100-language submenu here fails to open when the menu is pinned to
            // the screen edge.
            Button {
                model.assignEmptySubtitle(reelIndex: index,
                                          language: model.defaultEmptySubtitleLanguage)
            } label: {
                Label(String(localized: "New Empty Subtitle (\(model.defaultEmptySubtitleLanguage.rawValue))"),
                      systemImage: "plus.rectangle")
            }
            Divider()
            Button {
                model.assignAsset(reelIndex: index, kind: .subtitle)
            } label: {
                Label(String(localized: "Reference MXF…"), systemImage: "shippingbox")
            }
        } label: {
            Label(isSwap ? String(localized: "Swap…") : String(localized: "Subtitle…"),
                  systemImage: isSwap ? "arrow.triangle.2.circlepath" : "plus.circle")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .font(.caption2)
    }

    // MARK: Add reel row

    private var addReelRow: some View {
        HStack(spacing: 8) {
            Button {
                model.addReelFromMXF()
            } label: {
                Label(String(localized: "Add Reel from MXF…"), systemImage: "shippingbox")
            }
            .help(String(localized: "Probe a loose MXF track file with asdcp-info and create a new reel with the asset in its kind slot (picture, sound or subtitle)."))
            Button {
                model.addEmptyReel()
            } label: {
                Label(String(localized: "Add Empty Reel"), systemImage: "plus.rectangle")
            }
            .help(String(localized: "Append an empty reel. Assign its picture/sound/subtitle assets afterwards."))
            Spacer()
        }
    }

    // MARK: Helpers

    private var totalDurationLabel: String {
        let total = model.composition.reels.map(\.durationEditUnits).reduce(0, +)
        let rate = model.composition.editRate
        if rate > 0 {
            let seconds = Double(total) / rate
            let h = Int(seconds) / 3600
            let m = (Int(seconds) % 3600) / 60
            let s = Int(seconds) % 60
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(localized: "\(total) frames")
    }

    private func iconFor(_ kind: DCPAssetKind) -> String {
        switch kind {
        case .picture: return "film"
        case .sound: return "waveform"
        case .subtitle: return "captions.bubble"
        }
    }

    /// The same hue the Assets bin and the Compositions navigator give this
    /// kind. One vocabulary across the three panes, so green always means
    /// picture wherever you are looking.
    private func colourFor(_ kind: DCPAssetKind) -> Color {
        switch kind {
        case .picture: return DCPPalette.picture
        case .sound: return DCPPalette.sound
        case .subtitle: return DCPPalette.subtitle
        }
    }

    private func labelFor(_ kind: DCPAssetKind) -> String {
        switch kind {
        case .picture: return String(localized: "Picture")
        case .sound: return String(localized: "Sound")
        case .subtitle: return String(localized: "Subtitle")
        }
    }

    /// The kind as it reads inside a sentence ("No picture assets…"), which is
    /// a translated word, not the slot label lowercased.
    private func kindName(_ kind: DCPAssetKind) -> String {
        switch kind {
        case .picture: return String(localized: "picture")
        case .sound: return String(localized: "sound")
        case .subtitle: return String(localized: "subtitle")
        }
    }

    /// The asset's project name. Falls through to the file name for essence
    /// that is not in the pool (an OV's, referenced but never imported).
    private func filePathLabel(_ asset: DCPAssetRef) -> String {
        if let path = asset.filePath {
            return document.store.displayName(forAssetPath: path)
        }
        if let pkg = asset.packagePath {
            return pkg
        }
        return String(localized: "no file")
    }
}

// MARK: - Reel editor model
//
// Holds the working set of DCPCompositions — one per CPL (tab) — plus
// transient probe state. All mutations are @MainActor (SwiftUI binding
// safety) and route through the pure `ReelEditor` helper in AlphaSubDCP so
// the logic is unit-tested in isolation. The model is @StateObject in the
// sheet, so it survives re-inits and is discarded on dismiss.
//
// Every composition mutation writes straight through to the document
// (`compositions.didSet` → `persist()`), so the DCP Authoring panel reflects
// reel/subtitle assignments immediately — there is no Apply step to miss.
// Cancel restores the composition set captured when the editor opened.

@MainActor
final class ReelEditorModel: ObservableObject {
    /// The CPL set — read from and written straight to the document, never
    /// cached here.
    ///
    /// This used to be a `@Published` copy taken when the editor first
    /// appeared, and every edit wrote the whole copy back over the store. The
    /// copy went stale the moment anything else touched the project — a CPL
    /// added in the Compositions navigator, an asset placed from the Bin, an
    /// undo — and the next keystroke in this pane silently restored the older
    /// set. That is one bug wearing several coats: a CPL created in the
    /// navigator vanishing, a second duplicate disappearing without a message,
    /// and reels that showed assets on the first CPL only.
    var compositions: [DCPComposition] {
        get { document.dcpCompositions }
        set { persist(newValue) }
    }

    /// Which CPL the tabs are showing, held as the CPL's own id.
    ///
    /// An index goes stale the moment a CPL is inserted, removed or moved: the
    /// strip then shows a different CPL than the navigator has selected, and
    /// the two overwrite each other on the next redraw. The id cannot drift.
    @Published private var shownCompositionID: UUID?

    /// The selected tab as an index into the live set. Setting it also moves
    /// the window's navigator, so the CPL tabs and the Compositions list are
    /// one selection rather than two that have to be kept in step by hand.
    var selectedCPL: Int {
        get {
            let set = compositions
            if let id = shownCompositionID,
               let index = set.firstIndex(where: { $0.uuid == id }) { return index }
            return 0
        }
        set {
            let set = compositions
            guard set.indices.contains(newValue) else { return }
            let id = set[newValue].uuid
            guard id != shownCompositionID else { return }
            shownCompositionID = id
            document.selectComposition(id)
        }
    }

    /// Follow a selection made elsewhere (the Compositions navigator). A
    /// single click there must land here — the pane is where the CPL is
    /// edited, and a selection that highlights a row without changing what is
    /// being edited is worse than no selection at all.
    func showComposition(_ id: UUID?) {
        guard let id, id != shownCompositionID,
              compositions.contains(where: { $0.uuid == id }) else { return }
        shownCompositionID = id
    }
    @Published var probeError: String?
    @Published var probeInfo: String?

    /// The project document — its subtitle tracks are the source for the
    /// "Import from Project" subtitle option, and new empty subtitle tracks
    /// are appended here.
    ///
    /// Strong, not `unowned`: the editor is a @StateObject, and it outlived its
    /// document every time a project was opened — the next CPL-tab click then
    /// read a freed object and aborted. Nothing here is a cycle; the document
    /// never holds the editor.
    let document: AlphaDCPDocument

    /// Each composition as it was when the editor opened, keyed by uuid, plus
    /// the order they were in. `cancel()` reverts to these — but only for the
    /// compositions this editor actually touched (see `touchedIDs`).
    private let originalByID: [UUID: DCPComposition]
    private let originalOrder: [UUID]

    /// The compositions this editor has changed, created or removed.
    ///
    /// Cancel is scoped to these. It used to write the whole opening snapshot
    /// back over the document, which reverted anything that had changed the
    /// CPL set from elsewhere while the sheet was open — a CPL added in the
    /// navigator, an asset placed from the Bin, an undo. That is the same
    /// whole-array-write-back bug the `compositions` property was fixed for,
    /// still living in the cancel path.
    private var touchedIDs: Set<UUID> = []

    /// Whether the next write starts a new undo step.
    ///
    /// Discrete actions — add, remove, move, assign, duplicate — each call
    /// `beginUndoStep()` so ⌘Z steps back through them one at a time. A run of
    /// keystrokes in the title or edit-rate fields coalesces into whatever step
    /// is open, so typing a title is not fifty undo steps. It used to be one
    /// snapshot for the entire editing session, which made ⌘Z jump back over
    /// every reel edit at once.
    private var needsUndoSnapshot = true

    /// Open a fresh undo step for the mutation that follows.
    private func beginUndoStep() { needsUndoSnapshot = true }

    /// Pre-flight state for an in-progress asset assign/swap. Set by the
    /// caller before showing the open panel so the panel completion knows
    /// which slot to fill.
    private var pendingSlot: (reelIndex: Int, kind: DCPAssetKind)?

    /// The selected tab's composition. A computed proxy so the sheet's
    /// existing bindings work unchanged; writes land in `compositions`
    /// (→ persist).
    var composition: DCPComposition {
        get {
            let set = compositions
            // A project with no CPLs at all is a real state (import failed,
            // every CPL removed). Returning a placeholder keeps the bindings
            // above from trapping; writing to it creates the CPL.
            guard !set.isEmpty else {
                return DCPComposition(standard: document.profile.standard,
                                      title: String(localized: "Untitled Composition"))
            }
            return set[min(max(selectedCPL, 0), set.count - 1)]
        }
        set {
            var set = compositions
            if set.isEmpty {
                compositions = [newValue]
                return
            }
            set[min(max(selectedCPL, 0), set.count - 1)] = newValue
            compositions = set
        }
    }

    /// The package standard (InterOp/SMPTE). One DCP package carries a single
    /// standard across all its CPLs, so the picker's choice applies to every
    /// composition — and the DCP Authoring panel, which reads the same
    /// document, follows automatically.
    var packageStandard: DCPStandard {
        get { composition.standard }
        set {
            for i in compositions.indices { compositions[i].standard = newValue }
        }
    }

    /// The selected CPL's subtitle language: "auto" (derive from the assigned
    /// tracks at export), "XX" (deliberately subtitle-free), or a DCNC
    /// language code. Empty subtitles created in this editor follow it.
    var cplLanguage: String {
        get { composition.language ?? "auto" }
        set { composition.language = newValue == "auto" ? nil : newValue }
    }

    /// What Auto resolves to for the selected CPL — the same rule the export
    /// names it by (`DCPComposition.subtitleDCNC`), so the two cannot differ.
    var autoSubtitleDCNC: String {
        var auto = composition
        auto.language = nil
        let tracks = document.subtitleDocument.tracks
        return auto.subtitleDCNC { id in
            tracks.first(where: { $0.id == id })?.language.rawValue
        }
    }

    init(initial: [DCPComposition], document: AlphaDCPDocument) {
        self.originalByID = Dictionary(initial.map { ($0.uuid, $0) },
                                       uniquingKeysWith: { first, _ in first })
        self.originalOrder = initial.map(\.uuid)
        self.document = document
    }

    /// Writes a CPL set into the document. Clamps the edit rates and defaults
    /// the issuer on the persisted copies, matching the old Apply semantics.
    private func persist(_ newSet: [DCPComposition]) {
        if needsUndoSnapshot {
            needsUndoSnapshot = false
            document.snapshotForUndo()
        }
        objectWillChange.send()
        var set = newSet
        for i in set.indices {
            set[i].editRateNum = max(set[i].editRateNum, 1)
            set[i].editRateDen = max(set[i].editRateDen, 1)
            // If a composition was newly assembled (no package path), record
            // that it is locally authored so the export panel's "OV" path can
            // still copy/rewrap the referenced files.
            if set[i].packagePath == nil {
                // The placeholder, not a name: the export gives the package
                // the signing certificate's organisation (`DCPIssuerName`).
                set[i].issuer = set[i].issuer.isEmpty ? DCPIssuerName.placeholder : set[i].issuer
            }
        }
        // Note what this write changes, so Cancel can revert our edits without
        // touching compositions that changed from somewhere else. Compared
        // after normalisation, so the edit-rate clamp and the issuer default do
        // not register as edits of their own.
        let liveByID = Dictionary(document.dcpCompositions.map { ($0.uuid, $0) },
                                  uniquingKeysWith: { first, _ in first })
        for comp in set where liveByID[comp.uuid] != comp {
            touchedIDs.insert(comp.uuid)
        }
        let survivingIDs = Set(set.map(\.uuid))
        for uuid in liveByID.keys where !survivingIDs.contains(uuid) {
            touchedIDs.insert(uuid)          // removed by this editor
        }

        document.dcpCompositions = set
        // The reel structure may have changed (split/merge/add/remove) —
        // refresh the playback timebase so the timeline's reel regions and
        // the reel-local timecode follow.
        document.syncDCPPlaybackTimebase()
    }

    /// Undoes this editor's edits, and only this editor's.
    ///
    /// Scoped to `touchedIDs` and applied to the *live* set in one hop, so a
    /// CPL added in the navigator or an asset placed from the Bin while the
    /// sheet was open survives Cancel. Restoring the whole opening snapshot —
    /// what this used to do — discarded those silently.
    ///
    /// (Tracks created by "New Empty Subtitle" stay in the project, as before.)
    func cancel() {
        guard !touchedIDs.isEmpty else { return }
        var live = document.dcpCompositions

        // Drop the CPLs this editor created.
        live.removeAll { touchedIDs.contains($0.uuid) && originalByID[$0.uuid] == nil }

        // Put back the values of the ones it edited.
        for i in live.indices where touchedIDs.contains(live[i].uuid) {
            if let opening = originalByID[live[i].uuid] { live[i] = opening }
        }

        // Reinstate the ones it removed, at their opening position.
        let liveIDs = Set(live.map(\.uuid))
        for (position, uuid) in originalOrder.enumerated()
        where touchedIDs.contains(uuid) && !liveIDs.contains(uuid) {
            if let opening = originalByID[uuid] {
                live.insert(opening, at: min(position, live.count))
            }
        }

        touchedIDs.removeAll()
        document.dcpCompositions = live
        document.syncDCPPlaybackTimebase()
    }

    /// Renames one CPL, found by id rather than by the tab showing now: the
    /// title field commits when it loses focus, which can be after another tab
    /// was clicked. One undo step per committed rename; no edit at all when
    /// the title is unchanged, so leaving the field does not dirty the project.
    /// A typed title is one line (a pasted newline is flattened), and what it
    /// states otherwise than the title it replaces — kind, version,
    /// territory — follows into the CPL's metadata in the same undo step, so
    /// `FTR-3` is never written over version 2.
    func setTitle(_ typed: String, ofComposition id: UUID) {
        let title = DCPPackageName.flattenedTitle(typed)
        var set = compositions
        guard !title.isEmpty, let index = set.firstIndex(where: { $0.uuid == id }),
              set[index].title != title else { return }
        beginUndoStep()
        let old = set[index].title
        set[index].title = title
        compositions = set
        document.titleCommitted(id, replacing: old)
    }

    // MARK: CPL tabs

    /// Every tab's label, in tab order — see `CPLTabLabel` for the rule: the
    /// language codes of the CPL's name (else of what it holds), then the
    /// name fields that tell the project's CPLs apart.
    ///
    /// All at once, because a tab's label depends on the others' names. Read
    /// from the project's titles, so a title being typed shows once its draft
    /// is committed (0.4 s after the last keystroke), never the field's text.
    var tabLabels: [CPLTabLabel.Label] {
        let sources = document.store.project.subtitleSources
        return CPLTabLabel.labels(for: compositions) { id in
            sources.first(where: { $0.id == id })?.language
        }
    }

    /// Duplicates a composition as a new CPL, inserted right after it.
    /// Reels, media references, subtitle slots AND markers are kept: a
    /// duplicate that drops its marker track would fail the RDD 52 §8.5
    /// checks the original passed, and re-placing every marker by hand is
    /// the work duplication exists to avoid. Keeping the content means the
    /// copy must be modified before export — the authoring panel blocks a
    /// package whose CPLs would carry the same name or the same content.
    /// The new CPL's language is NOT inherited from the source CPL: it takes
    /// the language of the first project track not used in any CPL (the
    /// natural next language version — e.g. EN when an unused English track
    /// exists), or stays Auto when every track is already assigned.
    func addCPL(at sourceIndex: Int? = nil) {
        document.commitPendingEdits()
        var set = compositions
        guard !set.isEmpty else { return }
        let i = min(max(sourceIndex ?? selectedCPL, 0), set.count - 1)
        var copy = set[i]
        copy.uuid = UUID()
        copy.title = AlphaDCPModel.duplicateTitle(of: set[i].title, among: set.map(\.title))
        // While it is "CPL n", it is proposed the name it was copied from,
        // in its own language — not the helper's, which is the first CPL's.
        document.noteCopy(copy, of: set[i])
        // Fresh reel Ids. A CPL's reels are its own — two CPLs in one package
        // sharing a Reel Id is a conformance smell, and inside the app it gave
        // the two CPLs' reel rows the same identity, which is one reason the
        // duplicate's reels looked like they belonged to the original.
        for r in copy.reels.indices { copy.reels[r].uuid = UUID() }
        let usedTrackIDs = Set(set.flatMap(\.reels)
            .compactMap { $0.subtitle?.sourceTrackID })
        if let unused = projectSubtitleTracks.first(where: {
            !usedTrackIDs.contains($0.id) && !$0.language.isEmpty
        }) {
            copy.language = ISDCFLanguageTable.dcnc(forBCP47: unused.language)
                ?? unused.language.uppercased()
        } else {
            copy.language = nil
        }
        let sourceID = set[i].uuid
        beginUndoStep()
        set.insert(copy, at: i + 1)
        compositions = set
        // The insert persisted the new composition; its marker track follows
        // (marker sets are keyed by composition id, so nothing carries over
        // on its own).
        _ = document.store.copyMarkers(from: sourceID, to: copy.uuid)
        document.store.copyCPLMetadata(from: sourceID, to: copy.uuid)
        select(copy.uuid, tab: i + 1)
        probeError = nil
        probeInfo = String(localized: "CPL \(i + 2) duplicated with its subtitles and markers — modify it before exporting: two CPLs cannot share a name or content.")
    }

    /// A brand-new, empty CPL — not a copy of anything.
    ///
    /// It inherits the package standard and the current CPL's edit rate (a
    /// package whose CPLs disagree on either is not deliverable) and starts
    /// with one empty reel, because a CPL with no reels can hold nothing: the
    /// Bin's "Place on Reel", the timeline lanes and the slot menus all need a
    /// reel to aim at.
    func addEmptyCPL() {
        document.commitPendingEdits()
        var set = compositions
        let template = set.indices.contains(selectedCPL) ? set[selectedCPL] : set.first
        var fresh = DCPComposition(uuid: UUID(),
                                   standard: document.profile.standard,
                                   title: String(localized: "CPL \(set.count + 1)"))
        fresh.editRateNum = template?.editRateNum ?? 24
        fresh.editRateDen = max(template?.editRateDen ?? 1, 1)
        ReelEditor.addEmptyReel(&fresh)
        beginUndoStep()
        set.append(fresh)
        compositions = set
        select(fresh.uuid, tab: set.count - 1)
        probeError = nil
        probeInfo = String(localized: "New empty CPL added with one reel — assign its picture, sound and subtitle below.")
    }

    /// Moves a CPL tab by a signed delta (clamped; no-op out of bounds) —
    /// the tab menu's Move Left / Move Right.
    func moveCPL(at index: Int, by delta: Int) {
        moveCPL(from: index, to: index + delta)
    }

    /// Moves a CPL tab to another place — a dropped tab, or one step from the
    /// menu. The tab order IS the export order: the versions land in the
    /// package in this order, and it is saved with the project.
    ///
    /// One undo step; nothing at all for a move onto its own place. Through
    /// the store's own reorder, not a copy of the CPL list written back. The
    /// selected CPL stays selected, wherever it now is: the selection is its
    /// id, and the tab moved need not be the selected one.
    func moveCPL(from source: Int, to destination: Int) {
        document.commitPendingEdits()
        let set = compositions
        guard set.indices.contains(source), set.indices.contains(destination),
              source != destination else { return }
        let selectedID = set.indices.contains(selectedCPL) ? set[selectedCPL].uuid : nil
        document.snapshotForUndo()
        objectWillChange.send()
        document.store.moveComposition(from: source, to: destination)
        document.markDirty()
        // The next edit is a step of its own, not part of this move.
        beginUndoStep()
        if let selectedID { shownCompositionID = selectedID }
    }

    /// Removes a CPL tab. At least one composition must remain.
    func removeCPL(at index: Int) {
        document.commitPendingEdits()
        var set = compositions
        guard set.count > 1, set.indices.contains(index) else {
            probeInfo = nil
            probeError = String(localized: "The last CPL cannot be removed.")
            return
        }
        beginUndoStep()
        set.remove(at: index)
        compositions = set
        let landing = min(index, set.count - 1)
        select(set[landing].uuid, tab: landing)
    }

    /// Point both the tab strip and the window's navigator at one CPL.
    ///
    /// The navigator owns the selection the rest of the window follows, so
    /// moving only the tab strip left the two disagreeing — and the pane's
    /// "follow the navigator" pass then snapped the strip straight back, which
    /// is what made a freshly duplicated CPL look like it had vanished.
    private func select(_ id: UUID, tab: Int) {
        shownCompositionID = id
        document.selectComposition(id)
    }

    // MARK: Project subtitle tracks (source for per-reel subtitles)

    struct ProjectTrackOption: Identifiable {
        let id: UUID
        let name: String
        let language: String
        let cueCount: Int
        var label: String {
            let lang = language.isEmpty ? "—" : language
            let count = cueCount
            return String(localized: "\(name) (\(lang), \(count) cues)")
        }
    }

    var projectSubtitleTracks: [ProjectTrackOption] {
        document.subtitleDocument.tracks.map {
            ProjectTrackOption(id: $0.id, name: $0.name,
                               language: $0.language.rawValue,
                               cueCount: $0.subtitles.count)
        }
    }

    /// Display name for a subtitle slot's source (project track name, MXF
    /// filename, or "unset"). Used by the sheet to label the slot.
    func subtitleSourceLabel(_ asset: DCPAssetRef) -> String {
        switch asset.subtitleSource {
        case .projectTrack(let id):
            if let t = projectSubtitleTracks.first(where: { $0.id == id }) {
                return String(localized: "Project: \(t.name)")
            }
            return String(localized: "Project track (missing)")
        case .file(let path):
            return document.store.displayName(forAssetPath: path)
        case .unset:
            return String(localized: "empty")
        }
    }

    // MARK: Reel operations

    func addEmptyReel() {
        beginUndoStep()
        ReelEditor.addEmptyReel(&composition)
    }

    func addReelFromMXF() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Probe & Add")
        panel.message = String(localized: "Choose an MXF track file to probe with asdcp-info and add as a new reel.")
        if panel.runModal() != .OK { return }
        guard let url = panel.url else { return }
        probeAndAddReel(from: url)
    }

    func removeReel(at index: Int) {
        beginUndoStep()
        ReelEditor.removeReel(&composition, at: index)
    }

    func moveReel(at index: Int, by delta: Int) {
        beginUndoStep()
        ReelEditor.moveReel(&composition, at: index, by: delta)
    }

    func splitReel(at index: Int) {
        beginUndoStep()
        ReelEditor.splitReel(&composition, at: index)
    }

    func mergeReel(at index: Int) {
        beginUndoStep()
        ReelEditor.mergeReel(&composition, at: index)
    }

    // MARK: Asset operations

    /// Bin assets of one kind, for the slot menus. Placeable only: an
    /// unwrapped WAV is a routing source, not reel essence, and offering it
    /// here would promise something the store refuses.
    func poolAssets(ofKind kind: DCPAssetKind) -> [DCPPoolAsset] {
        document.store.project.assetPool.assets.filter {
            $0.kind == kind && $0.canPlaceOnReel
        }
    }

    /// The project's linked videos, for the picture slot's menu.
    var pictureSources: [DCPPictureSource] { document.store.project.pictureSources ?? [] }

    func pictureSourceLabel(_ id: UUID) -> String {
        document.store.pictureSource(id)?.name ?? String(localized: "Linked video (missing)")
    }

    /// A linked video on one reel's picture slot — that reel only, from the
    /// video's start, windowed to the reel.
    func assignPictureSource(reelIndex: Int, sourceID: UUID) {
        guard composition.reels.indices.contains(reelIndex),
              let source = document.store.pictureSource(sourceID) else { return }
        beginUndoStep()
        var edited = composition
        edited.reels[reelIndex].picture = source.assetRef(
            editRateNum: edited.editRateNum, editRateDen: edited.editRateDen,
            reelDuration: edited.reels[reelIndex].durationEditUnits)
        composition = edited
        document.reelAssetsChanged(compositionID: edited.uuid)
        probeError = nil
        let reel = "\(reelIndex + 1)"
        probeInfo = String(localized: "Reel \(reel) picture ← “\(source.name)” — encoded when the DCP is exported.")
    }

    /// Import Video… from this reel's picture slot.
    func importVideo(forReel reelIndex: Int) {
        document.importVideo(forReel: reelIndex, of: composition.uuid)
    }

    /// The project's sound sources, for the sound slot's menu.
    var soundSources: [DCPSoundSource] { document.store.project.soundSources ?? [] }

    func soundSourceLabel(_ id: UUID) -> String {
        document.store.soundSource(id)?.name ?? String(localized: "Sound source (missing)")
    }

    /// A sound source on one reel's sound slot — that reel only, from the
    /// source's start, windowed to the reel.
    func assignSoundSource(reelIndex: Int, sourceID: UUID) {
        guard composition.reels.indices.contains(reelIndex),
              let source = document.store.soundSource(sourceID) else { return }
        beginUndoStep()
        var edited = composition
        edited.reels[reelIndex].sound = source.assetRef(
            editRateNum: edited.editRateNum, editRateDen: edited.editRateDen,
            reelDuration: edited.reels[reelIndex].durationEditUnits)
        composition = edited
        document.reelAssetsChanged(compositionID: edited.uuid)
        probeError = nil
        let reel = "\(reelIndex + 1)"
        probeInfo = String(localized: "Reel \(reel) sound ← “\(source.name)” — written as a sound track file at export.")
    }

    /// Where in its source reel `reelIndex`'s linked sound starts. Clamped so
    /// the reel stays inside its source — and said when it was.
    func setSoundEntryPoint(reelIndex: Int, frames: Int) {
        var edited = composition
        guard edited.reels.indices.contains(reelIndex),
              edited.reels[reelIndex].sound?.entryPoint != frames else { return }
        beginUndoStep()
        guard let applied = edited.setSoundEntryPoint(frames, reel: reelIndex) else { return }
        composition = edited
        document.reelAssetsChanged(compositionID: edited.uuid)
        probeError = nil
        if applied != frames {
            let reel = "\(reelIndex + 1)"
            let latest = Timecode(totalFrames: Int64(applied),
                                  frameRate: FrameRate.closest(to: edited.editRate)).smpteString
            probeInfo = String(localized: "Reel \(reel)'s sound can start no later than \(latest) — the reel would run past the end of its source.")
        } else {
            probeInfo = nil
        }
    }

    /// WAVs in the Bin, for the sound slot's menu. They route into the
    /// package's sound rather than sitting in one reel.
    var routableSoundSources: [DCPPoolAsset] {
        document.store.project.assetPool.assets.filter {
            $0.kind == .sound && !$0.canPlaceOnReel
        }
    }

    /// A WAV put on a sound slot. It is not reel essence — it becomes one
    /// through Import Audio, which wraps its routed channels into a sound track
    /// file — so this opens Import Audio with it, and the finished asset goes
    /// on THIS reel. Nothing else is touched: the sound used to be written into
    /// every reel without sound of its own.
    func importSound(_ asset: DCPPoolAsset, reelIndex: Int) {
        probeError = nil
        let reel = "\(reelIndex + 1)"
        probeInfo = String(localized: "Import Audio is open with “\(asset.name)”. After Import, the sound goes on reel \(reel) of this CPL — and nowhere else.")
        document.importSound(assetID: asset.id, reelIndex: reelIndex, compositionID: composition.uuid)
    }

    /// Put a Bin asset straight into a reel slot — no file panel, no re-probe.
    ///
    /// The slot's only route used to be an open panel, so assigning the very
    /// MXF already sitting in the project's Assets list meant finding it on
    /// disk again. Kind is checked here rather than assumed: a picture dragged
    /// onto a sound slot is a slip, and silently wrapping it would ship a
    /// package whose sound track is a picture.
    @discardableResult
    func assignPoolAsset(reelIndex: Int, kind: DCPAssetKind, assetID: UUID) -> Bool {
        guard composition.reels.indices.contains(reelIndex),
              let asset = document.store.project.assetPool.asset(id: assetID) else { return false }
        guard asset.kind == kind else {
            probeInfo = nil
            probeError = String(localized: "“\(asset.name)” is \(slotName(asset.kind)) essence — it cannot go in the \(slotName(kind)) slot.")
            return false
        }
        // A WAV reaches the same refusal by a different road, and the message
        // above turns into nonsense for it: the file IS sound, so being told
        // sound cannot go in the sound slot explains nothing and offers no way
        // forward. It is refused because copying its bytes into the slot would
        // ship a WAV renamed as MXF — and because the package has a proper
        // route for one, which this now names.
        guard asset.canPlaceOnReel else {
            importSound(asset, reelIndex: reelIndex)
            return false
        }
        if kind == .subtitle {
            assignPoolSubtitle(reelIndex: reelIndex, assetID: assetID)
            return true
        }
        // Heal a pool asset that predates the picture-geometry fix before
        // building the ref — the store's own placement path does the same, and
        // a MainPicture without FrameRate/ScreenAspectRatio is schema-invalid.
        document.store.repairPictureGeometry(of: assetID)
        let placed = document.store.project.assetPool.asset(id: assetID) ?? asset
        var ref = placed.assetRef()
        // The reel establishes how long it is; a placed asset is windowed to
        // fit rather than redefining the reel's length, which would break
        // RDD 52 §8.2's equal-Duration rule against the other tracks.
        let reelDuration = composition.reels[reelIndex].durationEditUnits
        if reelDuration > 0 { ref.duration = min(ref.duration, reelDuration) }
        beginUndoStep()
        ReelEditor.assignAsset(&composition, reelIndex: reelIndex, kind: kind, asset: ref)
        document.reelAssetsChanged(compositionID: composition.uuid)
        probeError = nil
        // Say when the reel is shorter than what was just put on it. Windowing
        // is deliberate — RDD 52 §8.2 wants every track in a reel to have the
        // same Duration — but it is not the operator's decision unless they
        // are told: replacing reel 2 with a re-graded master that runs 479
        // frames longer trimmed twenty seconds off the end and said "Reel 2
        // picture ← VIDEO_….mxf", which reads like success.
        // Counts as strings: an Int interpolation becomes %lld in the catalog
        // key and the generator has to agree with Foundation exactly, or the
        // lookup misses and the line ships English in every language.
        let trimmed = placed.durationEditUnits - ref.duration
        let trimmedFrames = "\(trimmed)"
        let reelFrames = "\(ref.duration)"
        probeInfo = trimmed > 0
            ? String(localized: "Reel \(reelIndex + 1) \(slotName(kind)) ← \(asset.name) — trimmed by \(trimmedFrames) frame(s) to the reel's \(reelFrames). Change the reel duration to keep all of it.")
            : String(localized: "Reel \(reelIndex + 1) \(slotName(kind)) ← \(asset.name).")
        return true
    }

    /// A drop on a reel as a whole: the asset's own kind picks the slot.
    func acceptDrop(id: UUID, reelIndex: Int) {
        if document.store.pictureSource(id) != nil {
            assignPictureSource(reelIndex: reelIndex, sourceID: id)
            return
        }
        if document.store.soundSource(id) != nil {
            assignSoundSource(reelIndex: reelIndex, sourceID: id)
            return
        }
        if let asset = document.store.project.assetPool.asset(id: id) {
            assignPoolAsset(reelIndex: reelIndex, kind: asset.kind, assetID: id)
            return
        }
        acceptDrop(id: id, reelIndex: reelIndex, kind: .subtitle)
    }

    /// A drop onto a reel slot: a Bin asset or a subtitle source, resolved by
    /// id the same way the timeline and the Bin's own menu resolve it.
    func acceptDrop(id: UUID, reelIndex: Int, kind: DCPAssetKind) {
        if let video = document.store.pictureSource(id) {
            guard kind == .picture else {
                probeInfo = nil
                probeError = String(localized: "“\(video.name)” is \(slotName(.picture)) essence — it cannot go in the \(slotName(kind)) slot.")
                return
            }
            assignPictureSource(reelIndex: reelIndex, sourceID: id)
            return
        }
        if let source = document.store.soundSource(id) {
            guard kind == .sound else {
                probeInfo = nil
                probeError = String(localized: "“\(source.name)” is \(slotName(.sound)) essence — it cannot go in the \(slotName(kind)) slot.")
                return
            }
            assignSoundSource(reelIndex: reelIndex, sourceID: id)
            return
        }
        if document.store.project.assetPool.asset(id: id) != nil {
            assignPoolAsset(reelIndex: reelIndex, kind: kind, assetID: id)
            return
        }
        if kind == .subtitle,
           document.store.project.subtitleSources.contains(where: { $0.id == id })
            || projectSubtitleTracks.contains(where: { $0.id == id }) {
            beginUndoStep()
            assignProjectSubtitle(reelIndex: reelIndex, trackID: id)
            return
        }
        probeInfo = nil
        probeError = document.store.project.subtitleSources.contains(where: { $0.id == id })
            ? String(localized: "A subtitle can only go in a subtitle slot.")
            : String(localized: "That asset can't go on this reel.")
    }

    func assignAsset(reelIndex: Int, kind: DCPAssetKind) {
        beginUndoStep()
        pendingSlot = (reelIndex, kind)
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Assign")
        panel.message = String(localized: "Choose the MXF for this \(slotName(kind)) slot.")
        if panel.runModal() == .OK, let url = panel.url {
            probeAndAssign(url: url)
        }
    }

    func swapAsset(reelIndex: Int, kind: DCPAssetKind) {
        assignAsset(reelIndex: reelIndex, kind: kind)
    }

    func clearAsset(reelIndex: Int, kind: DCPAssetKind) {
        beginUndoStep()
        ReelEditor.clearAsset(&composition, reelIndex: reelIndex, kind: kind)
        document.reelAssetsChanged(compositionID: composition.uuid)
    }

    // MARK: Subtitle-specific sources (project track / new empty)

    /// Subtitle MXFs already in the Bin, offered by `subtitleSourceMenu`.
    /// Importing a subtitle file and then finding no way to attach it to an
    /// existing CPL — short of deleting and recreating the CPL, markers and
    /// all — is the dead end this closes.
    var poolSubtitleAssets: [DCPPoolAsset] {
        document.store.project.assetPool.assets.filter { $0.kind == .subtitle }
    }

    /// Attaches a Bin subtitle MXF to a reel: a passthrough reference (the
    /// file ships verbatim), flagged authored so it drives the
    /// composition-based export — mirroring what "Reference MXF…" sets —
    /// and windowed to the reel's duration.
    func assignPoolSubtitle(reelIndex: Int, assetID: UUID) {
        guard composition.reels.indices.contains(reelIndex),
              let asset = document.store.project.assetPool.asset(id: assetID) else { return }
        var ref = asset.assetRef()
        ref.isAuthored = true
        let reelDuration = composition.reels[reelIndex].durationEditUnits
        if reelDuration > 0 { ref.duration = min(ref.duration, reelDuration) }
        beginUndoStep()
        ReelEditor.assignAsset(&composition, reelIndex: reelIndex, kind: .subtitle, asset: ref)
        document.reelAssetsChanged(compositionID: composition.uuid)
        probeError = nil
        probeInfo = String(localized: "Reel \(reelIndex + 1) subtitle ← \(asset.name).")
    }

    /// Points a reel's subtitle slot at an existing project track. The reel's
    /// duration governs the CPL entry.
    ///
    /// Assigning BINDS the source to the reel (`DCPProjectStore.assign`), which
    /// says its cue times start at that reel's zero — the editing model the
    /// player and both exports now share. A track holding a whole feature's
    /// composition-time cues therefore belongs in the panel's track-based
    /// export, which slices it across the reels, and not in a reel slot; drop
    /// it on one and the pre-export overrun check says so.
    ///
    /// Warns (non-blocking) when the same track now feeds two different CPLs —
    /// identical subtitle content in two versions is almost always a mix-up.
    func assignProjectSubtitle(reelIndex: Int, trackID: UUID) {
        guard composition.reels.indices.contains(reelIndex) else { return }
        let duration = composition.reels[reelIndex].durationEditUnits
        let lang = projectSubtitleTracks.first { $0.id == trackID }?.language
        let ref = DCPAssetRef.projectSubtitle(
            trackID: trackID,
            editRateNum: composition.editRateNum,
            editRateDen: max(composition.editRateDen, 1),
            duration: duration,
            language: lang)
        ReelEditor.assignAsset(&composition, reelIndex: reelIndex, kind: .subtitle, asset: ref)
        document.reelAssetsChanged(compositionID: composition.uuid)
        // Record the assignment on the track too — the badge in the track list
        // then shows it permanently, even once another language version takes
        // this reel's slot.
        document.stampReelAssignment(trackID: trackID, reelIndex: reelIndex,
                                     compositionUUID: composition.uuid)
        if let clash = firstOtherCPLUsing(trackID: trackID) {
            probeError = String(localized: "This track is also assigned in CPL \(clash + 1) — the same subtitle in two CPLs is usually a mistake.")
        } else {
            probeError = nil
        }
        probeInfo = String(localized: "Reel \(reelIndex + 1) subtitle ← project track.")
    }

    /// The index of the first OTHER composition whose reels reference the
    /// given project track, or nil. Used to warn about the same subtitle
    /// being loaded into two CPLs.
    private func firstOtherCPLUsing(trackID: UUID) -> Int? {
        for (i, comp) in compositions.enumerated() where i != selectedCPL {
            if comp.reels.contains(where: { $0.subtitle?.sourceTrackID == trackID }) {
                return i
            }
        }
        return nil
    }

    /// Creates a fresh empty subtitle track sized to the reel — a non-printing
    /// cue spans the reel's exact composition-timeline window — and assigns it
    /// to the reel's subtitle slot. Sizing it to the reel (rather than a
    /// zero-length placeholder at time 0) means it survives reel slicing at
    /// export and carries the reel's exact duration. The user then fills in
    /// cues in the main editor.
    /// Language for a one-click new empty subtitle: the CPL's own language
    /// when set explicitly on the composition (never XX — a XX CPL is
    /// subtitle-free by definition); on Auto, the language already assigned
    /// to this CPL's reels (an EN CPL gets an EN empty track); else the first
    /// project subtitle track's language; else English. The user can re-tag
    /// the track afterwards in the main editor.
    var defaultEmptySubtitleLanguage: LanguageCode {
        if let lang = composition.language, !lang.isEmpty, lang != "XX" {
            return LanguageCode(ISDCFLanguageTable.bcp47(forDCNCTag: lang) ?? lang.lowercased())
        }
        for reel in composition.reels {
            if let lang = reel.subtitle?.language, !lang.isEmpty {
                return LanguageCode(lang)
            }
        }
        if let first = projectSubtitleTracks.first(where: { !$0.language.isEmpty }) {
            return LanguageCode(first.language)
        }
        return LanguageCode("en")
    }

    func assignEmptySubtitle(reelIndex: Int, language: LanguageCode) {
        guard composition.reels.indices.contains(reelIndex) else { return }
        let rate = FrameRate.closest(to: composition.editRate)
        let duration = Int64(composition.reels[reelIndex].durationEditUnits)
        // Reel-local empty track: a non-printing cue spans the reel's own
        // window (each reel starts at its own zero) and the track is marked
        // reel-local so the export uses it directly and the editor shows the
        // reel's own time base.
        var track = EmptySubtitleGenerator.makeReelTrack(
            language: language, frameRate: rate,
            startFrame: 0, durationFrames: duration)
        track.metadata[DCPPackageReader.reelLocalMetadataKey] = "1"
        track.metadata[DCPPackageReader.reelIndexMetadataKey] = String(reelIndex)
        track.metadata[DCPPackageReader.reelCompositionMetadataKey] = composition.uuid.uuidString
        let id = document.addPreparedSubtitleTrack(track)
        objectWillChange.send()
        assignProjectSubtitle(reelIndex: reelIndex, trackID: id)
        probeInfo = String(localized: "Reel \(reelIndex + 1) subtitle ← new empty track (\(language.rawValue), \(duration) frames).")
    }

    // MARK: Probe plumbing

    private func probeAndAddReel(from url: URL) {
        Task { @MainActor in
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try MXFProbe.probe(url: url)
                }.value
                let adopted = adoptEditRate(ofEssence: result.kind, rateNum: result.editRateNum,
                                            rateDen: result.editRateDen, named: url.lastPathComponent)
                ReelEditor.addReel(&composition, from: result, filePath: url.path)
                probeError = nil
                probeInfo = [adopted, String(localized: "Added reel: \(result.essenceTypeLabel) · \(result.durationEditUnits) frames · \(result.standard.displayName).")]
                    .compactMap { $0 }.joined(separator: " ")
            } catch {
                probeError = error.localizedDescription
                probeInfo = nil
            }
        }
    }

    /// #34, for a picture placed straight from the reel editor rather than
    /// through the Assets: every CPL of a project with nothing in it yet takes
    /// the picture's rate, by the store's rule, in the same undo step as the
    /// placement that follows. Returns the sentence that says so.
    func adoptEditRate(ofEssence kind: DCPAssetKind, rateNum: Int, rateDen: Int,
                       named name: String) -> String? {
        guard kind == .picture,
              let rate = DCPProjectStore.editRateToAdopt(in: document.store.project,
                                                         pictureRateNum: rateNum,
                                                         pictureRateDen: rateDen)
        else { return nil }
        var set = compositions
        for index in set.indices {
            set[index].editRateNum = rate.num
            set[index].editRateDen = rate.den
        }
        compositions = set
        return AlphaDCPModel.editRateAdoptedMessage(rate: rate, pictureName: name)
    }

    private func probeAndAssign(url: URL) {
        guard let slot = pendingSlot else { return }
        Task { @MainActor in
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try MXFProbe.probe(url: url)
                }.value
                if result.kind != slot.kind {
                    probeError = String(localized: "Probed essence is \(result.essenceTypeLabel), not \(slotName(slot.kind)) — assigned anyway.")
                } else {
                    probeError = nil
                }
                let adopted = slot.kind == .picture
                    ? adoptEditRate(ofEssence: result.kind, rateNum: result.editRateNum,
                                    rateDen: result.editRateDen, named: url.lastPathComponent) : nil
                var asset = result.assetRef(filePath: url.path)
                // A subtitle MXF referenced here is user-authored, so it drives
                // the composition-based export (copied verbatim into the package).
                if slot.kind == .subtitle { asset.isAuthored = true }
                ReelEditor.assignAsset(&composition,
                                       reelIndex: slot.reelIndex,
                                       kind: slot.kind,
                                       asset: asset)
                document.reelAssetsChanged(compositionID: composition.uuid)
                probeInfo = [adopted, String(localized: "Assigned \(result.essenceTypeLabel) (\(result.durationEditUnits) frames) to \(slotName(slot.kind)).")]
                    .compactMap { $0 }.joined(separator: " ")
            } catch {
                probeError = error.localizedDescription
                probeInfo = nil
            }
            pendingSlot = nil
        }
    }

    private func slotName(_ kind: DCPAssetKind) -> String {
        switch kind {
        case .picture: return "picture"
        case .sound: return "sound"
        case .subtitle: return "subtitle"
        }
    }
}

// MARK: - DCPAssetRef convenience (encryption check)

private extension DCPAssetRef {
    var isEncrypted: Bool { keyID != nil }
}

/// A frame count edited as timecode at the composition's rate. Takes anything
/// `Timecode.parseLenient` reads, and commits on Return or when focus leaves;
/// an unreadable entry snaps back rather than committing something guessed.
private struct FrameTimecodeField: View {
    let frames: Int
    let rate: Double
    let onCommit: (Int) -> Void

    @State private var text = ""
    @FocusState private var focused: Bool

    private var frameRate: FrameRate { FrameRate.closest(to: rate) }

    private func format(_ value: Int) -> String {
        Timecode(totalFrames: Int64(value), frameRate: frameRate).smpteString
    }

    var body: some View {
        TextField("", text: $text)
            .textFieldStyle(.roundedBorder)
            .font(.system(.caption2, design: .monospaced))
            .frame(width: 96)
            .focused($focused)
            .onAppear { text = format(frames) }
            .onChange(of: frames) { _, value in if !focused { text = format(value) } }
            .onSubmit(commit)
            .onChange(of: focused) { _, isFocused in if !isFocused { commit() } }
    }

    private func commit() {
        guard let timecode = Timecode.parseLenient(text, frameRate: frameRate) else {
            text = format(frames)
            return
        }
        onCommit(Int(timecode.totalFrames))
    }
}


/// The CPL's title, edited as a draft and written to the project when the
/// operator stops typing, presses Return or leaves the field — and before
/// anything reads the project (`AlphaDCPModel.commitPendingEdits`).
///
/// The draft belongs to the CPL it was started on, so a commit that lands
/// after the tabs moved to another CPL still renames the right one.
private struct CommittedTitleField: View {
    let title: String
    let compositionID: UUID
    let pendingEdits: PendingEdits
    /// Shown while the field is empty: the ISDCF name proposed for this CPL.
    var placeholder: String = ""
    /// The cursor came or went — for the menu's Naming Helper…, which names
    /// the field the cursor is in.
    var onFocusChange: (Bool) -> Void = { _ in }
    let commit: (UUID, String) -> Void

    @StateObject private var draft = TitleDraft()
    @FocusState private var focused: Bool

    var body: some View {
        TextField("Composition title", text: $draft.text,
                  // A proposal, not the CPL's name: in the naming
                  // placeholders' one style, so it cannot pass for a title.
                  prompt: placeholder.isEmpty ? nil : NamingPlaceholder.text(placeholder))
            .textFieldStyle(.roundedBorder)
            .font(.callout.monospaced())
            .focused($focused)
            .onAppear(perform: start)
            .onChange(of: draft.text) { _, _ in draft.edited() }
            .onSubmit { draft.flush() }
            .onChange(of: focused) { _, isFocused in
                if !isFocused { draft.flush() }
                onFocusChange(isFocused)
            }
            .onChange(of: compositionID) { _, _ in
                draft.flush()
                start()
                if focused { onFocusChange(true) }
            }
            // Whether or not the field has focus: a change made elsewhere
            // (the naming helper, ⌘Z) must not be overwritten by the next
            // commit of an older draft. Ignored for another CPL's title on a
            // tab switch, which the handler above deals with.
            .onChange(of: title) { _, newTitle in
                draft.projectTitleChanged(to: newTitle, for: compositionID)
            }
            .onDisappear {
                draft.flush()
                // A field that is gone is not where the cursor is.
                onFocusChange(false)
            }
    }

    private func start() {
        draft.start(title: title, compositionID: compositionID,
                    registry: pendingEdits, blankForUnnamed: true, commit: commit)
    }
}

/// A reel slot in the Composition pane pointing at its row in the Assets
/// (#30): hovering lights the row there, a click selects it. A click on the
/// slot's own buttons and menus stays theirs — the tap is simultaneous, and a
/// slot with no Bin row (an OV's file) does nothing.
private struct EssenceLink: ViewModifier {
    let essence: DCPReelEssence?
    let document: AlphaDCPDocument

    func body(content: Content) -> some View {
        if let id = essence?.binItemID {
            content
                .onHover { inside in
                    if inside { document.hoverEssence(id) } else { document.endHoverEssence(id) }
                }
                .simultaneousGesture(TapGesture().onEnded { document.selectEssence(id) })
                .onDisappear { document.endHoverEssence(id) }
        } else {
            content
        }
    }
}
