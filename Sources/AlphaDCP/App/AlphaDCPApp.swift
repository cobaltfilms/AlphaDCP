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
import AlphaSubVideoExport

// MARK: - AlphaDCP
//
// The DCP mastering app. Deliberately a thin shell: everything it can do to a
// project goes through `DCPProjectStore` in AlphaDCPKit, which is headless and
// tested. Nothing that decides anything should live in this file — that is the
// mistake AlphaSub made, and the reason its view-model logic has no test
// coverage at all.
//
// A single `Window` rather than a `WindowGroup`, matching AlphaSub: SwiftUI's
// WindowGroup opens a second identical window per opened document, which is
// wrong for a one-project-at-a-time tool.

@main
struct AlphaDCPApp: App {

    @StateObject private var model = AlphaDCPModel()
    /// AlphaDCP shipped 1.0.0b1 with no way to update itself, which for a beta
    /// is close to having no beta: every fix would have meant mailing testers a
    /// new download link and hoping. The update stack was never AlphaSUB-
    /// specific — it already picks its feed from the bundle identifier — it was
    /// only ever trapped inside AlphaSUB's executable target.
    @StateObject private var updater = UpdateManager()
    /// Mirrors the same key `PlayerArea` reads, so the menu and the panel are
    /// two views of one preference rather than two states that can disagree.
    @AppStorage(PanelVisibilityKey.audioMeters) private var showAudioMeters = false
    @AppStorage(PanelVisibilityKey.audioMetersPlacement) private var audioMetersPlacement: AudioMeterPlacement = .default
    @AppStorage("alphadcp.timeline.soundExpanded") private var soundExpanded = false
    @AppStorage(PanelVisibilityKey.videoScopes) private var showVideoScopes = false
    /// The safe areas belong to ViewerGuideSettings, which both apps share.
    /// Bound to the OBJECT rather than to its UserDefaults keys: @AppStorage
    /// would write the same keys without the shared object ever learning, so
    /// the menu tick and the picture would disagree until the next launch.
    @ObservedObject private var viewerGuides = ViewerGuideSettings.shared
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var recents = RecentProjects.shared
    @AppStorage(HomeView.showAtLaunchKey) private var showHomeAtLaunch = true

    /// Scene id for the export window. A constant because it is named in two
    /// places and a typo would silently open nothing.
    static let videoExportWindowID = "dcpVideoExport"
    /// Scene id for Key Management (KDMs, DKDMs, the cinema address book).
    static let kdmWindowID = "dcpKDM"
    /// Scene id for the Quality Control window.
    static let qcWindowID = "dcpQC"
    static let audioRoutingWindowID = "dcpAudioRouting"

    private func openVideoExport() {
        // The export reads the project: a title still being typed goes in first.
        model.commitPendingEdits()
        openWindow(id: Self.videoExportWindowID)
    }
    private func openKeyManagement() { openWindow(id: Self.kdmWindowID) }
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    init() {
        // First: a DNxHR master or an XDCAM MXF read before this is refused.
        ProVideoFormats.register()
        // Findings that say how to fix a subtitle name THIS app's commands.
        DCPTimecodeValidator.host = .alphaDCP
        // Both are process-wide side effects AlphaSub performs at launch, and
        // AlphaDCP needs them for exactly the same reasons:
        //
        //   * without `registerAllFormats()` the FormatRegistry is EMPTY, so
        //     importing a subtitle file finds no importer and fails with a
        //     "format not recognised" that has nothing to do with the file.
        //   * without `LanguageBaliseWiring.install()` the closures behind
        //     `Track.dcpLanguageBalise(for:)` are unset, so every CPL we write
        //     gets a fallback <Language> instead of the real DCNC balise.
        //
        // Neither failure is loud, which is precisely why they belong here
        // rather than being discovered from a wrong package.
        registerAllFormats()
        // The render-side formats (PNG sequence) register separately because
        // they need the Core Text compositor. AlphaDCP used to skip this call,
        // so its registry was quietly missing them.
        registerRenderFormats()
        LanguageBaliseWiring.install()
    }

    var body: some Scene {
        Window("AlphaDCP", id: "main") {
            AlphaDCPContentView(model: model)
                .frame(minWidth: 900, minHeight: 560)
                .onAppear {
                    delegate.model = model
                    // Land in the app, as an editing app does: an untitled
                    // project, which a file opened from the Finder simply
                    // replaces (it has nothing to save).
                    model.startUntitledIfNeeded()
                }
                .task {
                    // Home over it — unless it is turned off, or the app was
                    // launched to open a file, which Home would only cover.
                    // The pause lets a launch-time open request arrive first.
                    try? await Task.sleep(for: .milliseconds(450))
                    if showHomeAtLaunch, !delegate.receivedOpenRequest, model.fileURL == nil {
                        openWindow(id: HomeView.windowID)
                    }
                }
                .sheet(isPresented: $model.showingBugReport) {
                    BugReportSheet()
                }
                .sheet(isPresented: $model.showingFeedback) {
                    FeedbackSheet()
                }
                .sheet(isPresented: $model.showingClairMetaInstall) {
                    ClairMetaInstallSheet()
                }
                .sheet(isPresented: $model.showingContentKeyStore) {
                    ContentKeyStoreSheet()
                }
                .sheet(isPresented: $updater.showingSheet) {
                    UpdateSheet(updater: updater)
                }
                .sheet(isPresented: $updater.showingBetaRevertSheet) {
                    BetaRevertSheet(updater: updater)
                }
                .onAppear {
                    // Installing an update ends the app without passing by
                    // Quit: it asks what Quit asks (an export still running,
                    // unsaved changes) and leaves as Quit does.
                    updater.mayQuitToInstall = { AppDelegate.shared?.confirmQuit() ?? true }
                    updater.willQuitToInstall = {
                        AppDelegate.shared?.applicationWillTerminate(
                            Notification(name: NSApplication.willTerminateNotification))
                    }
                    updater.checkOnLaunch()
                    if CrashDetector.shouldOfferBetaRevert {
                        updater.showingBetaRevertSheet = true
                    }
                }
        }
        .defaultSize(MainWindowSize.initial)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { updater.check(userInitiated: true) }
            }
            CommandGroup(replacing: .newItem) {
                Button("New Project") { model.newProject() }
                    .keyboardShortcut("n")
                Button("Open…") { model.openProject() }
                    .keyboardShortcut("o")
                Menu("Open Recent") {
                    ForEach(recents.entries) { entry in
                        Button(entry.title) { model.openRecent(entry.url) }
                            .disabled(!entry.exists)
                    }
                    if !recents.entries.isEmpty {
                        Divider()
                        Button("Clear Menu") { recents.clear() }
                    }
                }
                .disabled(recents.entries.isEmpty)
                Button("Find Project…") { ProjectSearchPanel.shared.show(model: model) }
                    .keyboardShortcut("k", modifiers: [.command, .shift])
                Button("Reopen Last Project") { model.reopenLastProject() }
                    .keyboardShortcut("k", modifiers: [.command, .shift, .option])
                Divider()
                Button("Import DCP…") { model.importDCPPackage() }
                    .keyboardShortcut("i")
                Button("Import AlphaSUB Project…") { model.importLegacyProject() }
                Button("Import KDM…") { model.importKDM() }
                // Beside Import KDM because they answer the same question from
                // the two ends: a KDM carries keys to a cinema, a key file is
                // the copy the mastering house kept. Enabled only when the
                // project actually has something locked — an always-live
                // "unlock" on a clear package invites the reading that
                // something is wrong with it.
                Button("Import Content Keys…") { model.importContentKeys() }
                    .disabled(!model.hasLockedComposition)
                // Explicitly named for the tool it is for. The digest written
                // beside a package stays in AlphaDCP's own documented format;
                // this hands a colleague one easyDCP will open, and the
                // operator asking is what produces it.
                Button("Export Content Keys for easyDCP…") { model.exportContentKeysForEasyDCP() }
                    .disabled(!model.hasContentKeysToExport)
                // Always available, project or no project: it describes this
                // MAC, not this document, and the question it answers ("why
                // does that package still open?") is usually asked with the
                // wrong project in front of you.
                Button("Content Key Store…") { model.showingContentKeyStore = true }
                Button("Key Management…") { openKeyManagement() }
                    .keyboardShortcut("k", modifiers: [.command, .option])
                Divider()
                Button("Import Subtitles…") { model.importSubtitleFiles() }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
                    .disabled(!model.isLoaded)
                Button("Import Video…") { model.importVideoAssets() }
                    .disabled(!model.isLoaded)
                Button("Import Audio…") { model.importAudioAssets() }
                    .disabled(!model.isLoaded)
                // Import takes essence somebody else encoded; this makes it.
                // Separate items because they are different jobs, and putting
                // a two-hour transcode behind the same word as a file copy
                // would be a surprise nobody wants twice.
                Button("Create Picture from Video…") { model.createPictureFromVideo() }
                    .disabled(!model.isLoaded)
                Divider()
                // The whole package in one AlphaSUB document, with every save
                // coming back. The alternatives were a window per reel or
                // opening the DCP in AlphaSUB and losing the way home.
                Button("Edit All Subtitles in AlphaSUB…") { model.editAllSubtitlesInAlphaSub() }
                    .disabled(!model.hasSubtitlesToEditInAlphaSub || !model.alphaSubIsInstalled)
            }
            CommandGroup(replacing: .undoRedo) {
                Button("Undo") { model.undo() }
                    .keyboardShortcut("z")
                    .disabled(!model.canUndo)
                Button("Redo") { model.redo() }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .disabled(!model.canRedo)
            }
            // The View menu. `.toolbar` is the standard anchor for view
            // toggles; note this must be a Commands builder, not a View — a
            // custom View placed in `.commands` renders no menu at all and
            // fails silently.
            CommandGroup(after: .toolbar) {
                Toggle("Show Audio Meters", isOn: $showAudioMeters)
                    .keyboardShortcut("m", modifiers: [.command, .option])
                // Where they sit (#24): the same key the meters' own menu
                // writes, remembered per Mac.
                Picker("Audio Meters Position", selection: $audioMetersPlacement) {
                    Text("Beside the Viewer").tag(AudioMeterPlacement.viewer)
                    Text("Bottom of the Inspector").tag(AudioMeterPlacement.inspector)
                }
                // Same defaults key the timeline canvas reads, so this and the
                // lane header's disclosure are two ways of writing one thing
                // rather than two states that can disagree.
                Toggle("Expand Sound Channels", isOn: $soundExpanded)
                    .keyboardShortcut("e", modifiers: [.command, .option])
                Divider()
                Toggle("Show Video Scopes", isOn: $showVideoScopes)
                    .keyboardShortcut("v", modifiers: [.command, .option])
                Toggle("Action Safe", isOn: $viewerGuides.showsActionSafe)
                Toggle("Title Safe", isOn: $viewerGuides.showsTitleSafe)
                Divider()
                // The panes' folds, sizes and tabs, the findings drawer, the
                // meters and scopes and the torn-off panels, back to how a
                // fresh install opens (GitHub issue cobaltfilms/AlphaDCP#26).
                Button("Reset Layout") { WindowLayoutStore.shared.reset() }
            }
            // The naming helper opens from the name it fills: the button
            // beside a CPL's title and beside the package's name (#8, cobaltfilms/AlphaSub#16).
            // The menu item stays, for the keyboard: it names the field the
            // cursor is in, else the selected CPL.
            CommandGroup(after: .windowList) {
                Button("Home") { openWindow(id: HomeView.windowID) }
                Button("Quality Control") { openWindow(id: Self.qcWindowID) }
                Button("Audio Routing") { openWindow(id: Self.audioRoutingWindowID) }
                Button("Naming Helper…") { model.openNamingHelperForCommand() }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    // Not under another sheet (Export…): it could not appear.
                    .disabled(!model.canOpenNamingHelper)
            }
            CommandGroup(after: .pasteboard) {
                // Same action as right-clicking the CPL tab in the reel
                // editor — menu-bar discoverability for a tab-strip button
                // nobody finds.
                Button("Duplicate CPL") { model.duplicateSelectedComposition() }
                    .keyboardShortcut("d")
                    .disabled(model.selectedComposition == nil)
            }
            // Export lives INSIDE the replacing group. Declaring it as
            // `CommandGroup(after: .saveItem)` alongside a
            // `CommandGroup(replacing: .saveItem)` silently loses it — the
            // replacement wipes the group the "after" was anchored to, so the
            // menu item never renders at all.
            CommandGroup(replacing: .saveItem) {
                Button("Save") { model.save() }
                    .keyboardShortcut("s")
                    .disabled(!model.isLoaded)
                Button("Save As…") { model.saveAs() }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                    .disabled(!model.isLoaded)
                Divider()
                Button("Export DCP…") { model.requestExport() }
                    .keyboardShortcut("e")
                    .disabled(!model.canExport)
                // Decided before the export window, next to the command it
                // changes; the same project setting the export window's
                // "Encrypt (AES-128)" shows (GitHub issue cobaltfilms/AlphaDCP#9).
                EncryptAtExportMenuItem(model: model)
                // Corrections that touch nothing but XML go back into the
                // package they came from, keeping its identity, instead of
                // copying the essence to produce a different package that then
                // has to be re-delivered. Disabled — with the reason in the
                // tooltip — whenever that description would stop being true.
                Button("Update DCP…") { model.updatePackage() }
                    .disabled(!model.canUpdatePackage)
                    .help(model.canUpdatePackage
                          ? String(localized: "Write this project's metadata and markers back into the DCP it was opened from. The essence is not touched and the package keeps its identity.")
                          : model.packageUpdateEligibility.blockers.first
                            ?? String(localized: "Open a DCP to update it in place."))
                Divider()
                // A reference deliverable — a ProRes master or an MP4 for
                // someone who cannot run a DCP. Shift-E because plain E is
                // Export DCP, which is what this application is for.
                Button("Export Video…") {
                    openVideoExport()
                }
                    .keyboardShortcut("e", modifiers: [.shift, .command])
                    .disabled(!model.canExportVideo)
                Divider()
                // QC is why most operators open this app, and it needs
                // ClairMeta — which cannot be installed with a plain
                // `pip3 install` on a current Mac. Put it where the operator
                // already is rather than in a support article.
                Button("Install ClairMeta…") { model.showingClairMetaInstall = true }
            }
            VideoOutputCommands(model: model)
            CommandGroup(replacing: .help) {
                Button("AlphaDCP User Guide") { DCPUserGuideWindowController.shared.show() }
                Button("Release Notes\u{2026}") { ReleaseNotesWindowController.shared.show(updater: updater) }
                Divider()
                // A beta with no way to report what broke wastes the tester's
                // goodwill and the report.
                Button("Report a Bug…") { model.showingBugReport = true }
                Button("Send Feedback…") { model.showingFeedback = true }
            }
        }

        // The video-export window. A separate scene rather than a sheet so an
        // export can be set up and queued while the operator keeps working on
        // the package — encoding a feature takes long enough that blocking the
        // main window for it would be its own bug.
        Window("Export Video", id: Self.videoExportWindowID) {
            DCPVideoExportHost(model: model)
        }
        .windowResizability(.contentMinSize)

        // Its own page, not a sheet. Issuing keys for a cinema is a batch job
        // against a folder of certificates — it needs room for the list, the
        // validity window and a log of what was written, and it is done
        // alongside the package rather than on top of it. The address book,
        // the DKDMs and the history are tabs of the same window.
        Window("Key Management", id: Self.kdmWindowID) {
            KeyManagementWindow(model: model)
        }
        .windowResizability(.contentMinSize)

        // Quality Control on its own: check any DCP — a delivery that came in,
        // last week's package — without opening it as a project, and watch it
        // run while the main window goes on with something else. The same run
        // shows in the main window's QC section.
        // Which package channel is heard on which output, for the Mac and for
        // SDI — a matrix of up to sixteen by sixteen, which needs a window of
        // its own beside the player rather than a Settings pane.
        Window("Audio Routing", id: Self.audioRoutingWindowID) {
            AudioRoutingWindow(model: model, deckLink: model.deckLink)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 820, height: 640)

        Window("Quality Control", id: Self.qcWindowID) {
            QCWindowView(session: .shared, model: model)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 640, height: 460)

        // ⌘, — a Settings scene rather than a window we open ourselves, so
        // macOS wires the standard menu item and its shortcut. Declared after
        // the main Window: the first scene is the one the app opens at launch.
        // The Home window: the ways in and the recent projects, floating over
        // the app at launch (unless turned off) and in the Window menu.
        Window("Home", id: HomeView.windowID) {
            HomeView(model: model)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Settings {
            AlphaDCPPreferencesView(model: model, updater: updater)
        }
    }
}

// MARK: - Opening documents
//
// Declaring CFBundleDocumentTypes only tells LaunchServices we *can* open a
// file; something still has to act on it. A single `Window` scene has no
// document plumbing of its own, so double-clicking a .alphadcp (or `open -a`)
// would launch the app and then sit there on the welcome screen — which is
// exactly what happened the first time this was tested against a real file.

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Set by the window once the model exists. Files that arrive before then
    /// are queued rather than dropped — LaunchServices can deliver an open
    /// request before SwiftUI has built the scene.
    var model: AlphaDCPModel? {
        didSet {
            guard let model, !pending.isEmpty else { return }
            let queued = pending
            pending = []
            Task { @MainActor in queued.forEach(model.open) }
        }
    }

    private var pending: [URL] = []

    /// True once LaunchServices asked to open something, so Home does not
    /// cover a project the operator just double-clicked.
    private(set) var receivedOpenRequest = false

    /// The delegate, for what leaves the app by another road than Quit
    /// (Settings ▸ General ▸ Relaunch). `NSApp.delegate` is SwiftUI's own.
    @MainActor static private(set) weak var shared: AppDelegate?

    /// True once `confirmQuit` has been asked and answered "go" by something
    /// that then quits: the quit that follows does not ask again.
    private var quitConfirmed = false
    /// Relaunch is on its way out: a second press starts no second copy.
    private var relaunching = false

    /// Dark, light or the system's, as chosen in Settings ▸ General (the
    /// player and the timeline stay dark in every case). Before any window.
    func applicationWillFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            AppDelegate.shared = self
            InterfaceAppearance.stored.apply()
        }
        // Before anything (an open request included) reads the key-files
        // folder: a station that relied on the old backup-folder fallback
        // keeps it, as a stated choice (DCP-M2).
        DCPDigestLibrary.stateInheritedFolder()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let files = Self.openable(urls)
        guard !files.isEmpty else { return }
        receivedOpenRequest = true
        guard let model else { return pending.append(contentsOf: files) }
        Task { @MainActor in files.forEach(model.open) }
    }

    /// Only files are opened. The app registered an `alphadcp://` scheme it
    /// never used, and an `alphadcp:///Users/…/x.dcpdig` link in a web page
    /// or a mail reached `open` as that file's path (security review
    /// 2026-12-01, DCP-L7). The scheme is no longer registered; any other
    /// URL that still arrives is ignored here.
    static func openable(_ urls: [URL]) -> [URL] {
        urls.filter(\.isFileURL)
    }

    /// A quit that reaches here is a clean one. `CrashDetector` counts the
    /// launches that did not, and offers a beta tester the stable channel after
    /// two crashes in a row — which only works if someone records the good
    /// exits.
    /// Quitting asks about unsaved changes, like opening another project does —
    /// and, before that, about an export that is not finished: quitting stops
    /// it and nothing of it is kept (`ExportQuitQuestion`).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if quitConfirmed { return .terminateNow }
        return MainActor.assumeIsolated { confirmQuit() } ? .terminateNow : .terminateCancel
    }

    /// What quitting asks, in its order: a DCP export that is not finished,
    /// a video export that is not (Export Video has a queue of its own, and
    /// Quit asked nothing about it), then unsaved changes. True to go.
    @MainActor
    func confirmQuit() -> Bool {
        guard let model else { return VideoExportQuitQuestion.current()?.ask() ?? true }
        return (ExportQuitQuestion(jobs: model.jobs.jobs)?.ask() ?? true)
            && (VideoExportQuitQuestion.current()?.ask() ?? true)
            && model.confirmReplacingProject()
    }

    /// Settings ▸ General ▸ Relaunch: a fresh copy, then this one quits.
    @MainActor
    func relaunch() {
        guard !relaunching else { return }
        AppRelaunch(
            confirm: { self.confirmQuit() },
            endSheets: {
                for window in NSApp.windows {
                    if let sheet = window.attachedSheet { window.endSheet(sheet) }
                }
            },
            launchCopy: {
                let task = Process()
                task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                task.arguments = ["-n", Bundle.main.bundleURL.path]
                try? task.run()
            },
            quit: {
                self.relaunching = true
                self.quitConfirmed = true
                self.terminateOnceSheetsAreGone(tries: 40)
            }).run()
    }

    /// AppKit drops `terminate:` while any window has a sheet, without a
    /// word to the delegate (measured 2026-12-30: the menu item stays
    /// enabled and `applicationShouldTerminate` is never called). A sheet
    /// that has been ended takes a moment to go.
    @MainActor
    private func terminateOnceSheetsAreGone(tries: Int) {
        if !NSApp.windows.contains(where: { $0.attachedSheet != nil }) {
            NSApp.terminate(nil)
            // Reached only if that quit did not happen: the next Quit asks
            // its questions again.
            quitConfirmed = false
            relaunching = false
        } else if tries > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                MainActor.assumeIsolated { self.terminateOnceSheetsAreGone(tries: tries - 1) }
            }
        } else {
            // A sheet that will not go. The questions were asked and the new
            // copy is starting: leave as a quit would, rather than stay as
            // the second copy.
            applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
            exit(0)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // A check still running would leave ClairMeta's process running on
        // after the app: cancelling sends it its termination now.
        MainActor.assumeIsolated {
            DCPQCSession.shared.cancelAll()
            // An export cut by this quit leaves no empty package folder.
            model?.jobs.discardEmptyFoldersOfTheRunningJob()
        }
        CrashDetector.recordCleanExit()
    }

    /// Pre-resolve the ClairMeta python off the main thread. Without this the
    /// resolution cache stays empty forever: `isAvailable` reads only the
    /// cache, so the QC section forever claimed "ClairMeta not found" — on a
    /// machine where it was installed — and QC-after-export never ran.
    func applicationDidFinishLaunching(_ notification: Notification) {
        DCPValidator.warmUp()
        // Where the previews go is known before the first play, resolved off
        // the main thread, and again whenever a disk comes or goes (#32).
        CacheLocationMonitor.shared.refresh()
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: nil) { _ in
                CacheLocationMonitor.shared.refresh()
            }
        }
        // Signer keys, content keys and decrypted media written 0755/0644 by
        // an older build are made owner-only (DCP-M2). Off the main thread:
        // DCPMedia can hold a feature's worth of files.
        DispatchQueue.global(qos: .utility).async {
            let changed = SecretFolders.repair()
            if changed > 0 {
                NSLog("AlphaDCP: made %ld key and media files owner-only", changed)
            }
        }
        // A station sharing its key library, or backing it up, catches up at
        // launch rather than when someone next opens Key Management. One that
        // does neither does not load the library at all until it is needed.
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: KeyLibrarySyncController.Keys.syncEnabled)
            || defaults.string(forKey: KeyLibrarySyncController.Keys.backupFolderPath) != nil {
            Task { @MainActor in
                KeyLibrarySyncController.shared.start()
                await KeyLibrarySyncController.shared.backUpIfDue()
            }
        }
        // Scratch a crashed or force-quit export left behind: hundreds of GB
        // for a feature. Nothing can be exporting yet — unless a second copy
        // of the app is, so then it is left for a launch on its own.
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        let copies = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).count
        if copies <= 1 {
            // The default preview folder and the temp folder at once; a
            // chosen location only once it has answered, on its own, so a
            // share that hangs holds up nothing else (#32).
            let defaultCache = DCPSourcePreview.defaultCache
            DispatchQueue.global(qos: .utility).async {
                let freed = ExportScratch.sweepOrphans(previewCaches: [defaultCache])
                if freed > 0 {
                    NSLog("AlphaDCP: removed %lld bytes of scratch left by an interrupted export", freed)
                }
                let cached = ExportScratch.sweepCaches(previewCaches: [defaultCache])
                if cached > 0 {
                    NSLog("AlphaDCP: removed %lld bytes of old previews and extracted sound", cached)
                }
            }
            CacheLocationMonitor.shared.refresh { resolved in
                guard !resolved.isFallback,
                      resolved.previewCache.standardizedFileURL != defaultCache.standardizedFileURL else { return }
                DispatchQueue.global(qos: .utility).async {
                    ExportScratch.sweepChosenLocation(resolved.previewCache)
                }
            }
        }
    }
}

// MARK: - App model
//
// Owns the store and the file-level operations. The `@Published` surface exists
// only so SwiftUI redraws; the decisions all belong to `DCPProjectStore`.

@MainActor
final class AlphaDCPModel: ObservableObject {

    /// Fires whenever the project's store is replaced.
    ///
    /// Detached panels resolve their store lazily and rebuild on this, so a
    /// torn-off inspector cannot keep showing — or editing — a document the
    /// app no longer has open.
    var storeChanged: AnyPublisher<Void, Never> {
        // dropFirst: @Published fires on subscribe with the current value, and
        // rebuilding a panel the instant it is created is wasted work.
        $store.dropFirst().map { _ in () }.eraseToAnyPublisher()
    }

    // `internal(set)`, not `private(set)`: the import/open paths that assign a
    // new project live in AlphaDCPModel+Import.swift, and `private` is
    // file-scoped in Swift.
    @Published internal(set) var store: DCPProjectStore? {
        didSet {
            // The adapter is rebuilt with the store rather than on demand, so
            // the ported panels observe one stable instance for as long as the
            // project is open.
            document = store.map { AlphaDCPDocument(store: $0, model: self) }
            // Whatever was playing belonged to the previous project.
            stopDCPPlayback()
            contentKeys = [:]
            contentKeysSource = nil
            // …and this project's keys are found again from scratch. They are
            // never written into the .alphadcp (a project file is something you
            // hand to a colleague; an AES content key is the one thing that must
            // not travel with it), so a reopened project starts locked. The
            // exporter leaves the .keys.json beside the package, so looking
            // there — and then in the keystore — unlocks the ordinary case
            // without asking anyone anything.
            //
            // Here rather than in each open path because this is where the keys
            // are cleared, and a resolve that lives anywhere else is a resolve
            // some future third open path will forget to call.
            resolveContentKeys()
            // The previous project's links are not this one's, and this one
            // may have its own saved with it.
            handoffFiles = [:]
            linkedSubtitles = []
            handoffWatcher = nil
            restoreHandoffLinks()
            // Ticks made for the previous project's subtitles do not apply to
            // this one's.
            subtitleReformatDraft.reset()
            // The track the Subtitles tab was showing is dropped only when it
            // is not in the new project. Opening the project that is already
            // open again — Open Recent, to discard edits — hands the tab the
            // same sources and the same playhead, so nothing prompts it to
            // pick a track again: cleared here regardless, it showed "No
            // Cues" for a track that has them until something else was
            // clicked.
            if let inspected = inspectedSubtitleSourceID,
               store?.project.subtitleSource(inspected) == nil {
                inspectedSubtitleSourceID = nil
            }
        }
    }

    /// The `SubtitleDocumentViewModel`-shaped surface the panels ported from
    /// AlphaSub bind to. Retired once those panels are re-targeted at the
    /// store directly.
    @Published private(set) var document: AlphaDCPDocument?

    /// The authoring job queue. DCP writes run one at a time — two packages
    /// written into the same directory at once is a half-written ASSETMAP.
    let jobs = DCPJobQueue()
    /// The DCNC naming helper's state, owned here rather than by the
    /// authoring panel.
    ///
    /// It used to be a @StateObject inside that panel, which meant the helper
    /// only existed while the Export window was open — and naming a package
    /// is something you do while looking at the package, not while filling in
    /// an export form. One instance, so the toolbar button, the Window menu
    /// and the export panel are all editing the same name.
    let naming = ISDCFNameModel()
    /// The naming helper on screen, and the name it writes back to — see
    /// `AlphaDCPModel+PackageName`.
    @Published var namingRequest: NamingRequest?
    /// The naming presets the helper offers and Use reads (a test's own).
    var namingPresets = NamingPresetsModel.shared
    /// The name field the cursor is in (a CPL's title, the package's name),
    /// for the menu's Naming Helper… command. Not published: nothing is drawn
    /// from it.
    var focusedNamingTarget: NamingTarget?
    /// The title each copied CPL was copied from: while the copy is still
    /// "CPL n", the name proposed for it is that title in the copy's own
    /// subtitle language (`ExportNaming.proposedName`). Kept for the session
    /// only — the project file has no place for it — so a copy left unnamed
    /// across a reopen is proposed the helper's name, as a new CPL is.
    var copiedCPLTitles: [UUID: String] = [:]
    /// How Update DCP asks its two questions — alerts, unless a test answers.
    var packageUpdatePrompts = PackageUpdatePrompts.alerts
    /// OV or VF changes what an encrypted export covers, and the Bin and the
    /// outline badge it; they observe this model, not the naming helper.
    private var packageTypeObserver: AnyCancellable?

    init() {
        packageTypeObserver = naming.$packageType
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    /// What is ticked in the Reformat tab. Owned here for the same reason as
    /// `naming`: the inspector builds only the tab that is showing and a
    /// torn-off tab is a new tree, so as view state the ticks were lost on
    /// every tab switch. See `SubtitleReformatDraft`.
    let subtitleReformatDraft = SubtitleReformatDraft()

    /// SDI/HDMI output. Reports no devices and stays quiet when the Desktop
    /// Video SDK isn't vendored, so it never blocks launch.
    let deckLink = DeckLinkOutputController()
    /// Bumped on every push of burned-in subtitles to the card; half the
    /// overlay cache key on the compose queue (see DeckLinkSubtitleFeed).
    var deckLinkSubtitleRevision = 0

    /// How many frames playback may decode at once. 0 (or absent) is
    /// automatic; see `DCPDecodePolicy` for why playback and export differ.
    static let decodeThreadsKey = "alphadcp.playbackDecodeThreads"
    var decodeThreads: Int {
        get { UserDefaults.standard.integer(forKey: Self.decodeThreadsKey) }
        set {
            objectWillChange.send()
            UserDefaults.standard.set(newValue, forKey: Self.decodeThreadsKey)
        }
    }

    @Published var showingExport = false
    @Published var showingNewProject = false

    /// Files dropped on the welcome screen to become the assets of the project
    /// New Project is about to create. Emptied when it is created or cancelled.
    var pendingNewProjectAssets: [URL] = []

    /// Subtitle sources waiting for a look — see
    /// `AlphaDCPModel.formatSubtitles(_:justImported:)`.
    @Published var subtitleFormattingRequest: SubtitleFormattingRequest?

    /// Which CPL the window is showing, mirrored from the outline selection.
    ///
    /// Lives on the model rather than only in the view because detached and
    /// fullscreen player windows need it, and a closure capturing the view's
    /// `@State` would hold whatever was selected when the window opened.
    @Published var selectedCompositionID: UUID? {
        // Another CPL is another set of cues, and the card is showing the old
        // ones until it is told.
        didSet { if selectedCompositionID != oldValue { refreshDeckLinkSubtitles() } }
    }

    /// The selected CPL, or the first when nothing is selected yet.
    var selectedComposition: DCPComposition? {
        guard let project = store?.project else { return nil }
        return project.compositions.first { $0.uuid == selectedCompositionID }
            ?? project.compositions.first
    }

    /// Duplicates the selected composition — reels, media, subtitle slots and
    /// (via `copyMarkers`) the marker track — inserted right after it. The
    /// copy is a working convenience, not a deliverable: the authoring panel
    /// blocks the export while two CPLs share a name or identical content,
    /// so modifying the duplicate is mandatory, which is the point.
    func duplicateSelectedComposition() {
        guard let id = selectedComposition?.uuid else { return }
        duplicateComposition(id)
    }

    /// Duplicate one CPL by id — the same action from the CPL tab strip, the
    /// Compositions navigator's context menu and the menu bar, so all three
    /// produce exactly the same copy.
    func duplicateComposition(_ compositionID: UUID) {
        commitPendingEdits()
        guard let store,
              let source = store.project.compositions.first(where: { $0.uuid == compositionID })
        else { return }
        var copy = source
        copy.uuid = UUID()
        // Told apart at a glance: two rows with one name were two rows nobody
        // could tell apart, and the export refuses two CPLs sharing a name.
        copy.title = Self.duplicateTitle(of: source.title,
                                         among: store.project.compositions.map(\.title))
        noteCopy(copy, of: source)
        // Fresh reel Ids: a reel belongs to its CPL, and two CPLs sharing one
        // Reel Id is both a conformance smell and, in the app, two rows with
        // the same identity.
        for r in copy.reels.indices { copy.reels[r].uuid = UUID() }
        store.snapshotForUndo()
        var comps = store.project.compositions
        let at = (comps.firstIndex { $0.uuid == source.uuid } ?? comps.count - 1) + 1
        comps.insert(copy, at: at)
        store.replaceCompositions(comps)
        store.copyMarkers(from: source.uuid, to: copy.uuid)
        store.copyCPLMetadata(from: source.uuid, to: copy.uuid)
        requestCompositionSelection(copy.uuid)
        markDirty()
        warn(String(localized: "CPL duplicated — modify it before exporting: two CPLs cannot share a name or content."),
             duration: 6)
    }

    /// Ask the window to select a CPL.
    ///
    /// The outline's selection is `@State` on the view, so the view is what
    /// actually owns it — writing only the model's mirror would be overwritten
    /// by the next redraw. The view consumes this, sets its selection, and
    /// clears it. Unlike `compositionToOpen` this does NOT start playback: a
    /// CPL that was just created has nothing to play.
    func requestCompositionSelection(_ id: UUID) {
        selectedCompositionID = id
        compositionToSelect = id
    }

    /// A CPL the navigator should select, set by anything that creates or
    /// duplicates one. Cleared by the view once consumed.
    @Published var compositionToSelect: UUID?

    /// The row selected in the Assets bin — a pool asset or a subtitle source.
    ///
    /// On the model rather than inside the Bin, because the Inspect tab on the
    /// other side of the window reads it: "what am I about to drag" and "what
    /// am I inspecting" are the same question once there is somewhere to show
    /// the answer.
    @Published var selectedBinItemID: UUID?

    /// The timeline's and the Composition pane's hover and click on an
    /// essence, pointing into the Assets. Owned here, NOT republished: only
    /// the Bin observes it (see `AssetLink`).
    let assetLink = AssetLink()

    /// The track the Subtitles tab is showing.
    ///
    /// It was `@State` on the window. The Reformat tab falls back to it when
    /// the Assets selection is not a subtitle, and a Reformat tab torn off
    /// into its own window can only read what the model publishes — a value
    /// handed to it when it was detached would stay the track of that moment.
    @Published var inspectedSubtitleSourceID: UUID?
    /// A request to show a CPL, and where to land in it.
    ///
    /// `token` makes two identical requests distinct, so clicking the same cue
    /// twice still fires — an `.onChange` on the value alone would swallow it.
    struct CompositionOpenRequest: Equatable {
        let compositionID: UUID
        /// Composition-time seconds to land on once the transport is live.
        let seek: Double?
        let token = UUID()
    }

    /// A CPL the player should switch to, set by anything that knows which
    /// version the user is now looking at.
    ///
    /// A token rather than a direct call because the outline's selection is
    /// `@State` on the view, and the view is what actually owns it: writing
    /// only the model's copy would be overwritten by the next `onChange`. The
    /// view consumes this, sets its selection, opens the picture and clears
    /// it.
    @Published var compositionToOpen: CompositionOpenRequest?

    /// Where to put the playhead once the transport comes up, in composition
    /// seconds. Applied and cleared by `loadReferenceMedia`, because opening a
    /// CPL loads new audio and any seek issued before that lands on the old
    /// media and is thrown away.
    var pendingSeek: Double?

    /// Show this CPL: select it and open its picture and sound.
    ///
    /// There was no such function, which is why nothing did it. Importing a
    /// package left the player empty until someone pressed Play, and clicking
    /// a subtitle belonging to another version seeked inside whichever CPL
    /// happened to be loaded — a frame from the wrong version, silently.
    func openComposition(_ uuid: UUID, seekingTo seconds: Double? = nil) {
        guard store?.project.compositions.contains(where: { $0.uuid == uuid }) == true
        else { return }
        compositionToOpen = CompositionOpenRequest(compositionID: uuid, seek: seconds)
    }

    @Published var showingAudioImport = false
    /// The WAV that opened Import Audio from a reel's sound slot, the Bin or
    /// the timeline — the sheet names it and shows how it was routed. Nil when
    /// the sheet comes from the menu.
    @Published var pendingAudioSource: URL?
    /// The routing as it was before a dropped WAV pre-filled the sheet, so
    /// Cancel means "don't route this" instead of keeping the suggestion.
    var audioImportRestorePoint: AudioRoutingRestorePoint?
    /// The reel a dropped WAV was dropped on: after Import its sound asset goes
    /// there, and nowhere else. Nil from the menu or the Bin.
    @Published var pendingSoundTarget: ReelPlacementTarget?
    /// The sound source whose routing Import Audio is open on, when it was
    /// opened to EDIT one rather than to make a new one.
    @Published var editingSoundSourceID: UUID?
    @Published var showingVideoToDCP = false
    /// The file Create Picture from Video opens with, when Import Video… was
    /// handed a .mov/.mp4/.mkv. Set by `createPictureFromVideo(source:)` on
    /// every opening — nil from the menu — so a stale pick never comes back.
    @Published var pendingVideoToDCPURL: URL?
    /// The reel an Import Video… from a picture slot came from: the linked
    /// video (and its sound) go there and nowhere else.
    @Published var pendingPictureTarget: ReelPlacementTarget?
    /// A linked video whose settings the sheet is changing; nil for a new one.
    @Published var editingPictureSource: DCPPictureSource?

    /// One routing per project, not per import.
    ///
    /// RDD 52 §10.3.1 requires the channel layout to stay constant across the
    /// whole composition, and a single value is the only way to guarantee
    /// that — a per-import routing would let reel 3 disagree with reel 1, and
    /// nothing downstream would catch it.
    ///
    /// The value is document state (`DCPProject.audioRouting`), so it survives
    /// save → reopen and drives the CPL's MainSoundConfiguration at export.
    /// The sheet's binding writes straight through to the store; a transient
    /// default answers when no project is open or none has a routing yet, and
    /// is only persisted once the user actually edits or imports.
    var audioRouting: DCPAudioRouting {
        get { store?.project.audioRouting ?? DCPAudioRouting() }
        set {
            guard let store else { return }
            store.setAudioRouting(newValue)
            markDirty()
        }
    }

    /// Edit rate chosen at project creation, for compositions made from
    /// scratch. An imported package brings its own.
    /// `internal(set)` because `createProject` now lives in
    /// AlphaDCPModel+Persistence.swift, and `private(set)` is file-scoped.
    internal(set) var defaultEditRate = 24

    // `internal(set)` for the same reason as `store`: the import and open paths
    // that set these moved to AlphaDCPModel+Import.swift.
    @Published internal(set) var fileURL: URL?
    @Published internal(set) var isDirty = false
    /// The project as it was last saved or opened — what "not edited" means.
    /// Update DCP compares against it, because it saves only part of a
    /// project (see `DCPProject.hasChangesUpdateDCPDoesNotSave`).
    internal(set) var cleanBaseline: DCPProject?
    /// Transient status, shown as a banner at the bottom of the window and
    /// cleared on its own — the same treatment AlphaSub uses, rather than a
    /// pill wedged into the toolbar where it competes with the controls and
    /// stays until something else replaces it.
    @Published private(set) var message: String?
    /// What `message` is: news, or something that went wrong. Drawn as an
    /// information sign or a warning sign, never the same one for both.
    @Published private(set) var messageKind: StatusKind = .information
    private var messageClearTask: Task<Void, Never>?
    /// The last message posted to stay until clicked. A timed message shown
    /// over it gives the banner back to it when its time is up, so the
    /// failure of an export nobody watched survives the "Saved." that
    /// followed it.
    private(set) var heldMessage: (text: String, kind: StatusKind)?

    /// The two kinds of bottom-of-window message.
    ///
    /// Everything used to be drawn under a yellow warning sign, so "Saved."
    /// and "Added 1 asset to the bin" looked like problems (#17, #36).
    enum StatusKind: Equatable {
        /// Something happened as asked. Glanced at, then gone.
        case information
        /// Something failed or needs attention. Read, so it stays longer.
        case warning

        var symbolName: String {
            switch self {
            case .information: return "info.circle.fill"
            case .warning: return "exclamationmark.triangle.fill"
            }
        }

        /// How long it stays when the caller does not say.
        var defaultDuration: TimeInterval {
            switch self {
            case .information: return 4
            case .warning: return 8
            }
        }
    }
    /// Non-fatal notes from a migration, surfaced rather than swallowed.
    @Published var migrationWarnings: [String] = []

    var isLoaded: Bool { store != nil }

    /// Drafts typed but not yet in the project — see `PendingEdits`.
    let pendingEdits = PendingEdits()

    /// Write every pending draft. Called by everything that reads the project
    /// for the operator: save, export, Update Package, the naming helper,
    /// duplicate, play, undo, closing the project and quitting. A text field
    /// keeps focus through a toolbar click or a menu command, so waiting for
    /// it to end editing would save or export the previous title.
    func commitPendingEdits() {
        pendingEdits.commitAll()
    }


    var project: DCPProject? { store?.project }

    /// Remember what a copy still called "CPL n" was copied from, for the
    /// name proposed for it (`copiedCPLTitles`). The copy of a copy not
    /// named yet is still a copy of the first.
    func noteCopy(_ copy: DCPComposition, of source: DCPComposition) {
        guard DCPPackageName.isUnnamedCPLTitle(copy.title) else { return }
        copiedCPLTitles[copy.uuid] = copiedCPLTitles[source.uuid]
            ?? (ExportNameCheck.isISDCFShaped(source.title) ? source.title : nil)
    }

    /// "Film copy", then "Film copy 2"… — the first one no CPL already has.
    ///
    /// A name in ISDCF form is not copied with "copy" in it: the copy is
    /// another version, and "copy" in a DCNC name is a name no lab reads. It
    /// gets the next "CPL n" instead, which the title field shows as not
    /// named yet under the name proposed for it — what `main` named a new CPL
    /// by, its own language.
    static func duplicateTitle(of title: String, among existing: [String]) -> String {
        if ExportNameCheck.isISDCFShaped(title) {
            var number = existing.count + 1
            while existing.contains(DCPPackageName.unnamedCPLTitle(number)) { number += 1 }
            return DCPPackageName.unnamedCPLTitle(number)
        }
        let base = String(localized: "\(title) copy")
        guard existing.contains(base) else { return base }
        var number = 2
        while existing.contains("\(base) \(number)") { number += 1 }
        return "\(base) \(number)"
    }

    var windowTitle: String {
        guard let project else { return "AlphaDCP" }
        // A new project is created with the literal title "Untitled".
        let unnamed = project.title.isEmpty || project.title == "Untitled"
        let name = unnamed ? String(localized: "Untitled") : project.title
        return isDirty ? String(localized: "\(name) — Edited") : name
    }

    /// Show an informational message that clears itself.
    ///
    /// Errors linger longer than confirmations: "imported 3 CPLs" is glanced
    /// at, "reel 2's picture could not be opened" is read — that one goes
    /// through `warn`.
    func show(_ text: String, duration: TimeInterval = StatusKind.information.defaultDuration) {
        post(text, kind: .information, duration: duration)
    }

    /// Show a warning — a failure, or something that needs doing — under the
    /// warning sign. It clears itself too, later, or when clicked.
    func warn(_ text: String, duration: TimeInterval = StatusKind.warning.defaultDuration) {
        post(text, kind: .warning, duration: duration)
    }

    /// A warning that stays until clicked: the failure of something that runs
    /// while the operator may be elsewhere — an export, Update Package, an
    /// import, reading a DCP's sound. A timed one vanished before anyone came
    /// back to read it.
    func warnUntilDismissed(_ text: String) {
        post(text, kind: .warning, untilDismissed: true)
    }

    /// Information that stays until clicked: the outcome of a long job that
    /// nothing else on screen records.
    func showUntilDismissed(_ text: String) {
        post(text, kind: .information, untilDismissed: true)
    }

    /// Either kind, decided by the caller at run time.
    ///
    /// The one way a message reaches the banner. Setting `message` directly
    /// gave it no timer: it stayed until clicked. Timed is for the reaction to
    /// a gesture (a refused drop, an invalid edit); `untilDismissed` is for
    /// outcomes that can arrive while nobody is looking.
    func post(_ text: String, kind: StatusKind, duration: TimeInterval? = nil,
              untilDismissed: Bool = false) {
        messageClearTask?.cancel()
        messageClearTask = nil
        messageKind = kind
        message = text
        if untilDismissed {
            heldMessage = (text, kind)
            return
        }
        let duration = duration ?? kind.defaultDuration
        messageClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.timedMessageExpired()
        }
    }

    /// The banner was clicked, or what it said no longer applies (another
    /// project, a new export): nothing is shown, nothing is held.
    func dismissMessage() {
        messageClearTask?.cancel()
        messageClearTask = nil
        heldMessage = nil
        message = nil
    }

    private func timedMessageExpired() {
        messageClearTask = nil
        if let held = heldMessage {
            messageKind = held.kind
            message = held.text
        } else {
            message = nil
        }
    }

    // MARK: Sheets

    @Published var showingBugReport = false
    /// File ▸ Install ClairMeta — the QC dependency's installer sheet.
    @Published var showingClairMetaInstall = false
    @Published var showingFeedback = false

    func requestExport() {
        commitPendingEdits()
        showingExport = true
    }

    // MARK: Undo
    //
    // `DCPProjectStore` has had a full undo/redo stack since it was written,
    // and nothing ever called it — there was no menu item and no ⌘Z, so every
    // `snapshotForUndo()` in the app was pushing states onto a stack the user
    // could not reach. The logic was never broken; it was simply unconnected.

    var canUndo: Bool { store?.canUndo ?? false }
    var canRedo: Bool { store?.canRedo ?? false }

    func undo() {
        // A rename still being typed is the step ⌘Z undoes.
        commitPendingEdits()
        let before = selectedPlaybackMedia
        guard let store, store.undo() else { return }
        afterHistoryChange()
        followAfterHistoryChange(selectedMediaBefore: before)
    }

    func redo() {
        commitPendingEdits()
        let before = selectedPlaybackMedia
        guard let store, store.redo() else { return }
        afterHistoryChange()
        followAfterHistoryChange(selectedMediaBefore: before)
    }

    /// What the CPL in view plays, to tell whether an undo or a redo changed it.
    private var selectedPlaybackMedia: PlaybackMedia? {
        guard let id = selectedCompositionID,
              let composition = store?.project.compositions.first(where: { $0.uuid == id })
        else { return nil }
        return PlaybackMedia(composition)
    }

    /// An undo or a redo that changed what the CPL in view plays is handled
    /// as the reel edit it undoes: the CPL on screen is reloaded, or the
    /// player follows the CPL in view (`reloadCompositionPlaybackIfPlaying`).
    /// A change of selection reaches the window's own follow.
    private func followAfterHistoryChange(selectedMediaBefore before: PlaybackMedia?) {
        guard let id = selectedCompositionID, selectedPlaybackMedia != before else { return }
        reloadCompositionPlaybackIfPlaying(id)
    }

    /// Undo can restore a project whose reels — and therefore whose reel
    /// boundaries — differ from what is playing, so the transport is re-synced
    /// rather than left describing a composition that no longer exists.
    private func afterHistoryChange() {
        markDirty()
        objectWillChange.send()
        // Undo can restore a project with different reels — and, if the user
        // undid a frame-rate change, a different edit rate.
        syncPlaybackTimebase(boundaries: document?.dcpReelBoundaries ?? [],
                             editRate: store?.project.compositions.first?.editRate)
    }

    // MARK: Picture playback and media
    //
    // AlphaDCP owns the DCP picture pipeline — Grok JPEG2000 decode through the
    // Metal XYZ→709 converter — which is the capability AlphaSub gives up in
    // the split. These are the hooks the ported authoring panels call.
    //
    // Storage only: the transport itself lives in AlphaDCPModel+Playback.swift.
    // These are `internal(set)` rather than `private(set)` because `private` is
    // file-scoped in Swift and the code that writes them is in that file.

    /// The live picture layer, when a DCP is being played.
    @Published internal(set) var dcpPicture: DCPPlayer? {
        didSet {
            // The overlay follows the picture engine's reported frame while the
            // transport is parked. With no engine there is nothing reporting,
            // so the last frame it announced would pin the overlay to a time
            // the playhead has long left.
            if dcpPicture == nil { playbackEngine.clearPresentedPicture() }
        }
    }

    /// Keeps the picture on screen in step with the monitoring colour
    /// preferences. Held for as long as a player is alive and replaced with it.
    var colorObserver: AnyCancellable?

    // MARK: Audio routing (see AlphaDCPModel+AudioRouting)

    /// Re-applies the routing when it, the output device or the trim change.
    var audioRoutingObserver: AnyCancellable?
    /// How many channels the playing composition's sound has.
    var playingPackageChannels: Int?
    /// How many of them were decoded into the WAV being played.
    var decodedSourceChannels: Int?
    /// Re-reads the playing composition's sound with more channels, for a
    /// routing that now asks to hear one that was not decoded.
    var reextractAudio: ((Int) -> Void)?
    /// The sample rate of the file being played, read once per file.
    var referenceSampleRate: (url: URL, rate: Double)?
    /// The re-read under way, if any: see `SoundReRead`.
    var soundReRead: SoundReRead?
    /// A re-read for a wider routing is under way.
    var isReloadingAudio = false {
        // Shown on Read All Channels, which cannot be pressed again meanwhile.
        didSet { monitorSolo.setReadingChannels(isReloadingAudio) }
    }
    /// The routed output could not be opened, said once per cause.
    var audioRoutingError: String?
    /// The channels soloed while listening (#27). A monitoring state handed
    /// to the outputs with their routing, never stored: see `MonitorSolo`.
    /// Not republished — the meters observe it, nothing else needs to.
    let monitorSolo = MonitorSolo()
    /// The audio meters, source and output. Owned here, not by a view, so
    /// that the player, the inspector and a torn-off window all show the one
    /// bank wherever the operator puts it; held unobserved for the reason
    /// `AudioMeterBridge` gives — it publishes at 30 Hz.
    let audioMeters = AudioMeterBridge()

    /// Audio or proxy media backing the transport.
    @Published internal(set) var referenceMediaURL: URL?

    /// Set while the transport is a composition's silent one (no sound of
    /// its own: `loadSilentTransport`), and why — the player says so.
    @Published internal(set) var silentTransport: SilentTransportReason?
    /// Where the silent transport's one small file is kept: the temporary
    /// directory, unless a test gives its own.
    var silentTransportDirectory: URL?

    /// The transport. The picture host runs in FOLLOWER mode against this, so
    /// the engine — playing the DCP's extracted WAV — stays the single clock
    /// and scrubbing, JKL and subtitle sync all come for free.
    ///
    /// **Observe this object directly — not through the model.** A view that
    /// reads `model.playbackEngine.currentTime` while observing only `model`
    /// renders once and then freezes: the engine is a reference type, so the
    /// model's `objectWillChange` never fires when the engine's own published
    /// state changes. The tell is a timecode that moves while everything
    /// around it is stuck; it has caused three "feature broken" reports
    /// (subtitles, markers, inspector).
    ///
    /// The fix is `@ObservedObject var engine: PlaybackEngine`, assigned from
    /// `model.playbackEngine` in the view's `init` — see `PlayerArea` and
    /// `AlphaDCPContentView`. Republishing the engine up into the model would
    /// make this work by accident, but the engine publishes at frame rate, so
    /// it would invalidate every view bound to the model 24–60 times a second.
    /// That trade is deliberately refused.
    let playbackEngine = PlaybackEngine()

    /// Credits detection for the Markers tab. Owned here so a run survives the
    /// tab being torn off or closed; not republished, for the same reason as
    /// the engine — it reports progress every percent.
    let creditsDetection = CreditsDetectionStore()

    /// Content keys for the DCP currently open, held in memory only.
    ///
    /// Deliberately not part of `DCPProject`: the project is written to disk,
    /// and a `.alphadcp` file containing the keys to an encrypted feature is a
    /// distribution accident waiting to happen. `DCPPackageReader` keeps them
    /// out of `DCPComposition` for the same reason, so they are re-read from
    /// the KDM store each time a package is opened.
    ///
    /// The setter is internal (not private) only so tests can stage a non-empty
    /// map and verify that switching projects clears it.
    internal(set) var contentKeys: [UUID: Data] = [:]
    /// The same keys as 32-hex-digit strings, keyed by CPL KeyId — the form the
    /// MXF writer takes for decrypting an encrypted source on rewrap. Derived,
    /// never stored: there is exactly one copy of these bytes.
    var contentKeysHex: [UUID: String] {
        contentKeys.mapValues { $0.map { String(format: "%02x", $0) }.joined() }
    }

    /// Where the loaded content keys came from. Published so the lock badge can
    /// say so — an operator who moves the key file away and finds the package
    /// still opens is owed the reason.
    @Published internal(set) var contentKeysSource: ContentKeySource?
    /// The content-key store window.
    @Published var showingContentKeyStore = false

    /// True while the picture pipeline is being brought up, so the UI can say
    /// "opening…" instead of showing a black rectangle.
    @Published internal(set) var isOpeningPicture = false

    /// True from "Play this CPL" until the composition's sound is in the
    /// transport, or has failed: play, the shuttle, stepping and seeking do
    /// nothing meanwhile, and nothing pressed is kept for later. The transport
    /// still holds the previous media (or none), and AVPlayer keeps its rate
    /// across a change of item, so a Play pressed now would play the previous
    /// composition's sound under this picture and then start the new sound by
    /// itself (GitHub issue cobaltfilms/AlphaDCP#3).
    ///
    /// Not published: a cached sound is in within a few milliseconds, and the
    /// views must not grey the transport for that. `isWaitingForSound` is what
    /// they show.
    internal(set) var isSoundPending = false
    /// True while the sound has to be extracted (or a linked sound's preview
    /// written) rather than read from the cache: the wait the viewer says it is
    /// waiting for, and the views grey the transport for.
    @Published internal(set) var isWaitingForSound = false
    /// A reload of the composition that was playing: play again once the new
    /// sound is in, unless the operator pauses or stops meanwhile.
    internal(set) var resumesWhenSoundIsIn = false
    /// What the picture now on screen follows: see PictureClockGate.
    internal(set) var pictureClockGate: PictureClockGate?

    /// The composition the player was last told to load. Kept so a reel edit
    /// can reload exactly the CPL on screen — and only that one.
    var playingCompositionID: UUID?

    /// Set when following the selection emptied the player (a CPL with
    /// nothing to play, or locked): the CPL that was open and its playhead, so
    /// that going back to it, or the CPL in view getting media, opens again
    /// where the operator was. Cleared by any load and any stop.
    var emptiedByFollow: (compositionID: UUID, playhead: Double)?

    /// Locked CPLs already told about while following the selection: said
    /// once, not on every visit to the tab.
    var lockedCompositionsNoted: Set<UUID> = []

    var playbackTask: Task<Void, Never>?

    // MARK: Playback statistics
    //
    // Optional, off by default, and drawn over the picture only while asked
    // for. Its reason to exist is that a cadence disagreement between source
    // and card is invisible in the picture itself until it has gone on for a
    // while — but obvious in a buffered-frame count that walks steadily toward
    // zero. See DeckLinkRateMatch, and the day it cost.

    /// Show the statistics panel over the picture.
    @Published var showPlaybackStats = UserDefaults.standard.bool(forKey: "alphadcp.playbackStats") {
        didSet {
            UserDefaults.standard.set(showPlaybackStats, forKey: "alphadcp.playbackStats")
            showPlaybackStats ? startPlaybackStatsSampling() : stopPlaybackStatsSampling()
        }
    }
    /// What the panel draws. Sampled on a timer, never computed in a view body,
    /// and published on its OWN object — see `PlaybackStatsBox`. Publishing it
    /// here invalidated everything bound to the model twice a second, which is
    /// how the Video Output menu came to flicker shut while the panel was on.
    let playbackStatsBox = PlaybackStatsBox()
    var playbackStats: PlaybackStats {
        get { playbackStatsBox.stats }
        set { playbackStatsBox.stats = newValue }
    }

    let playbackStatsMeter = PlaybackStatsMeter()
    var playbackStatsTimer: Timer?

    // MARK: Editing a subtitle in AlphaSUB, live
    //
    // Storage only: the bridge itself lives in AlphaDCPModel+Handoff.swift,
    // which is also why these are not `private`.

    /// Sources currently open in AlphaSUB, so the UI can say so and offer to
    /// stop rather than silently re-opening.
    @Published internal(set) var linkedSubtitles: Set<UUID> = []

    var handoffWatcher: DirectoryWatcher?
    /// sourceID → the archive AlphaSUB is editing.
    var handoffFiles: [UUID: URL] = [:]

    // MARK: Exporting a package

    /// Progress while writing, 0…1, or nil when idle. Drives the UI and, more
    /// importantly, disables a second Export while one is running.
    ///
    /// `internal(set)` rather than `private(set)`: the export path that drives
    /// these moved to AlphaDCPModel+Export.swift, and `private` is file-scoped.
    @Published internal(set) var exportProgress: Double?
    @Published internal(set) var exportStage: String?
    /// Non-fatal notes from the last export — from both the planner and the
    /// writer. Shown rather than swallowed: several of them ("this reel has no
    /// subtitle", "edit rates diverge") are things an operator must see before
    /// sending a package out.
    @Published var exportWarnings: [String] = []
    /// Where the last successful export landed, so the UI can reveal it.
    @Published internal(set) var lastExportURL: URL?

}

extension UTType {
    static let alphaDCPProject = UTType(exportedAs: "be.cobaltfilms.alphadcp.project",
                                        conformingTo: .zip)
    static let alphaSubProject = UTType(importedAs: "be.cobaltfilms.alphasub.project",
                                        conformingTo: .zip)
}
