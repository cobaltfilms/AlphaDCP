import SwiftUI
import AlphaDCPKit

// MARK: - What an import of CERTS folders would create, before it does
//
// A folder of certificates can be one cinema with a subfolder per screen, or a
// distributor's delivery with a subfolder per cinema. The planner guesses; the
// sheet shows the guess and lets the operator correct it — the toggle between
// the two readings, each site's name and category — before anything is
// written. An import that made forty one-screen "cinemas" out of one
// multiplex, or one cinema out of forty, is tedious to undo by hand.

struct KeyImportSheet: View {
    @State var plan: KeyImportPlan
    @ObservedObject var store: KeyLibraryStore
    let onImport: (KeyImportPlan) -> Void
    @Environment(\.dismiss) private var dismiss

    init(plan: KeyImportPlan, store: KeyLibraryStore, onImport: @escaping (KeyImportPlan) -> Void) {
        _plan = State(initialValue: plan)
        self.store = store
        self.onImport = onImport
    }

    private var included: [KeyImportPlan.ProposedSite] {
        plan.sites.filter { $0.isIncluded && $0.deviceCount > 0 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import Certificates").font(.headline)
            // One folder that can be read two ways gets the one toggle at the
            // top. Several get one each, beside their own sites: a guess that
            // is right for a distributor's delivery and wrong for a
            // multiplex chosen with it must be correctable on its own.
            if plan.splittableSources.count == 1, let source = plan.splittableSources.first {
                groupingControl(for: source)
            }
            List {
                if plan.splittableSources.count > 1 {
                    ForEach(plan.sources) { source in
                        Section {
                            if source.canSplit { groupingControl(for: source) }
                            ForEach(source.sites) { proposed in row(proposed) }
                        } header: {
                            Text(verbatim: source.folder.lastPathComponent).font(.headline)
                                .help(source.folder.path)
                        }
                    }
                } else {
                    ForEach(plan.sites) { proposed in
                        row(proposed)
                    }
                }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            .frame(minHeight: 200)
            Picker(String(localized: "File in"), selection: $plan.destinationFolderID) {
                Text("The top of each site's category").tag(UUID?.none)
                ForEach(destinations, id: \.id) { destination in
                    Text(verbatim: destination.title).tag(UUID?.some(destination.id))
                }
            }
            Text("A site of the other category goes to the top of its own.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                let sitesText = "\(included.count)"
                let devicesText = "\(included.reduce(0) { $0 + $1.deviceCount })"
                Text("\(sitesText) site(s), \(devicesText) certificate(s)")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(String(localized: "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Import")) {
                    // A proposed site with no certificate would only be made
                    // and removed again; it is not part of what was asked for.
                    var settled = plan
                    for site in settled.sites where site.deviceCount == 0 {
                        settled.update(site.id) { $0.isIncluded = false }
                    }
                    onImport(settled)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(included.isEmpty)
            }
        }
        .padding()
        .frame(width: 640, height: 480)
    }

    /// The two readings of one chosen folder, and what the current one means.
    private func groupingControl(for source: KeyImportPlan.Source) -> some View {
        let folder = source.folder
        let grouping = Binding<KeyImportPlan.Grouping>(
            get: { plan.sources.first { $0.folder == folder }?.grouping ?? .single },
            set: { plan.setGrouping($0, for: folder) })
        return VStack(alignment: .leading, spacing: 4) {
            Picker(String(localized: "Read as"), selection: grouping) {
                Text("One site per subfolder").tag(KeyImportPlan.Grouping.perSubfolder)
                Text("One site").tag(KeyImportPlan.Grouping.single)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Text(grouping.wrappedValue == .perSubfolder
                 ? String(localized: "The subfolders look like separate places rather than the screens of one cinema.")
                 : String(localized: "The subfolders look like the screens or equipment of one cinema. Choose “One site per subfolder” if each is a place of its own."))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func row(_ proposed: KeyImportPlan.ProposedSite) -> some View {
        let id = proposed.id
        let countText = "\(proposed.deviceCount)"
        return HStack(spacing: 8) {
            Toggle(isOn: Binding(get: { proposed.isIncluded },
                                 set: { on in plan.update(id) { $0.isIncluded = on } })) {
                EmptyView()
            }
            .labelsHidden()
            .disabled(proposed.deviceCount == 0)
            TextField(String(localized: "Name"),
                      text: Binding(get: { proposed.name },
                                    set: { name in plan.update(id) { $0.name = name } }))
                .textFieldStyle(.roundedBorder)
            Picker(String(localized: "Kind"),
                   selection: Binding(get: { proposed.kind },
                                      set: { kind in plan.update(id) { $0.kind = kind } })) {
                Text(verbatim: KeySite.Kind.cinema.categoryTitle).tag(KeySite.Kind.cinema)
                Text(verbatim: KeySite.Kind.facility.categoryTitle).tag(KeySite.Kind.facility)
            }
            .labelsHidden()
            .frame(width: 190)
            Text(verbatim: proposed.deviceCount == 1 ? String(localized: "1 certificate")
                                                     : String(localized: "\(countText) certificates"))
                .font(.caption).foregroundStyle(proposed.deviceCount == 0 ? .red : .secondary)
                .frame(width: 90, alignment: .trailing)
            Image(systemName: proposed.verdict == nil ? "questionmark.circle" : "info.circle")
                .foregroundStyle(.secondary)
                .help(proposed.verdict.map { String(localized: "Classified automatically: \($0.reason)") }
                      ?? String(localized: "The certificates don't say whether this is a cinema or a lab."))
        }
        .opacity(proposed.isIncluded && proposed.deviceCount > 0 ? 1 : 0.5)
        .help(proposed.folder.path)
    }

    private struct Destination {
        var id: UUID
        var title: String
    }

    /// Every folder, by its full path, cinemas first.
    private var destinations: [Destination] {
        let library = store.library
        var out: [Destination] = []
        func walk(_ nodes: [KeyTreeNode], kind: KeySite.Kind) {
            for node in nodes {
                guard let folder = node.folder else { continue }
                let path = [kind.categoryTitle] + library.folderPath(to: folder.id).map(\.name)
                out.append(Destination(id: folder.id, title: path.joined(separator: " ▸ ")))
                walk(node.children ?? [], kind: kind)
            }
        }
        for kind in KeySite.Kind.allCases { walk(library.tree(kind: kind), kind: kind) }
        return out
    }
}
