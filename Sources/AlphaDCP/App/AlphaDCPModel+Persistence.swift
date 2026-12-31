import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPWrite
import AlphaSubFormats
import AlphaSubDCPNaming
import AlphaSubDCPPlayback
import AlphaSubVideo
import Combine
import AlphaDCPKit
import AlphaDCPValidation
import AlphaSubUI
import AlphaSubRender

// MARK: - AlphaDCPModel: project lifecycle and saving
//
// Split out of AlphaDCPApp.swift, which had grown into a second god object.
// Holds the project lifecycle — new, create, open — and saving, including the
// dirty flag that keeps the title bar and the Save state honest.

extension AlphaDCPModel {

    // MARK: Lifecycle

    /// New Project asks what kind of DCP this is before anything else — the
    /// profile decides the schema, whether markers exist, and which
    /// conformance rules apply, so choosing it later means redoing work.
    func newProject() {
        guard confirmReplacingProject() else { return }
        pendingNewProjectAssets = []
        showingNewProject = true
    }

    func createProject(title: String, profile: DCPProfile, fps: Int) {
        var project = DCPProject(title: title.isEmpty ? "Untitled" : title,
                                 profile: profile)
        project.naming.filmTitle = title
        // The naming helper's title, as the convention writes one (#7).
        let filmTitle = DCPPackageName.filmTitle(fromProjectName: title)
        // The house's own facility, distributor, territory and luminance, set
        // once in Settings ▸ Metadata instead of typed into every project.
        project.cplMetadata = DCPMetadataDefaults.load().newProjectMetadata()
        // The title typed in the sheet is the film's: it is the CPL's "Full
        // content title" until someone says otherwise. It used to go into the
        // project and appear nowhere at all.
        let typed = title.trimmingCharacters(in: .whitespaces)
        naming.reset()
        naming.title = filmTitle
        // The house territory (Settings ▸ Metadata) is the project's from
        // the start, so it is the helper's too.
        naming.start(from: project.cplMetadata)
        // And the transport goes back to the start: the readout showed the
        // previous project's position over a composition with no picture.
        playbackEngine.seek(to: 0)
        if !typed.isEmpty {
            project.cplMetadata.contentTitleText = typed
            project.cplMetadata.annotationText = typed
        }
        store = DCPProjectStore(project: project)
        defaultEditRate = fps
        // "CPL 1" with one reel, so a new project is a place to drop essence
        // rather than an empty window whose first move is always the same
        // two clicks. Not undoable: there is nothing before it to go back to.
        addComposition(undoable: false)
        applyNewProjectEncryptionDefault()
        // Empty so far: the first asset put on its reel opens by itself.
        showOpenedProject()
        fileURL = nil
        markClean()
        migrationWarnings = []
        dismissMessage()
        showingNewProject = false
        // What was dropped on the welcome screen "as assets" lands in the
        // project it was dropped to make.
        if !pendingNewProjectAssets.isEmpty {
            let urls = pendingNewProjectAssets
            pendingNewProjectAssets = []
            importFiles(urls.flatMap(AssetImportService.expandedToImportableFiles))
        }
    }

    /// True for the untitled project AlphaDCP opens on: never saved, never
    /// edited, nothing in it. Dropping onto it is dropping onto an empty app.
    var projectIsPristine: Bool {
        guard let store else { return true }
        let project = store.project
        return fileURL == nil && !isDirty
            && project.sourcePackagePath == nil
            && project.subtitleSources.isEmpty
            && project.assetPool.assets.isEmpty
            && (project.soundSources ?? []).isEmpty
            && (project.pictureSources ?? []).isEmpty
    }

    /// Files dropped on the main window, outside the Assets and the timeline
    /// (which take their own drops). On the empty project the app starts with,
    /// that is the welcome-screen question; on a project in progress the files
    /// are assets for it.
    func handleMainWindowDrop(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        if projectIsPristine {
            handleLandingDrop(urls)
        } else {
            importFiles(urls.flatMap(AssetImportService.expandedToImportableFiles))
        }
    }

    // MARK: Dropped on the welcome screen

    /// Something was dropped where there is no project yet.
    ///
    /// A project file simply opens. Anything else is a question, because a DCP
    /// folder can mean two things: "open this package" (it becomes the
    /// project, with its CPLs, reels and markers) or "I want what is in it"
    /// (a new project of your own, with the package's picture, sound and
    /// subtitle files waiting in the Assets). Loose files can only be assets.
    func handleLandingDrop(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        if urls.count == 1, let url = urls.first,
           [DCPProjectArchive.fileExtension, "alphasub"].contains(url.pathExtension.lowercased()) {
            open(url)
            return
        }
        guard confirmReplacingProject() else { return }

        let package = urls.count == 1 ? urls.first.flatMap {
            AssetImportService.isDCPFolder($0) ? $0 : nil
        } : nil

        let alert = NSAlert()
        alert.alertStyle = .informational
        if let package {
            alert.messageText = String(localized: "What would you like to do with “\(package.lastPathComponent)”?")
            alert.informativeText = String(localized: "Open the DCP to check, play, version or correct it — it becomes the project, with its compositions, reels and markers.\n\nOr start a new project of your own and bring the package's picture, sound and subtitle files in as assets, to place on reels yourself.")
            alert.addButton(withTitle: String(localized: "Open the DCP"))
            alert.addButton(withTitle: String(localized: "New Project with Its Assets…"))
        } else {
            alert.messageText = urls.count == 1
                ? String(localized: "Start a new project with “\(urls[0].lastPathComponent)”?")
                : String(localized: "Start a new project with these \(urls.count) items?")
            alert.informativeText = String(localized: "A new project is created and the dropped files are added to its Assets, ready to place on reels. You choose the DCP profile, the title and the frame rate first.")
            alert.addButton(withTitle: String(localized: "New Project with These Assets…"))
        }
        alert.addButton(withTitle: String(localized: "Cancel"))

        let response = alert.runModal()
        let asAssets: Bool
        if package != nil {
            switch response {
            case .alertFirstButtonReturn:
                if let package { importDCP(at: package) }
                return
            case .alertSecondButtonReturn: asAssets = true
            default: return
            }
        } else {
            asAssets = response == .alertFirstButtonReturn
        }
        guard asAssets else { return }
        pendingNewProjectAssets = urls
        showingNewProject = true
    }

    /// A new CPL with one reel, named in sequence, at the project's edit rate
    /// (an existing CPL's, else the rate chosen at creation). Shared by New
    /// Project and the outline's "+": a CPL with no reels can hold nothing —
    /// the Bin's "Place on Reel" has nothing to list and the timeline has no
    /// lane to drop on — so the reel comes with it. Becomes the selection.
    @discardableResult
    func addComposition(undoable: Bool = true) -> UUID? {
        guard let store else { return nil }
        if undoable { store.snapshotForUndo() }
        let existing = store.project.compositions.first
        // "CPL n" is a label, not a name — the title field shows it empty,
        // with an ISDCF name proposed (`DCPPackageName.isUnnamedCPLTitle`).
        let id = store.addComposition(
            title: DCPPackageName.unnamedCPLTitle(store.project.compositions.count + 1),
            editRateNum: existing?.editRateNum ?? defaultEditRate,
            editRateDen: existing?.editRateDen ?? 1)
        _ = store.addReel(to: id)
        markDirty()
        selectedCompositionID = id
        return id
    }

    func openProject() {
        guard confirmReplacingProject() else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.alphaDCPProject]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        load(from: url)
    }

    /// Open whatever the user pointed us at: our own project, a legacy
    /// `.alphasub` to migrate, or a DCP folder to import.
    func open(_ url: URL) {
        switch url.pathExtension.lowercased() {
        case DCPProjectArchive.fileExtension:
            guard confirmReplacingProject() else { return }
            load(from: url)
        case "alphasub":
            guard confirmReplacingProject() else { return }
            loadLegacy(from: url)
        case "dcpdig":
            // A key digest is not a document — it unlocks the one already open.
            // Opening it with no project would be a window showing a list of
            // AES keys, which is both useless and the last thing to leave lying
            // on a screen.
            guard store != nil else {
                warn(String(localized: "Open the encrypted DCP first, then this key file will unlock it."), duration: 8)
                return
            }
            applyContentKeyFile(at: url)
        default:
            // A DCP is a directory, not an extension — decide by asking the
            // filesystem rather than by guessing from the name.
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
               isDirectory.boolValue {
                guard confirmReplacingProject() else { return }
                importDCP(at: url)
            } else {
                warn(String(localized: "AlphaDCP can't open \(url.lastPathComponent)."))
            }
        }
    }

    // MARK: Unsaved changes, recents, landing

    /// Asked before anything replaces the open project, and before quitting:
    /// Save, Don't Save or Cancel. True means go ahead. AlphaDCP had no such
    /// question anywhere — "— Edited" in the title bar was the only warning
    /// that opening another project, or quitting, threw the edits away.
    func confirmReplacingProject() -> Bool {
        // A title still being typed is an unsaved change too.
        commitPendingEdits()
        guard isDirty, let project else { return true }
        let name = project.title.isEmpty ? String(localized: "Untitled") : project.title
        let alert = NSAlert()
        alert.messageText = String(localized: "Save the changes to “\(name)”?")
        alert.informativeText = String(localized: "If you don't save, your changes are lost.")
        alert.addButton(withTitle: String(localized: "Save"))
        alert.addButton(withTitle: String(localized: "Don't Save"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            save()
            // Save As cancelled, or the write failed: stay where we are.
            return !isDirty
        case .alertSecondButtonReturn:
            return true
        default:
            return false
        }
    }

    /// At launch, like an editing app: an untitled project to land in, with
    /// New Project's defaults and nothing to save until something changes.
    func startUntitledIfNeeded() {
        guard store == nil else { return }
        createProject(title: "", profile: .smpteBv21, fps: 24)
    }

    /// Open a project from the recent list or Find Project.
    func openRecent(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            let name = url.lastPathComponent
            warn(String(localized: "“\(name)” is no longer where it was saved."), duration: 8)
            return
        }
        guard confirmReplacingProject() else { return }
        load(from: url)
    }

    /// ⌘⌥⇧K: the newest recent project that still exists and is not open.
    func reopenLastProject() {
        guard let entry = RecentProjects.shared.mostRecent(excluding: fileURL) else {
            show(String(localized: "There is no recent project to reopen."))
            return
        }
        openRecent(entry.url)
    }

    // MARK: Saving

    func save() {
        commitPendingEdits()
        guard let url = fileURL else { return saveAs() }
        write(to: url)
    }

    func saveAs() {
        commitPendingEdits()
        guard let project else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.alphaDCPProject]
        panel.nameFieldStringValue =
            (project.title.isEmpty ? "Untitled" : project.title) + "." + DCPProjectArchive.fileExtension
        guard panel.runModal() == .OK, let url = panel.url else { return }
        write(to: url)
    }

    private func write(to url: URL) {
        guard let store else { return }
        do {
            var embedded: [UUID: Track] = [:]
            for source in store.project.subtitleSources {
                if case .embedded = source.origin, let track = store.track(for: source.id) {
                    embedded[source.id] = track
                }
            }
            let manifest = DCPProjectArchive.Manifest.saving(previous: store.fileManifest,
                                                             by: "AlphaDCP \(Self.appVersion)")
            try DCPProjectArchive.write(project: store.project, embeddedTracks: embedded, to: url,
                                        manifest: manifest, preserved: store.preservedFields)
            store.fileManifest = manifest
            fileURL = url
            RecentProjects.shared.note(url)
            markClean()
            show(String(localized: "Saved."))
        } catch {
            warn(error.localizedDescription)
        }
    }

    /// This build's marketing version, for the project manifest and the name of
    /// the copy an upgrade keeps.
    /// Nonisolated: it only reads the bundle, and views use it as a default value.
    nonisolated static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    }

    /// The project in memory is what is on disk (saved, opened, or a package
    /// just read): nothing to save, and the reference for what is edited.
    func markClean() {
        isDirty = false
        cleanBaseline = store?.project
    }

    /// Call after any mutation so the title bar and Save state stay honest.
    func markDirty() {
        isDirty = true
        objectWillChange.send()
        // The panels bind to `document`, not to this model, and the store is
        // deliberately not an ObservableObject — so a project change made here
        // reached the Bin (which observes this model) and nothing else. That
        // is why an asset imported into the pool could be dragged from the
        // Assets list onto a reel but never appeared in the reel editor's
        // "Assign… ▸ From Assets" menu: the menu had been built from the pool
        // as it was, and nothing told it to look again.
        //
        // Here rather than at each of the 30-odd call sites: every project
        // mutation already comes through markDirty, and playback ticks do not.
        document?.objectWillChange.send()
        // The card draws from a snapshot rather than from the store, so an edit
        // that never reaches here would show on screen and not on the monitor —
        // and a monitor that disagrees with the app is worse than no monitor.
        // Cheap when nothing is streaming: the context is just replaced.
        refreshDeckLinkSubtitles()
    }
}
