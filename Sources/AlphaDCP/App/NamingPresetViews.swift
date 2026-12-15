import SwiftUI
import AppKit
import AlphaDCPKit

// MARK: - Saving and managing naming presets, from the naming helper

extension NamingPresetList {
    /// The list's name, as the helper's sheets say it.
    var title: String {
        switch self {
        case .studio: return String(localized: "Studio presets")
        case .facility: return String(localized: "Facility presets")
        case .customModifier: return String(localized: "Custom modifier presets")
        case .aspectRatio: return String(localized: "Aspect ratio presets")
        }
    }
}

extension NamingPreset {
    /// "CODE — description", or the code alone.
    var menuTitle: String { description.isEmpty ? code : "\(code) — \(description)" }
}

/// What the helper asked for: save the field's value as a preset, or manage
/// a list.
enum NamingPresetRequest: Identifiable {
    case save(NamingPresetList, code: String)
    case manage(NamingPresetList)

    var id: String {
        switch self {
        case .save(let list, let code): return "save-\(list.rawValue)-\(code)"
        case .manage(let list): return "manage-\(list.rawValue)"
        }
    }
}

/// A combo field's preset actions: offered with its menu.
struct NamingPresetActions {
    let list: NamingPresetList
    let presets: [NamingPreset]
    let readOnly: Bool
    let request: (NamingPresetRequest) -> Void
}

/// "Save as Preset…": the code is the field's, the description is asked.
struct NamingPresetSaveSheet: View {
    @ObservedObject var model: NamingPresetsModel
    let list: NamingPresetList
    @State var code: String
    @State private var description = ""
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section(list.title) {
                    NamingTextField(title: String(localized: "Code"), text: $code)
                    NamingTextField(title: String(localized: "Description"), text: $description,
                                    help: String(localized: "What the code stands for. For a studio or facility, it is written into the CPL's Distributor or Facility when a name using the code is accepted."))
                }
                if failed {
                    Text(model.statusText).font(.caption).foregroundStyle(.orange)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button(String(localized: "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Save")) {
                    Task {
                        if await model.add(NamingPreset(code: code, description: description), to: list) {
                            dismiss()
                        } else {
                            failed = true
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(code.trimmingCharacters(in: .whitespaces).isEmpty || model.isReadOnly)
            }
            .padding(12)
        }
        .frame(width: 440)
        .onAppear {
            description = NamingPresets.preset(code, in: model.presets(list),
                                               caseSensitive: list.codesAreCaseSensitive)?.description ?? ""
        }
    }
}

/// The Manage sheet's rows: each row its own identity (not its place, nor
/// its code, which is being typed), and the list the draft was built from
/// — the base of the merge when it is saved, whatever was read meanwhile.
struct NamingPresetDraft: Equatable {
    struct Row: Identifiable, Equatable {
        let id: UUID
        var preset: NamingPreset
        init(_ preset: NamingPreset) { id = UUID(); self.preset = preset }
    }

    private(set) var base: [NamingPreset]
    var rows: [Row]

    init(_ presets: [NamingPreset]) {
        base = presets
        rows = presets.map(Row.init)
    }

    var presets: [NamingPreset] { rows.map(\.preset) }
    var isEdited: Bool { presets != base }

    /// The list read again: taken, as the new base, while nothing is
    /// edited; an edited draft keeps the base it was built from.
    mutating func reread(_ presets: [NamingPreset]) {
        if !isEdited { self = NamingPresetDraft(presets) }
    }

    mutating func add() { rows.append(Row(NamingPreset(code: ""))) }

    mutating func delete(_ ids: Set<UUID>) { rows.removeAll { ids.contains($0.id) } }
}

/// "Manage Presets…": add, edit, delete and reorder one list. The rows are a
/// draft; Save writes it, merged by code with what another station wrote
/// since the draft was built.
struct NamingPresetManageSheet: View {
    @ObservedObject var model: NamingPresetsModel
    let list: NamingPresetList
    @State private var draft = NamingPresetDraft([])
    @State private var selection: Set<UUID> = []
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(list.title).font(.headline).padding([.horizontal, .top], 12)
            Text(model.statusText)
                .font(.caption)
                .foregroundStyle(model.isReadOnly || failed ? Color.orange : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
            List(selection: $selection) {
                ForEach($draft.rows) { $row in
                    HStack(spacing: 8) {
                        TextField(String(localized: "Code"), text: $row.preset.code,
                                  prompt: NamingPlaceholder.text(String(localized: "Code")))
                            .font(.body.monospaced())
                            .frame(width: 110)
                        TextField(String(localized: "Description"), text: $row.preset.description,
                                  prompt: NamingPlaceholder.text(String(localized: "Description")))
                    }
                    .labelsHidden()
                    .tag(row.id)
                }
                .onMove { draft.rows.move(fromOffsets: $0, toOffset: $1) }
                .onDelete { draft.rows.remove(atOffsets: $0); selection = [] }
            }
            .disabled(model.isReadOnly)
            .frame(minHeight: 220)
            Divider()
            HStack {
                Button {
                    draft.add()
                } label: {
                    Image(systemName: "plus")
                }
                .controlSize(.small)
                .help(String(localized: "Add a preset"))
                Button {
                    draft.delete(selection)
                    selection = []
                } label: {
                    Image(systemName: "minus")
                }
                .controlSize(.small)
                .disabled(selection.isEmpty)
                .help(String(localized: "Delete the selected presets"))
                Spacer()
                Button(String(localized: "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Save")) {
                    Task {
                        if await model.save(draft.presets, to: list, base: draft.base) {
                            dismiss()
                        } else {
                            failed = true
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.isReadOnly)
            }
            .padding(12)
        }
        .frame(width: 520, height: 420)
        .onAppear { draft = NamingPresetDraft(model.presets(list)) }
        .task {
            // Read again, in case another station changed the list; a draft
            // already edited meanwhile keeps its own base.
            await model.reload()
            draft.reread(model.presets(list))
        }
    }
}

// MARK: - Settings ▸ Metadata: where the presets are kept

/// The presets folder, chosen as the key library's folders are in Key
/// Management: this Mac's own by default, or a folder on a share or kept in
/// step by a sync client, so that every station choosing it uses the same
/// presets.
struct NamingPresetsFolderSection: View {
    @ObservedObject var model: NamingPresetsModel = .shared

    var body: some View {
        Section {
            LabeledContent(String(localized: "Naming presets folder")) {
                HStack {
                    Text(verbatim: (model.folder.path as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(model.folder.path)
                    Button(String(localized: "Choose…")) { choose() }
                }
            }
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: model.statusText)
                    .font(.caption)
                    .foregroundStyle(model.isReadOnly ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if model.chosenFolder != nil {
                    Button(String(localized: "Use This Mac's Folder")) {
                        Task { await model.useFolder(nil) }
                    }
                    .controlSize(.small)
                }
            }
        } header: {
            Text("Naming presets")
        } footer: {
            Text("The studio, facility, custom modifier and aspect ratio presets the naming helper offers, one JSON file per list. Choose a folder on a server share, or one kept by a cloud client, for every station that chooses it to share them. When it can't be reached, the presets last read from it are offered and can't be changed until it is back.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .task { await model.reload() }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Use This Folder")
        panel.directoryURL = model.folder
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await model.useFolder(url) }
    }
}
