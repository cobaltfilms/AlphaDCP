import SwiftUI
import AppKit
import AlphaSubDCPRead
import AlphaDCPKit

// MARK: - The Composition pane as a list of CPLs
//
// The Composition pane under the viewer shows one CPL behind its tabs; the
// toggle in its header shows instead every CPL of the project on a line of
// its own: the tab's short label, then the CPL's whole name, aligned in a
// column so the names of one package's versions can be compared at a glance.
// It replaces the Compositions tab the navigator had, whose only use left was
// seeing the CPL names one under the other — and which, shown by default,
// hid the Assets.
//
// Nothing here is a second way of doing what the tabs do. A click on a line
// is the click on its tab (`ReelEditorModel.selectedCPL`); a committed name
// goes through `ReelEditorModel.setTitle`, the function the Content Title
// field commits through; the line's menu is the tab's menu
// (`CPLMenuItems`). The list holds no CPLs of its own: it reads them from
// the document on every draw.

struct CPLListPane: View {
    @ObservedObject var document: AlphaDCPDocument
    /// For the lock and AES chips, the key-file drop and the AlphaSUB items.
    @ObservedObject var model: AlphaDCPModel
    /// The CPL the window shows.
    var selectedCompositionID: UUID?

    /// The reel editor's model: the tabs' own calls, on this list's lines.
    @StateObject private var editor: ReelEditorModel
    /// The name being typed in a line. Committed on Return, on leaving the
    /// field, on choosing another CPL and before anything reads the project
    /// (`PendingEdits`); Escape drops it.
    @StateObject private var rename = AssetRenameDraft()
    @FocusState private var fieldFocused: Bool
    /// The widest short label, so the names start in one column.
    @State private var widestLabel: CGFloat = 0
    /// The pane's width, which bounds the label column.
    @State private var paneWidth: CGFloat = 0
    @Environment(\.consoleAccent) private var accent

    /// The label column takes at most this share of the pane: the names are
    /// what is being compared, and a long label is truncated before they are.
    static let labelColumnShare: CGFloat = 0.3

    private var labelWidth: CGFloat {
        guard widestLabel > 0 else { return 0 }
        guard paneWidth > 0 else { return widestLabel }
        return min(widestLabel, max(60, paneWidth * Self.labelColumnShare))
    }

    init(document: AlphaDCPDocument, model: AlphaDCPModel, selectedCompositionID: UUID?) {
        self.document = document
        self.model = model
        self.selectedCompositionID = selectedCompositionID
        _editor = StateObject(wrappedValue: ReelEditorModel(initial: document.dcpCompositions,
                                                           document: document))
    }

    var body: some View {
        let rows = CPLList.rows(compositions: editor.compositions, labels: editor.tabLabels,
                                currentID: selectedCompositionID)
        VStack(alignment: .leading, spacing: 0) {
            header(rowCount: rows.count)
            Hairline()
            List(selection: selectionBinding(rows)) {
                if rows.isEmpty {
                    Text("No CPLs").foregroundStyle(.secondary).font(.callout)
                }
                ForEach(rows) { row in
                    line(row, count: rows.count)
                        .tag(row.id)
                        .listRowSeparator(.hidden)
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 24)
            .onPreferenceChange(CPLListLabelWidthKey.self) { widestLabel = $0 }
            // The tab's menu on the line; a double-click names the CPL.
            .contextMenu(forSelectionType: UUID.self) { ids in
                if let id = ids.first, let row = rows.first(where: { $0.id == id }) {
                    menu(for: row, count: rows.count)
                }
            } primaryAction: { ids in
                if let id = ids.first { beginEditing(id) }
            }
            // Return names the current CPL, as in the Finder.
            .onKeyPress(.return) {
                guard !rename.isEditing,
                      let id = rows.first(where: \.isCurrent)?.id else { return .ignored }
                beginEditing(id)
                return .handled
            }

            // What the last duplicate or removal said — in the tabs' page
            // this shows under the reels.
            if let error = editor.probeError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12).padding(.vertical, 6)
            } else if let info = editor.probeInfo {
                Label(info, systemImage: "checkmark.circle.fill")
                    .font(.caption).foregroundStyle(.green)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12).padding(.vertical, 6)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { paneWidth = $0 }
        // Follow a selection made elsewhere (a tab, ⌘D, an import), as the
        // tabbed pane does, so the next click on a line is never mistaken
        // for the CPL already shown.
        .onAppear { editor.showComposition(selectedCompositionID) }
        .onChange(of: selectedCompositionID) { _, id in
            editor.showComposition(id)
            // Another CPL chosen, from here or elsewhere: the name being
            // typed is written first, to the CPL it was typed for.
            if rename.isEditing, rename.assetID != id { rename.commit() }
        }
        // Back to the tabs, another project: what was typed is written.
        .onDisappear { if rename.isEditing { rename.commit() } }
    }

    // MARK: Header

    private func header(rowCount: Int) -> some View {
        HStack(spacing: 6) {
            Text("Compositions")
                .consoleLabel(9)
            Text(verbatim: "\(rowCount)")
                .font(Theme.mono(10))
                .foregroundStyle(Theme.text3)
            Spacer(minLength: 4)
            // The strip's "+", in the list.
            Menu {
                CPLAddMenuItems(canDuplicate: rowCount > 0,
                                onDuplicateSelected: { commitThen { editor.addCPL() } },
                                onAddEmpty: { commitThen { editor.addEmptyCPL() } })
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 10, weight: .semibold))
            } primaryAction: {
                // With no CPL there is nothing to duplicate: a new one.
                commitThen { rowCount > 0 ? editor.addCPL() : editor.addEmptyCPL() }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(String(localized: "Duplicate the current CPL — reels, media, subtitles and markers are kept. Modify the copy before exporting: two CPLs cannot share a name or content."))
        }
        .padding(.horizontal, 12)
        .frame(height: 24)
    }

    // MARK: A line

    private func line(_ row: CPLList.Row, count: Int) -> some View {
        HStack(spacing: 8) {
            // The CPL the window shows, marked whether or not the list has
            // the focus (its selection is grey without it).
            Circle()
                .fill(accent.color)
                .frame(width: 6, height: 6)
                .opacity(row.isCurrent ? 1 : 0)
                .accessibilityHidden(true)

            shortLabel(row.label.display)

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Group {
                    if rename.assetID == row.id {
                        TextField("Composition title", text: $rename.text)
                            .textFieldStyle(.roundedBorder)
                            .font(Theme.ui(12).monospacedDigit())
                            .focused($fieldFocused)
                            .onSubmit { rename.commit() }
                            .onExitCommand { rename.cancel() }
                            .onChange(of: fieldFocused) { _, focused in
                                if !focused && rename.assetID == row.id { rename.commit() }
                            }
                    } else if row.title.isEmpty {
                        Text("Untitled CPL")
                            .font(Theme.ui(12))
                            .foregroundStyle(Theme.text3)
                    } else {
                        Text(verbatim: row.title)
                            .font(Theme.ui(12).monospacedDigit())
                            .foregroundStyle(Theme.text1)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(Text(verbatim: row.title))
                    }
                }
                // "CPL 2" is the label a new CPL is given, not a name: said, so
                // it reads as a place to name.
                Group {
                    if row.isUnnamed, rename.assetID != row.id {
                        Text("not named yet")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .fixedSize()
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let composition = document.dcpCompositions.first(where: { $0.uuid == row.id }) {
                CPLEncryptionBadges(model: model, composition: composition)
            }
        }
        .contentShape(Rectangle())
        // A .keys.json or .dcpdig dropped on a CPL unlocks the project, as
        // it did on the navigator's Compositions.
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first(where: CPLEncryptionBadges.looksLikeKeyFile) else { return false }
            return model.applyContentKeyFile(at: url)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(row.isCurrent ? [.isSelected] : [])
    }

    private func shortLabel(_ text: String) -> some View {
        Text(verbatim: text)
            .font(Theme.mono(10.5, weight: .medium))
            .foregroundStyle(Theme.text2)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(width: labelWidth > 0 ? labelWidth : nil, alignment: .leading)
            // Measured at its own width, whatever the column gives it.
            .background {
                Text(verbatim: text)
                    .font(Theme.mono(10.5, weight: .medium))
                    .fixedSize()
                    .hidden()
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(key: CPLListLabelWidthKey.self, value: proxy.size.width)
                        }
                    }
            }
    }

    // MARK: Menu

    @ViewBuilder
    private func menu(for row: CPLList.Row, count: Int) -> some View {
        CPLMenuItems(index: row.index, count: count, layout: .list,
                     onDuplicate: { index in commitThen { editor.addCPL(at: index) } },
                     onMoveBy: { index, delta in commitThen { editor.moveCPL(at: index, by: delta) } },
                     onRemove: { index in
                         // A name being typed for the CPL removed has
                         // nowhere to go.
                         if rename.assetID == row.id { rename.cancel() }
                         commitThen { editor.removeCPL(at: index) }
                     })
        Divider()
        Button("Rename\u{2026}") { beginEditing(row.id) }
        // What the navigator's Compositions offered and the tabs do not.
        Divider()
        Button("Edit Subtitles in AlphaSUB…") {
            commitThen { model.editCompositionSubtitlesInAlphaSub(compositionUUID: row.id) }
        }
        if model.hasPackageToOpenInAlphaSub {
            Button("Send to AlphaSUB (Read only)…") { commitThen { model.openPackageInAlphaSub() } }
        }
        Divider()
        EncryptAtExportMenuItem(model: model)
        Divider()
        CPLAddMenuItems(onDuplicateSelected: { commitThen { editor.addCPL() } },
                        onAddEmpty: { commitThen { editor.addEmptyCPL() } })
    }

    // MARK: Selection and naming

    /// The list's selection is the window's CPL. Choosing a line is clicking
    /// its tab; a name being typed is written first.
    private func selectionBinding(_ rows: [CPLList.Row]) -> Binding<UUID?> {
        Binding(
            get: { rows.first(where: \.isCurrent)?.id },
            set: { id in
                guard let id, let row = rows.first(where: { $0.id == id }) else { return }
                if rename.isEditing, rename.assetID != id { rename.commit() }
                editor.selectedCPL = row.index
            })
    }

    private func beginEditing(_ id: UUID) {
        guard let composition = document.dcpCompositions.first(where: { $0.uuid == id }) else { return }
        CPLListEditing.begin(rename, compositionID: id, title: composition.title,
                             editor: editor, registry: document.pendingEdits)
        // The field has to exist before it can take focus.
        DispatchQueue.main.async { fieldFocused = true }
    }

    /// A name being typed is written before a menu command reads the CPLs,
    /// as `commitPendingEdits` does before an export.
    private func commitThen(_ action: () -> Void) {
        if rename.isEditing { rename.commit() }
        action()
    }
}

/// The Composition pane header's switch between the CPL tabs and the list.
/// Drawn as the header's other icon buttons are (the fold chevron): same
/// box, same weight, lit in the accent while the list shows.
struct CompositionListToggle: View {
    @Binding var isOn: Bool

    var body: some View {
        Button { isOn.toggle() } label: {
            Image(systemName: "list.bullet")
                .font(.system(size: 10, weight: .semibold))
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(ConsoleIconButtonStyle(isOn: isOn))
        .help(isOn ? Text("Show Compositions as Tabs") : Text("Show Compositions as a List"))
        .accessibilityLabel(isOn ? Text("Show Compositions as Tabs") : Text("Show Compositions as a List"))
    }
}

/// Naming a CPL from its line, through the one rename the reel editor's title
/// field and tabs use.
@MainActor
enum CPLListEditing {
    /// Open the line's field on a CPL. What is typed is a pending edit from
    /// the start, so a save or an export with the field open writes it; it is
    /// written by `ReelEditorModel.setTitle`, which decides what a rename does.
    ///
    /// A field left as it opened writes nothing: the title may have been
    /// changed elsewhere meanwhile (the Metadata tab, the reel editor, an
    /// undo), and leaving the field must not put the old one back. What the
    /// operator typed is written, even over such a change: typing is the
    /// explicit act.
    static func begin(_ draft: AssetRenameDraft, compositionID: UUID, title: String,
                      editor: ReelEditorModel, registry: PendingEdits?) {
        let openingTitle = title
        draft.begin(assetID: compositionID, name: title, registry: registry) { id, text in
            guard text != openingTitle else { return }
            editor.setTitle(text, ofComposition: id)
        }
    }
}

// MARK: - Encryption, beside a CPL's name

/// The lock beside a CPL's name, and the AES chip when the export will
/// encrypt it.
///
/// The lock has three states, and the third one is the point: an encrypted
/// package that we hold the keys for looks different from one we do not.
/// Nothing at all for a clear package — a green open padlock on every
/// unencrypted CPL would be noise on the majority case.
struct CPLEncryptionBadges: View {
    @ObservedObject var model: AlphaDCPModel
    let composition: DCPComposition

    var body: some View {
        HStack(spacing: 6) {
            lock(model.encryptionState(of: composition))
            exportChip(model.exportEncryption)
        }
    }

    @ViewBuilder
    private func lock(_ state: DCPEncryptionState) -> some View {
        switch state {
        case .clear:
            EmptyView()
        case .locked(let missing):
            Image(systemName: "lock.fill")
                .foregroundStyle(DCPPalette.marker)
                .help(missing == 1
                      ? Text("Encrypted — 1 content key is missing. Drop its .dcpdig or .keys.json here, or use File ▸ Import Content Keys.")
                      : Text("Encrypted — \(missing) content keys are missing. Drop its .dcpdig or .keys.json here, or use File ▸ Import Content Keys."))
        case .unlocked:
            Image(systemName: "lock.open.fill")
                .foregroundStyle(DCPPalette.conformant)
                // Names the SOURCE, not just the state: it is a property of
                // this Mac, not of the package.
                .help(model.contentKeysSource.map {
                    Text("Encrypted, and \($0.description). The package itself is still encrypted for anyone else.")
                } ?? Text("Encrypted, and unlocked — every content key for this CPL is loaded."))
        }
    }

    /// The CPL's side of "Encrypt DCP at Export" (GitHub issue
    /// cobaltfilms/AlphaDCP#9): every CPL of the package is encrypted, or
    /// none is. A request InterOp cannot honour shows as a warning.
    @ViewBuilder
    private func exportChip(_ encryption: DCPExportEncryption) -> some View {
        if encryption.isEncrypting {
            ExportEncryptionBadge()
        } else if encryption.refusal != nil {
            ExportEncryptionBadge(style: .refused)
        }
    }

    /// Whether a dropped file is plausibly a content-key file.
    ///
    /// Checked before accepting, so dragging a subtitle, an MXF or a folder
    /// onto a CPL is declined and can be handled by whatever else wants it,
    /// rather than being swallowed here and reported as "no keys matched".
    static func looksLikeKeyFile(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        return name.hasSuffix(".keys.json") || name.hasSuffix(".dcpdig") || name.hasSuffix(".xml")
    }
}

/// The widest short label of the list.
private struct CPLListLabelWidthKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
