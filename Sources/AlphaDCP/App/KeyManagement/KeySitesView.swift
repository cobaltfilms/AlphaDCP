import SwiftUI
import AppKit
import AlphaSubDCPWrite
import AlphaSubUI
import AlphaDCPKit

// MARK: - The address book: cinemas and facilities
//
// A tree on the left, the selected site on the right: its details, and one row
// per projector with the certificate it was delivered with and when that
// certificate runs out. The expiry is the point of keeping them — a cinema
// whose certificate lapses next week is a phone call to make now, not a
// rejected KDM on opening night.
//
// The tree has two fixed categories, cinemas and labs, each with folders of
// its own: a distributor delivering to four hundred screens files them by
// circuit or by region, and a flat list of four hundred names is not an
// address book anyone can use. Both categories are always shown, even empty,
// because they are also where things are dropped.
//
// Nothing here keeps a copy of the library. Every row is read from the store
// as it is now, and every change goes back through the store by id — a sync
// pass can replace the library under the sidebar at any moment, and a view
// holding its own copy would write the old one back.

struct KeySitesView: View {
    @ObservedObject var keys: KeyManagementModel
    @ObservedObject var store: KeyLibraryStore

    /// - Parameter initialSelection: what is selected when the view first
    ///   appears; empty selects the first site shown.
    init(keys: KeyManagementModel, initialSelection: Set<UUID> = []) {
        self.keys = keys
        self.store = keys.store
        _selection = State(initialValue: initialSelection)
    }

    /// Sites and folders, mixed: a folder is selected to file new things in
    /// it, sites to act on several at once.
    @State private var selection: Set<UUID> = []
    @State private var search = ""
    @State private var message: String?
    @State private var pendingRemoval: [UUID] = []
    /// Folders the operator asked to delete, waiting for the confirmation.
    @State private var pendingFolderDeletion: [KeyFolder] = []
    @State private var renamingFolder: KeyFolder?
    @State private var folderName = ""
    @State private var importSheet: ImportSheetItem?
    @State private var planning = false
    @State private var showingLibrary = false
    @State private var dropTarget: KeyDropTarget?
    /// Remembered across launches: an operator who keeps one circuit open
    /// should find it open tomorrow.
    @AppStorage("KeyManagement.expandedFolders") private var expandedText = ""

    struct ImportSheetItem: Identifiable {
        let id = UUID()
        var plan: KeyImportPlan
    }

    private var library: KeyLibrary { store.library }

    private var expanded: Binding<Set<UUID>> {
        Binding(get: { KeySidebarExpansion.decode(expandedText) },
                set: { expandedText = KeySidebarExpansion.encode($0) })
    }

    private var selectedSiteIDs: [UUID] {
        library.sites.filter { selection.contains($0.id) }
            .sorted(by: { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
            .map(\.id)
    }

    private var selectedFolderIDs: [UUID] {
        library.folders.filter { selection.contains($0.id) }.map(\.id)
    }

    var body: some View {
        HSplitView {
            sidebar
                .frame(minWidth: 240, idealWidth: 290, maxWidth: 400)
            detail
                .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            // The first row as the tree shows it: cinemas before facilities.
            if selection.isEmpty, let first = firstSiteShown() { selection = [first] }
        }
        .onChange(of: store.library) { _, library in
            // A site removed here or at another station leaves the selection.
            let ids = Set(library.sites.map(\.id)).union(library.folders.map(\.id))
            if !selection.isSubset(of: ids) { selection.formIntersection(ids) }
        }
        .alert(removalTitle,
               isPresented: Binding(get: { !pendingRemoval.isEmpty },
                                    set: { if !$0 { pendingRemoval = [] } })) {
            Button(String(localized: "Remove"), role: .destructive) { removeSites(pendingRemoval) }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(verbatim: removalMessage)
        }
        .alert(pendingFolderDeletion.count > 1 ? String(localized: "Delete these folders?")
                                               : String(localized: "Delete this folder?"),
               isPresented: Binding(get: { !pendingFolderDeletion.isEmpty },
                                    set: { if !$0 { pendingFolderDeletion = [] } }),
               presenting: pendingFolderDeletion) { folders in
            Button(folders.count > 1 ? String(localized: "Delete Folders") : String(localized: "Delete Folder"),
                   role: .destructive) {
                do {
                    try store.deleteFolders(Set(folders.map(\.id)))
                    selection.subtract(folders.map(\.id))
                } catch {
                    message = error.localizedDescription
                }
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: { folders in
            if folders.count == 1, let folder = folders.first {
                Text("What is in “\(folder.name)” moves up to where the folder was. No site is removed.")
            } else {
                let countText = "\(folders.count)"
                Text("What is in these \(countText) folders moves up to where they were. No site is removed.")
            }
        }
        .sheet(item: $renamingFolder) { folder in
            NameSheet(title: String(localized: "Rename Folder"), name: $folderName,
                      confirm: String(localized: "Rename")) {
                do { try store.renameFolder(id: folder.id, to: folderName) }
                catch { message = error.localizedDescription }
            }
        }
        .sheet(item: $importSheet) { item in
            KeyImportSheet(plan: item.plan, store: store) { plan in finishImport(plan) }
        }
        .sheet(isPresented: $showingLibrary) {
            KeyLibrarySheet(keys: keys, sync: keys.sync)
        }
    }

    // MARK: The sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            TextField(String(localized: "Search"), text: $search)
                .textFieldStyle(.roundedBorder)
                .padding(8)
            List(selection: $selection) {
                ForEach(KeySite.Kind.allCases, id: \.self) { kind in
                    Section {
                        let nodes = library.tree(kind: kind, query: search)
                        if nodes.isEmpty {
                            emptyCategoryRow(kind)
                        }
                        ForEach(nodes) { node in
                            KeyTreeRow(node: node, searching: isSearching, expanded: expanded,
                                       selection: selection, library: library,
                                       dropTarget: $dropTarget, drop: drop)
                        }
                    } header: {
                        categoryHeader(kind)
                    }
                }
            }
            .listStyle(.sidebar)
            .contextMenu(forSelectionType: UUID.self) { ids in rowMenu(ids) }
            Divider()
            HStack(spacing: 6) {
                Menu {
                    Button(String(localized: "New Cinema")) { newSite(.cinema) }
                    Button(String(localized: "New Lab or Distributor")) { newSite(.facility) }
                    Button(String(localized: "New Folder")) { newFolderFromSelection() }
                    Divider()
                    Button(String(localized: "Import a CERTS Folder…")) { importFolders() }
                } label: {
                    Image(systemName: "plus")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(String(localized: "New site, new folder, or import certificates"))
                Button {
                    removeSelection()
                } label: {
                    Image(systemName: "minus")
                }
                .buttonStyle(.borderless)
                .disabled(!canRemoveSelection)
                .help(isMixedSelection
                      ? String(localized: "Select only sites, or only folders, to remove them.")
                      : String(localized: "Remove the selected sites or folders"))
                if planning { ProgressView().controlSize(.small) }
                Spacer()
                if let message {
                    Text(verbatim: message).font(.caption2).foregroundStyle(.secondary)
                        .lineLimit(2)
                        .help(message)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            Divider()
            KeyLibraryStatusBar(sync: keys.sync) { showingLibrary = true }
        }
    }

    /// Sites and folders together are two different acts — removing sites,
    /// emptying folders — and one button doing only half of them, silently,
    /// is worse than asking for one kind at a time.
    private var isMixedSelection: Bool {
        !selectedSiteIDs.isEmpty && !selectedFolderIDs.isEmpty
    }

    private var canRemoveSelection: Bool {
        !selection.isEmpty && !isMixedSelection
    }

    private func removeSelection() {
        guard canRemoveSelection else { return }
        if !selectedSiteIDs.isEmpty {
            pendingRemoval = selectedSiteIDs
        } else {
            pendingFolderDeletion = selectedFolderIDs.compactMap(library.folder(id:))
        }
    }

    private var isSearching: Bool {
        !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func categoryHeader(_ kind: KeySite.Kind) -> some View {
        let count = library.sites.filter { $0.kind == kind }.count
        let target = KeyDropTarget.category(kind)
        return HStack {
            Text(verbatim: kind.categoryTitle)
            Spacer()
            Text(verbatim: "\(count)").monospacedDigit().foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
        .highlighted(dropTarget == target)
        .dropDestination(for: String.self) { items, _ in
            drop(items, target)
        } isTargeted: { targeted in
            if targeted { dropTarget = target } else if dropTarget == target { dropTarget = nil }
        }
        .contextMenu {
            Button(String(localized: "New Folder")) { newFolder(kind: kind, parent: nil) }
            Button(kind == .cinema ? String(localized: "New Cinema") : String(localized: "New Lab or Distributor")) {
                newSite(kind, in: nil)
            }
        }
    }

    private func emptyCategoryRow(_ kind: KeySite.Kind) -> some View {
        let target = KeyDropTarget.category(kind)
        let text = isSearching ? String(localized: "No match")
            : kind == .cinema ? String(localized: "No cinemas yet")
            : String(localized: "No labs or distributors yet")
        return Text(verbatim: text)
            .font(.caption).foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .highlighted(dropTarget == target)
            .dropDestination(for: String.self) { items, _ in
                drop(items, target)
            } isTargeted: { targeted in
                if targeted { dropTarget = target } else if dropTarget == target { dropTarget = nil }
            }
    }

    /// The first site in the order the tree shows them, folders opened or not.
    private func firstSiteShown() -> UUID? {
        func first(in nodes: [KeyTreeNode]) -> UUID? {
            for node in nodes {
                if let site = node.site { return site.id }
                if let found = first(in: node.children ?? []) { return found }
            }
            return nil
        }
        for kind in KeySite.Kind.allCases {
            if let id = first(in: library.tree(kind: kind)) { return id }
        }
        return nil
    }

    // MARK: Context menus

    @ViewBuilder
    private func rowMenu(_ ids: Set<UUID>) -> some View {
        let sites = library.sites.filter { ids.contains($0.id) }
        let folders = library.folders.filter { ids.contains($0.id) }
        if ids.isEmpty {
            ForEach(KeySite.Kind.allCases, id: \.self) { kind in
                Button(kind == .cinema ? String(localized: "New Folder in Cinemas")
                                       : String(localized: "New Folder in Labs and distributors")) {
                    newFolder(kind: kind, parent: nil)
                }
            }
        } else if folders.isEmpty {
            siteMenu(sites)
        } else if sites.isEmpty, folders.count == 1, let folder = folders.first {
            folderMenu(folder)
        } else {
            Menu(String(localized: "Move to")) {
                KeyMoveTargets(library: library, excluding: Set(folders.map(\.id))) { target in
                    move(sites: sites.map(\.id), folders: folders.map(\.id), to: target)
                }
            }
            if sites.isEmpty {
                Divider()
                Button(String(localized: "Delete Folders…")) { pendingFolderDeletion = folders }
            }
        }
    }

    @ViewBuilder
    private func siteMenu(_ sites: [KeySite]) -> some View {
        let ids = sites.map(\.id)
        Menu(String(localized: "Move to")) {
            KeyMoveTargets(library: library, excluding: []) { target in
                move(sites: ids, folders: [], to: target)
            }
        }
        Button(String(localized: "Classify Automatically")) { classify(ids) }
        if sites.contains(where: { !$0.splitGroups().isEmpty }) {
            Button(String(localized: "Split by Folder")) { split(sites.map(\.id)) }
        }
        if sites.count == 1, let site = sites.first {
            Button(String(localized: "Issue to This Site…")) {
                keys.issue(.init(kind: site.kind == .cinema ? .kdm : .dkdm,
                                 deviceIDs: Set(site.devices.map(\.id))))
            }
            .disabled(site.devices.isEmpty)
        }
        Divider()
        Button(String(localized: "Remove…")) { pendingRemoval = ids }
    }

    @ViewBuilder
    private func folderMenu(_ folder: KeyFolder) -> some View {
        Button(String(localized: "New Folder Inside")) { newFolder(kind: folder.kind, parent: folder.id) }
        Button(folder.kind == .cinema ? String(localized: "New Cinema Here")
                                      : String(localized: "New Lab or Distributor Here")) {
            newSite(folder.kind, in: folder.id)
        }
        Divider()
        Button(String(localized: "Rename…")) { beginRename(folder) }
        Menu(String(localized: "Move to")) {
            KeyMoveTargets(library: library, excluding: [folder.id]) { target in
                move(sites: [], folders: [folder.id], to: target)
            }
        }
        Button(String(localized: "Classify Automatically")) {
            classify(Array(library.siteIDs(inFolderTree: folder.id)))
        }
        .disabled(library.siteIDs(inFolderTree: folder.id).isEmpty)
        Divider()
        Button(String(localized: "Delete Folder…")) { pendingFolderDeletion = [folder] }
    }

    // MARK: The detail pane

    @ViewBuilder
    private var detail: some View {
        let sites = selectedSiteIDs
        if sites.count == 1, let id = sites.first {
            KeySiteDetail(keys: keys, store: store, siteID: id, message: $message) { ids in
                select(ids)
            }
            .id(id)
        } else if sites.count > 1 {
            multipleSitesDetail(sites)
        } else if let folder = selectedFolderIDs.first.flatMap(library.folder(id:)), selection.count == 1 {
            folderDetail(folder)
        } else {
            emptyDetail
        }
    }

    private func multipleSitesDetail(_ ids: [UUID]) -> some View {
        let countText = "\(ids.count)"
        return VStack(spacing: 14) {
            Image(systemName: "square.stack.3d.up").font(.system(size: 40)).foregroundStyle(.tertiary)
            Text("\(countText) sites selected").font(.title3)
            HStack {
                Menu {
                    KeyMoveTargets(library: library, excluding: []) { target in
                        move(sites: ids, folders: [], to: target)
                    }
                } label: {
                    Text("Move to")
                }
                .fixedSize()
                Button(String(localized: "Classify Automatically")) { classify(ids) }
                Button(String(localized: "Remove…")) { pendingRemoval = ids }
            }
            Text("Drag them onto a folder or a category to move them, or use the menu.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding()
    }

    private func folderDetail(_ folder: KeyFolder) -> some View {
        let count = library.siteIDs(inFolderTree: folder.id).count
        let countText = "\(count)"
        let path = ([folder.kind.categoryTitle] + library.folderPath(to: folder.id).map(\.name))
            .joined(separator: " ▸ ")
        return VStack(spacing: 12) {
            Image(systemName: "folder").font(.system(size: 40)).foregroundStyle(.tertiary)
            Text(verbatim: folder.name).font(.title3)
            Text(verbatim: path).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: count == 1 ? String(localized: "1 site") : String(localized: "\(countText) sites"))
                .foregroundStyle(.secondary)
            HStack {
                Button(folder.kind == .cinema ? String(localized: "New Cinema Here")
                                              : String(localized: "New Lab or Distributor Here")) {
                    newSite(folder.kind, in: folder.id)
                }
                Button(String(localized: "New Folder Inside")) { newFolder(kind: folder.kind, parent: folder.id) }
                Button(String(localized: "Rename…")) { beginRename(folder) }
            }
        }
        .padding()
    }

    private var emptyDetail: some View {
        VStack(spacing: 12) {
            Image(systemName: "building.2").font(.system(size: 40)).foregroundStyle(.tertiary)
            Text("Keep each cinema's certificates here once, and issue to its screens by ticking them.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
                .frame(maxWidth: 360)
            HStack {
                Button(String(localized: "Import a CERTS Folder…")) { importFolders() }
                Button(String(localized: "New Lab or Distributor")) { newSite(.facility) }
            }
        }
        .padding()
    }

    // MARK: Removal

    private var removalTitle: String {
        pendingRemoval.count > 1 ? String(localized: "Remove these sites?")
                                 : String(localized: "Remove this site?")
    }

    private var removalMessage: String {
        if pendingRemoval.count > 1 {
            let countText = "\(pendingRemoval.count)"
            return String(localized: "\(countText) sites and their certificates leave the address book. KDMs already issued are not affected, and the history keeps its record of them.")
        }
        let name = pendingRemoval.first.flatMap(library.site(id:))?.name ?? ""
        return String(localized: "\(name) and its certificates leave the address book. KDMs already issued are not affected, and the history keeps its record of them.")
    }

    private func removeSites(_ ids: [UUID]) {
        do {
            for id in ids { try store.removeSite(id: id) }
            selection.subtract(ids)
        } catch {
            message = error.localizedDescription
        }
    }

    // MARK: Actions

    /// Selects and reveals: the folders above each site are opened, or a site
    /// made inside a closed folder would be selected out of sight.
    private func select(_ ids: Set<UUID>) {
        var open = expanded.wrappedValue
        for id in ids {
            let folderID = library.site(id: id).flatMap { library.effectiveFolderID(of: $0) }
                ?? library.folder(id: id).flatMap { library.effectiveParentID(of: $0) }
            for folder in library.folderPath(to: folderID) { open.insert(folder.id) }
        }
        expanded.wrappedValue = open
        selection = ids
    }

    /// Where a new site of `kind` goes when made from the "+" menu: into the
    /// selected folder, or beside the selected site, when they are of that
    /// category; otherwise at the top of it.
    private func insertionFolder(for kind: KeySite.Kind) -> UUID? {
        guard selection.count == 1, let id = selection.first else { return nil }
        if let folder = library.folder(id: id), folder.kind == kind { return folder.id }
        if let site = library.site(id: id), site.kind == kind { return library.effectiveFolderID(of: site) }
        return nil
    }

    private func newSite(_ kind: KeySite.Kind) {
        newSite(kind, in: insertionFolder(for: kind))
    }

    private func newSite(_ kind: KeySite.Kind, in folder: UUID?) {
        let name = kind == .cinema ? String(localized: "New Cinema")
                                   : String(localized: "New Lab or Distributor")
        let site = KeySite(kind: kind, name: name,
                           languageCode: Locale.current.language.languageCode?.identifier ?? "en",
                           folderID: folder)
        do {
            try store.upsert(site)
            select([site.id])
        } catch {
            message = error.localizedDescription
        }
    }

    /// "+ ▸ New Folder": inside the selected folder, beside the selected
    /// site, or at the top of Cinemas.
    private func newFolderFromSelection() {
        if selection.count == 1, let id = selection.first {
            if let folder = library.folder(id: id) { return newFolder(kind: folder.kind, parent: folder.id) }
            if let site = library.site(id: id) {
                return newFolder(kind: site.kind, parent: library.effectiveFolderID(of: site))
            }
        }
        newFolder(kind: .cinema, parent: nil)
    }

    private func newFolder(kind: KeySite.Kind, parent: UUID?) {
        do {
            let folder = try store.createFolder(name: String(localized: "New Folder"), kind: kind, parentID: parent)
            if let parent { expanded.wrappedValue.insert(parent) }
            select([folder.id])
            beginRename(folder)
        } catch {
            message = error.localizedDescription
        }
    }

    private func beginRename(_ folder: KeyFolder) {
        folderName = folder.name
        renamingFolder = folder
    }

    private func move(sites: [UUID], folders: [UUID], to target: KeyDropTarget) {
        do {
            var moved = 0
            if !folders.isEmpty { moved += try KeyDrop.perform(.folders(folders), on: target, store: store) }
            if !sites.isEmpty { moved += try KeyDrop.perform(.sites(sites), on: target, store: store) }
            if moved > 0 { reveal(target) }
        } catch {
            message = error.localizedDescription
        }
    }

    /// Opens the folder something was moved into, so it stays in sight.
    private func reveal(_ target: KeyDropTarget) {
        if case .folder(let id) = target {
            var open = expanded.wrappedValue
            for folder in library.folderPath(to: id) { open.insert(folder.id) }
            expanded.wrappedValue = open
        }
    }

    /// A drop from the sidebar or the screens table. Anything that is not one
    /// of our payloads, or cannot go there, is refused.
    private func drop(_ items: [String], _ target: KeyDropTarget) -> Bool {
        dropTarget = nil
        let payloads = items.compactMap(KeyDragPayload.init)
        guard !payloads.isEmpty else { return false }
        var moved = 0
        do {
            for payload in payloads {
                let count = try KeyDrop.perform(payload, on: target, store: store)
                moved += count
                if case .devices = payload, case .site(let to) = target, count > 0,
                   let site = library.site(id: to) {
                    let countText = "\(count)"
                    message = String(localized: "\(countText) certificate(s) moved to \(site.name).")
                }
            }
        } catch {
            message = error.localizedDescription
            return false
        }
        if moved > 0 { reveal(target) }
        return moved > 0
    }

    private func classify(_ ids: [UUID]) {
        do {
            let moved = try store.classifyAutomatically(Set(ids))
            let countText = "\(moved)"
            message = moved == 0 ? String(localized: "Every site is already in the right category.")
                                 : String(localized: "\(countText) site(s) moved to the other category.")
        } catch {
            message = error.localizedDescription
        }
    }

    private func split(_ ids: [UUID]) {
        do {
            var created: [KeySite] = []
            for id in ids { created += try store.splitByFolder(siteID: id) }
            let countText = "\(created.count)"
            message = String(localized: "\(countText) site(s) made from the folders.")
            if !created.isEmpty { select(Set(created.map(\.id))) }
        } catch {
            message = error.localizedDescription
        }
    }

    // MARK: Importing

    private func importFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Choose a cinema's certificate folder, or a distributor's folder with one subfolder per cinema. Choose several to import several at once.")
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let urls = panel.urls
        planning = true
        // Reading every certificate in a distributor's folder can take a
        // while on a server share; the address book stays usable meanwhile.
        Task { @MainActor in
            let plan = await Task.detached(priority: .userInitiated) {
                KeyImportPlanner.plan(folders: urls)
            }.value
            planning = false
            importSheet = ImportSheetItem(plan: plan)
        }
    }

    /// Reading the certificates again — from a server share, for four
    /// hundred cinemas — happens off the main actor, as the plan did; only
    /// the one change to the address book is made on it.
    private func finishImport(_ plan: KeyImportPlan) {
        planning = true
        let root = store.root
        Task { @MainActor in
            defer { planning = false }
            do {
                let prepared = try await Task.detached(priority: .userInitiated) {
                    try KeyLibraryStore.prepare(plan, root: root)
                }.value
                let result = try store.importPrepared(prepared)
                let sitesText = "\(result.sites.count)"
                let addedText = "\(result.report.added.count)"
                let skippedText = "\(result.report.skipped.count)"
                var text = String(localized: "\(sitesText) site(s) created, \(addedText) certificate(s) added, \(skippedText) file(s) skipped.")
                if !result.notCreated.isEmpty {
                    let names = result.notCreated.joined(separator: ", ")
                    text += " " + String(localized: "Already in the address book: \(names).")
                }
                message = text
                if !result.sites.isEmpty { select(Set(result.sites.map(\.id))) }
            } catch {
                message = error.localizedDescription
            }
        }
    }
}

// MARK: - One row of the tree, and what is inside it

private struct KeyTreeRow: View {
    let node: KeyTreeNode
    let searching: Bool
    @Binding var expanded: Set<UUID>
    let selection: Set<UUID>
    let library: KeyLibrary
    @Binding var dropTarget: KeyDropTarget?
    let drop: ([String], KeyDropTarget) -> Bool

    var body: some View {
        switch node.content {
        case .folder(let folder):
            DisclosureGroup(isExpanded: Binding(
                get: { expanded.contains(folder.id) },
                set: { open in if open { expanded.insert(folder.id) } else { expanded.remove(folder.id) } })) {
                ForEach(node.children ?? []) { child in
                    KeyTreeRow(node: child, searching: searching, expanded: $expanded,
                               selection: selection, library: library,
                               dropTarget: $dropTarget, drop: drop)
                }
            } label: {
                folderLabel(folder)
            }
        case .site(let site):
            siteLabel(site)
        }
    }

    private func folderLabel(_ folder: KeyFolder) -> some View {
        let target = KeyDropTarget.folder(folder.id)
        return HStack {
            Label {
                Text(verbatim: folder.name)
            } icon: {
                Image(systemName: dropTarget == target ? "folder.fill" : "folder")
            }
            Spacer()
            Text(verbatim: "\(node.siteCount)").monospacedDigit()
                .font(.caption).foregroundStyle(.secondary)
        }
        .tag(folder.id)
        .highlighted(dropTarget == target)
        .draggable(KeyDragPayload.folders(dragged(folder.id, among: Set(library.folders.map(\.id)))).string)
        .dropDestination(for: String.self) { items, _ in
            drop(items, target)
        } isTargeted: { targeted in
            if targeted { dropTarget = target } else if dropTarget == target { dropTarget = nil }
        }
    }

    private func siteLabel(_ site: KeySite) -> some View {
        let target = KeyDropTarget.site(site.id)
        let verdict = CertificateClassifier.classify(devices: site.devices)
        let count = site.devices.count
        let countText = "\(count)"
        let path = searching ? node.path.joined(separator: " ▸ ") : ""
        let detail = [path, site.city,
                      count == 1 ? String(localized: "1 certificate")
                                 : String(localized: "\(countText) certificates")]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        let help = verdict.map { verdict in
            verdict.kind == site.kind
                ? String(localized: "Classified automatically: \(verdict.reason)")
                : String(localized: "Its certificates suggest the other category: \(verdict.reason)")
        } ?? ""
        return HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: site.name)
                Text(verbatim: detail)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            switch site.worstExpiry() {
            case .expired:
                Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red)
                    .help(String(localized: "A certificate here has expired."))
            case .expiresSoon:
                Image(systemName: "clock.badge.exclamationmark").foregroundStyle(.orange)
                    .help(String(localized: "A certificate here expires within 30 days."))
            default:
                EmptyView()
            }
        }
        .help(help)
        .tag(site.id)
        .highlighted(dropTarget == target)
        .draggable(KeyDragPayload.sites(dragged(site.id, among: Set(library.sites.map(\.id)))).string)
        // Only screens are dropped on a site.
        .dropDestination(for: String.self) { items, _ in
            drop(items.filter { $0.hasPrefix(KeyDragPayload.devicePrefix) }, target)
        } isTargeted: { targeted in
            if targeted { dropTarget = target } else if dropTarget == target { dropTarget = nil }
        }
    }

    /// Dragging a row that is part of the selection drags the selection,
    /// limited to rows of the same sort; dragging any other row drags it alone.
    private func dragged(_ id: UUID, among kindIDs: Set<UUID>) -> [UUID] {
        guard selection.contains(id) else { return [id] }
        return [id] + selection.filter { $0 != id && kindIDs.contains($0) }.sorted { $0.uuidString < $1.uuidString }
    }
}

private extension View {
    func highlighted(_ on: Bool) -> some View {
        background(RoundedRectangle(cornerRadius: 4)
            .fill(on ? Color.accentColor.opacity(0.25) : .clear)
            .padding(.horizontal, -4))
    }
}

// MARK: - "Move to ▸"

/// The two categories and every folder in them, as menu items. Folders being
/// moved, and everything inside them, are left out: a folder cannot go into
/// itself.
struct KeyMoveTargets: View {
    let library: KeyLibrary
    let excluding: Set<UUID>
    let action: (KeyDropTarget) -> Void

    var body: some View {
        let excluded = excluding.reduce(into: excluding) { $0.formUnion(library.descendantFolderIDs(of: $1)) }
        ForEach(KeySite.Kind.allCases, id: \.self) { kind in
            Menu(kind.categoryTitle) {
                Button(String(localized: "Top Level")) { action(.category(kind)) }
                let folders = library.tree(kind: kind).filter { $0.folder != nil && !excluded.contains($0.id) }
                if !folders.isEmpty { Divider() }
                ForEach(folders) { node in
                    FolderMenuItem(node: node, excluded: excluded, action: action)
                }
            }
        }
    }

    private struct FolderMenuItem: View {
        let node: KeyTreeNode
        let excluded: Set<UUID>
        let action: (KeyDropTarget) -> Void

        var body: some View {
            let name = node.folder?.name ?? ""
            let subfolders = (node.children ?? []).filter { $0.folder != nil && !excluded.contains($0.id) }
            if subfolders.isEmpty {
                Button(name) { action(.folder(node.id)) }
            } else {
                Menu(name) {
                    Button(name) { action(.folder(node.id)) }
                    Divider()
                    ForEach(subfolders) { child in
                        FolderMenuItem(node: child, excluded: excluded, action: action)
                    }
                }
            }
        }
    }
}

/// Every site but one, filed as the sidebar files them: the destinations of
/// "Move to Site ▸".
private struct KeySiteTargets: View {
    let library: KeyLibrary
    let excluding: UUID
    let action: (UUID) -> Void

    var body: some View {
        ForEach(KeySite.Kind.allCases, id: \.self) { kind in
            let nodes = Self.pruned(library.tree(kind: kind), excluding: excluding)
            if !nodes.isEmpty {
                Menu(kind.categoryTitle) {
                    ForEach(nodes) { node in Item(node: node, action: action) }
                }
            }
        }
    }

    /// The tree without the excluded site and without folders that hold no
    /// other site — an empty submenu is a dead end.
    static func pruned(_ nodes: [KeyTreeNode], excluding: UUID) -> [KeyTreeNode] {
        nodes.compactMap { node in
            if node.site != nil { return node.id == excluding ? nil : node }
            var copy = node
            copy.children = pruned(node.children ?? [], excluding: excluding)
            return (copy.children ?? []).isEmpty ? nil : copy
        }
    }

    private struct Item: View {
        let node: KeyTreeNode
        let action: (UUID) -> Void

        var body: some View {
            if let site = node.site {
                Button(site.name) { action(site.id) }
            } else {
                Menu(node.folder?.name ?? "") {
                    ForEach(node.children ?? []) { child in Item(node: child, action: action) }
                }
            }
        }
    }
}

// MARK: - A name, asked for

struct NameSheet: View {
    let title: String
    @Binding var name: String
    let confirm: String
    let action: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: title).font(.headline)
            TextField(String(localized: "Name"), text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit { action(); dismiss() }
            HStack {
                Spacer()
                Button(String(localized: "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(confirm) { action(); dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding()
        .frame(width: 340)
    }
}

// MARK: - One site

private struct KeySiteDetail: View {
    @ObservedObject var keys: KeyManagementModel
    @ObservedObject var store: KeyLibraryStore
    let siteID: UUID
    @Binding var message: String?
    /// Selects sites in the sidebar: the ones a split or "New Site from
    /// Selection" just made.
    let select: (Set<UUID>) -> Void

    @State private var draft = KeySite(name: "")
    @State private var loaded = false
    @State private var lastReport: KeyLibraryStore.ImportReport?
    @State private var selectedDevices: Set<UUID> = []
    @State private var renaming: KeyDevice?
    @State private var newName = ""
    @State private var newSiteDevices: Set<UUID> = []
    @State private var newSiteName = ""
    @State private var askingNewSiteName = false
    @State private var gettingFromDolby = false

    private var site: KeySite? { store.library.site(id: siteID) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                classifierHint
                Section {
                    Picker(String(localized: "Kind"), selection: $draft.kind) {
                        Text("Cinema — receives KDMs").tag(KeySite.Kind.cinema)
                        Text("Lab or distributor — receives DKDMs").tag(KeySite.Kind.facility)
                    }
                    HelpTextField(String(localized: "Name"), text: $draft.name)
                    HelpTextField(String(localized: "City"), text: $draft.city)
                    HelpTextField(String(localized: "Country"), text: $draft.country)
                    HelpTextField(String(localized: "Email"), text: $draft.email,
                                  prompt: "projection@cinema.example",
                                  help: String(localized: "Where its keys are sent. Several addresses can be separated by commas."))
                    Picker(selection: $draft.languageCode) {
                        ForEach(KDMDelivery.Language.allCases) { language in
                            Text(verbatim: language.endonym).tag(language.rawValue)
                        }
                    } label: {
                        FieldLabel(String(localized: "Projectionist's language"),
                                   help: String(localized: "The language the covering email is written in."))
                    }
                    HelpTextField(String(localized: "Notes"), text: $draft.notes)
                }
                Section {
                    devicesTable
                    HStack {
                        Button(String(localized: "Add Certificates…")) { addCertificates() }
                        Button(String(localized: "Get from Dolby…")) { gettingFromDolby = true }
                            .help(String(localized: "Dolby publishes the certificates of its servers and media blocks — Doremi's and NEC's IMS among them — by serial number. For other makes, see “Where certificates come from” in the User Guide."))
                        Button(String(localized: "Replace Certificate…")) { replaceCertificate() }
                            .disabled(selectedDevices.count != 1)
                            .help(String(localized: "The projector or media block was replaced: keep the screen, take the new certificate."))
                        Spacer()
                        Button(String(localized: "Issue to This Site…")) {
                            keys.issue(.init(kind: draft.kind == .cinema ? .kdm : .dkdm,
                                             deviceIDs: Set(site?.devices.map(\.id) ?? [])))
                        }
                        .disabled(site?.devices.isEmpty ?? true)
                    }
                    // Device names with a "/", or named after the folder their
                    // certificate lay in, came from subfolders of what was
                    // imported: usually a distributor's folder of several
                    // cinemas, taken in as one site by an older import.
                    if let site, !site.splitGroups().isEmpty {
                        HStack {
                            Text("These screens came from several folders. If each folder is a different place, make one site per folder.")
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Button(String(localized: "Split by Folder")) { splitByFolder() }
                        }
                    }
                    if let lastReport {
                        ForEach(Array(lastReport.skipped.enumerated()), id: \.offset) { _, skip in
                            Text(verbatim: "· \(skip.file) — \(skip.reason)")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text(draft.kind == .cinema ? String(localized: "Screens") : String(localized: "Certificates"))
                } footer: {
                    if (site?.devices.count ?? 0) > 1 {
                        Text("Drag screens onto another site in the list to move them there.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
        }
        .sheet(isPresented: $gettingFromDolby) {
            DolbyCertificateSheet(store: store, siteID: siteID) { report in
                lastReport = report
                let addedText = "\(report.added.count)"
                message = String(localized: "\(addedText) certificate(s) added.")
            }
        }
        .onAppear {
            if let site { draft = site }
            loaded = true
        }
        .onChange(of: site) { _, newValue in
            // Changed elsewhere — a sync pass, the classifier, a move. The
            // fields follow, or the next keystroke would write the old values
            // back over the new ones.
            guard let newValue, !Self.sameFields(newValue, draft) else { return }
            draft = newValue
        }
        .onChange(of: draft) { oldValue, newValue in
            guard loaded, let current = site else { return }
            do {
                // Another category is a move: the site leaves its folder for
                // the top of the other category, as dragging it there would.
                if newValue.kind != current.kind {
                    try store.moveSites([siteID], toFolder: nil, kind: newValue.kind)
                }
                // Only the fields the operator just changed are written, on
                // the site as the store holds it at that moment. Writing the
                // whole draft back — or a copy of the site taken before a
                // sync pass brought in another station's version — would put
                // old screens and old fields over new ones.
                // A draft just refreshed from the store differs from it in
                // nothing, and writes nothing.
                var fields: [WritableKeyPath<KeySite, String>] = []
                for field in [\KeySite.name, \KeySite.city, \KeySite.country, \KeySite.email,
                              \KeySite.languageCode, \KeySite.notes]
                where newValue[keyPath: field] != oldValue[keyPath: field]
                    && newValue[keyPath: field] != current[keyPath: field] {
                    fields.append(field)
                }
                guard !fields.isEmpty else { return }
                try store.updateSite(id: siteID) { site in
                    for field in fields { site[keyPath: field] = newValue[keyPath: field] }
                }
            } catch {
                message = error.localizedDescription
            }
        }
        .onChange(of: site?.devices.map(\.id) ?? []) { _, ids in
            selectedDevices.formIntersection(ids)
        }
        .sheet(item: $renaming) { device in
            NameSheet(title: String(localized: "Rename Screen"), name: $newName,
                      confirm: String(localized: "Rename")) {
                try? store.renameDevice(id: device.id, in: siteID, to: newName)
            }
        }
        .sheet(isPresented: $askingNewSiteName) {
            NameSheet(title: String(localized: "New Site from Selection"), name: $newSiteName,
                      confirm: String(localized: "Create")) {
                makeSite(from: newSiteDevices, named: newSiteName)
            }
        }
    }

    private static func sameFields(_ a: KeySite, _ b: KeySite) -> Bool {
        a.kind == b.kind && a.name == b.name && a.city == b.city && a.country == b.country
            && a.email == b.email && a.languageCode == b.languageCode && a.notes == b.notes
    }

    // MARK: What the certificates say

    /// Shown only when the certificates disagree with where the site is
    /// filed. It never moves the site by itself: the operator may know better
    /// (a lab that also runs a screening room), and a site placed by hand
    /// stays where it was placed.
    @ViewBuilder
    private var classifierHint: some View {
        if let site, let verdict = CertificateClassifier.classify(devices: site.devices),
           verdict.kind != site.kind {
            Section {
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: "lightbulb").foregroundStyle(.yellow)
                    Text(verbatim: verdict.kind == .facility
                         ? String(localized: "Looks like a lab: \(verdict.reason)")
                         : String(localized: "Looks like a cinema: \(verdict.reason)"))
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(verdict.kind == .facility ? String(localized: "Move to Labs and distributors")
                                                     : String(localized: "Move to Cinemas")) {
                        do { try store.moveSites([siteID], toFolder: nil, kind: verdict.kind) }
                        catch { message = error.localizedDescription }
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: Screens

    private var devicesTable: some View {
        Table(of: KeyDevice.self, selection: $selectedDevices) {
            TableColumn(String(localized: "Screen")) { device in
                Text(verbatim: device.name)
            }
            TableColumn(String(localized: "Device")) { device in
                Text(verbatim: device.certificate.commonName)
                    .help(device.certificate.organization ?? "")
            }
            TableColumn(String(localized: "Thumbprint")) { device in
                Text(verbatim: device.certificate.shortThumbprint)
                    .font(.caption.monospaced())
                    .help(device.certificate.thumbprint)
            }
            .width(min: 90, ideal: 100)
            TableColumn(String(localized: "Valid until")) { device in
                let (text, colour) = KeyManagementModel.expiryText(device.certificate)
                Text(verbatim: text).foregroundStyle(colour)
            }
        } rows: {
            ForEach(site?.devices ?? []) { device in
                TableRow(device)
                    .draggable(KeyDragPayload.devices(site: siteID, ids: draggedDevices(device.id)).string)
            }
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            deviceMenu(ids)
        }
        .frame(minHeight: 160)
    }

    /// The selection when the dragged row is part of it, the row alone
    /// otherwise — as in Finder.
    private func draggedDevices(_ id: UUID) -> [UUID] {
        guard selectedDevices.contains(id) else { return [id] }
        return (site?.devices ?? []).map(\.id).filter { selectedDevices.contains($0) }
    }

    @ViewBuilder
    private func deviceMenu(_ ids: Set<UUID>) -> some View {
        let devices = (site?.devices ?? []).filter { ids.contains($0.id) }
        if !devices.isEmpty {
            if devices.count == 1, let device = devices.first {
                Button(String(localized: "Rename…")) { newName = device.name; renaming = device }
            }
            Menu(String(localized: "Move to Site")) {
                KeySiteTargets(library: store.library, excluding: siteID) { destination in
                    do { try store.moveDevices(ids, from: siteID, to: destination) }
                    catch { message = error.localizedDescription }
                }
            }
            Button(String(localized: "New Site from Selection…")) {
                newSiteDevices = ids
                newSiteName = suggestedName(for: devices)
                askingNewSiteName = true
            }
            Divider()
            if devices.count == 1, let device = devices.first {
                Button(String(localized: "Show Certificate in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([store.certificateURL(for: device)])
                }
                Button(String(localized: "Copy Thumbprint")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(device.certificate.thumbprint, forType: .string)
                }
                Divider()
            }
            Button(String(localized: "Remove")) {
                for id in ids { try? store.removeDevice(id: id, from: siteID) }
            }
        }
    }

    /// Screens that came from one subfolder are most likely one place: that
    /// subfolder's name, date-stripped, is a better guess than the site's.
    private func suggestedName(for devices: [KeyDevice]) -> String {
        let heads = Set(devices.compactMap { device -> String? in
            guard let slash = device.name.firstIndex(of: "/") else { return nil }
            return String(device.name[..<slash])
        })
        if heads.count == 1, let head = heads.first, devices.allSatisfy({ $0.name.contains("/") }) {
            return KeyImportPlanner.strippingDate(head).name
        }
        return site?.name ?? ""
    }

    private func makeSite(from ids: Set<UUID>, named name: String) {
        do {
            let created = try store.newSite(fromDevices: ids, in: siteID, name: name)
            select([created.id])
        } catch {
            message = error.localizedDescription
        }
    }

    private func splitByFolder() {
        do {
            let created = try store.splitByFolder(siteID: siteID)
            let countText = "\(created.count)"
            message = String(localized: "\(countText) site(s) made from the folders.")
            if !created.isEmpty { select(Set(created.map(\.id))) }
        } catch {
            message = error.localizedDescription
        }
    }

    private func addCertificates() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowsOtherFileTypes = true
        panel.prompt = String(localized: "Add")
        panel.message = String(localized: "Choose certificate files, or the folder they came in")
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        do {
            lastReport = try store.addCertificates(panel.urls, to: siteID)
            let addedText = "\(lastReport?.added.count ?? 0)"
            message = String(localized: "\(addedText) certificate(s) added.")
        } catch {
            message = error.localizedDescription
        }
    }

    private func replaceCertificate() {
        guard selectedDevices.count == 1, let deviceID = selectedDevices.first else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsOtherFileTypes = true
        panel.prompt = String(localized: "Replace")
        panel.message = String(localized: "Choose the new certificate for this screen")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let info = try store.replaceCertificate(of: deviceID, in: siteID, with: url)
            message = String(localized: "Certificate replaced: \(info.commonName).")
        } catch {
            message = error.localizedDescription
        }
    }
}
