import Foundation
import AppKit
import Combine
import AlphaDCPKit

// MARK: - When the shared library is reconciled, and backups made
//
// `KeyLibrarySync.reconcile` is one pass, with no opinion about when it runs.
// This decides that: two seconds after a local change (so a burst of edits is
// one pass, not twelve), every fifteen seconds while the Key Management window
// is open (so what another station did shows up while someone is looking),
// and whenever the app comes to the front (so a laptop opened after a night
// away catches up first thing).
//
// The pass runs off the main actor. The shared folder may be a NAS share over
// a slow link or a cloud folder whose client is busy, and the address book
// must stay responsive while a pass waits on it.
//
// How a pass and a local edit stay out of each other's way:
//
//   * On disk, the store and the pass take the same lock (KeyLibraryFiles.
//     withLock) for all local reading and writing, and every write the pass
//     makes re-reads the record first and backs off if it is now newer. An
//     edit saved while a pass runs is either seen by it or written after it,
//     never overwritten by it.
//   * In memory, the store catches up with disk after every pass, however
//     the pass ended: a pass that wrote pulled records and then failed on
//     the shared side, or was overtaken by Stop Sharing, has still changed
//     local disk. Disk already holds every saved edit — `mutate` writes
//     before it returns — so catching up cannot drop one. And an edit made
//     before the store has caught up is made on what the pass wrote, not on
//     the stale copy: the pass notes every local write in the files layer's
//     journal, and `mutate` reads what moved before it changes anything.
//   * The store's `revision` counts local changes. If it moved while a pass
//     ran, that edit may have missed the pass's push, so another pass follows
//     at once instead of waiting for the next trigger.
//   * Only one pass runs at a time; a request made during one is folded into
//     the pass that follows it.
//
// Backups ride on the same occasions — app activation and opening the window
// — and run at most once per chosen period.

@MainActor
final class KeyLibrarySyncController: ObservableObject {

    enum Status: Equatable {
        /// No shared folder.
        case off
        /// A shared folder, not yet synced this session.
        case idle
        case syncing
        case synced(Date, KeyLibrarySync.SyncReport)
        /// The folder is not there — unmounted, offline. Edits are kept on
        /// this station and go across on the next pass that reaches it.
        case unreachable(String)
        case failed(String)
    }

    enum BackupFrequency: String, CaseIterable, Sendable {
        case off, daily, weekly

        var interval: TimeInterval? {
            switch self {
            case .off: return nil
            case .daily: return 86_400
            case .weekly: return 7 * 86_400
            }
        }
    }

    enum Keys {
        static let sharedFolderPath = "KeyLibrary.sharedFolderPath"
        static let sharedFolderBookmark = "KeyLibrary.sharedFolderBookmark"
        static let sharedFolderVolume = "KeyLibrary.sharedFolderVolume"
        static let syncEnabled = "KeyLibrary.syncEnabled"
        static let backupFolderPath = "KeyLibrary.backupFolderPath"
        static let backupFrequency = "KeyLibrary.backupFrequency"
        static let backupKeep = "KeyLibrary.backupKeep"
        static let lastBackup = "KeyLibrary.lastBackup"
    }

    /// One pass. A parameter so tests can watch, or hold, a pass in flight.
    typealias Reconcile = @Sendable (_ local: URL, _ shared: URL, _ station: String) throws -> KeyLibrarySync.SyncReport

    static let shared = KeyLibrarySyncController(store: .shared)

    @Published private(set) var status: Status = .off
    @Published private(set) var sharedFolder: URL?
    @Published private(set) var lastBackup: Date?

    let store: KeyLibraryStore
    private let defaults: UserDefaults
    private let reconcile: Reconcile
    private let debounceInterval: TimeInterval
    private let periodicInterval: TimeInterval

    private var pass: Task<Void, Never>?
    private var anotherPassRequested = false
    private var backup: Task<URL, Error>?
    /// How many backups were started. Read by tests.
    private(set) var backupsStarted = 0
    private var periodic: Task<Void, Never>?
    private var openWindows = 0
    private var observers: [AnyCancellable] = []

    init(store: KeyLibraryStore, defaults: UserDefaults = .standard,
         debounce: TimeInterval = 2, period: TimeInterval = 15,
         reconcile: @escaping Reconcile = { try KeyLibrarySync.reconcile(local: $0, shared: $1, station: $2) }) {
        self.store = store
        self.defaults = defaults
        self.reconcile = reconcile
        self.debounceInterval = debounce
        self.periodicInterval = period
        if let path = defaults.string(forKey: Keys.sharedFolderPath) {
            sharedFolder = URL(fileURLWithPath: path, isDirectory: true)
        }
        lastBackup = defaults.object(forKey: Keys.lastBackup) as? Date
        status = isEnabled ? .idle : .off
    }

    var isEnabled: Bool { defaults.bool(forKey: Keys.syncEnabled) && sharedFolder != nil }

    // MARK: Triggers

    /// Starts listening for local changes and app activation. Idempotent.
    func start() {
        guard observers.isEmpty else { return }
        store.$revision
            .dropFirst()
            .debounce(for: .seconds(debounceInterval), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.requestSync() }
            .store(in: &observers)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                guard let self else { return }
                self.requestSync()
                Task { await self.backUpIfDue() }
            }
            .store(in: &observers)
        requestSync()
    }

    /// The Key Management window opened: sync now, then every period while
    /// any such window stays open.
    func windowDidAppear() {
        openWindows += 1
        requestSync()
        Task { await backUpIfDue() }
        guard periodic == nil else { return }
        let period = periodicInterval
        periodic = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(period))
                guard !Task.isCancelled else { return }
                self?.requestSync()
            }
        }
    }

    func windowDidDisappear() {
        openWindows = max(0, openWindows - 1)
        if openWindows == 0 {
            periodic?.cancel()
            periodic = nil
        }
    }

    // MARK: Choosing the shared folder

    /// Shares the library through `folder`: checks it, makes the first pass —
    /// pushing everything into an empty folder, merging with a library
    /// already there — and only then remembers it. A folder that is refused
    /// is not kept.
    @discardableResult
    func shareLibrary(in folder: URL) async throws -> KeyLibrarySync.SyncReport {
        await waitUntilIdle()
        let root = store.root, station = store.station, reconcile = self.reconcile
        let previous = status
        status = .syncing
        // The bookmark and the volume are read off the main actor with the
        // pass: both ask the file system about the share, and a NAS that
        // drops or spins down right after the first pass would otherwise
        // hold the main thread until the SMB timeout.
        let result = await Task.detached(priority: .utility) {
            Result { () throws -> (KeyLibrarySync.SyncReport, Data?, String?) in
                let report = try reconcile(root, folder, station)
                return (report, try? folder.bookmarkData(), Self.volume(of: folder))
            }
        }.value
        switch result {
        case .success(let (report, bookmark, volume)):
            defaults.set(folder.path, forKey: Keys.sharedFolderPath)
            defaults.set(bookmark, forKey: Keys.sharedFolderBookmark)
            defaults.set(volume, forKey: Keys.sharedFolderVolume)
            defaults.set(true, forKey: Keys.syncEnabled)
            sharedFolder = folder
            finish(report)
            return report
        case .failure(let error):
            // The error is the caller's to show; the folder already in use,
            // if any, is still what the status describes. A pass that got
            // as far as the local side may have changed it all the same.
            store.catchUp()
            status = previous
            throw error
        }
    }

    /// Stops sharing. Both copies stay as they are: this station keeps its
    /// library, the shared folder keeps its own for the other stations.
    func stopSharing() {
        defaults.removeObject(forKey: Keys.sharedFolderPath)
        defaults.removeObject(forKey: Keys.sharedFolderBookmark)
        defaults.removeObject(forKey: Keys.sharedFolderVolume)
        defaults.set(false, forKey: Keys.syncEnabled)
        sharedFolder = nil
        status = .off
    }

    // MARK: Passes

    /// Asks for a pass. One already running absorbs the request: another
    /// follows as soon as it ends.
    func requestSync() {
        guard isEnabled else { return }
        if pass != nil {
            anotherPassRequested = true
            return
        }
        pass = Task { [weak self] in await self?.runPasses() }
    }

    /// "Sync Now": a pass, and its end.
    func syncNow() async {
        requestSync()
        await waitUntilIdle()
    }

    /// Returns once no pass is running or queued.
    func waitUntilIdle() async {
        while let running = pass { await running.value }
    }

    private func runPasses() async {
        repeat {
            anotherPassRequested = false
            guard isEnabled, let folder = sharedFolder else { break }
            let revisionBefore = store.revision
            let root = store.root, station = store.station, reconcile = self.reconcile
            let bookmark = defaults.data(forKey: Keys.sharedFolderBookmark)
            let volume = defaults.string(forKey: Keys.sharedFolderVolume)
            status = .syncing
            let (resolved, result) = await Task.detached(priority: .utility) { () -> (URL, Result<KeyLibrarySync.SyncReport, Error>) in
                let target = Self.resolve(bookmark: bookmark, fallback: folder)
                return (target, Result {
                    try KeyLibrarySync.checkStillJoined(target, volume: volume)
                    return try reconcile(root, target, station)
                })
            }.value
            // Whatever the outcome, the pass may have written pulled records
            // locally before it ended.
            store.catchUp()
            // Stopped sharing while the pass ran: its outcome is not news.
            guard isEnabled else { break }
            if resolved != folder {
                // Remounted elsewhere, or moved: follow it.
                sharedFolder = resolved
                defaults.set(resolved.path, forKey: Keys.sharedFolderPath)
            }
            switch result {
            case .success(let report): finish(report)
            case .failure(let error): status = Self.status(for: error)
            }
            if store.revision != revisionBefore { anotherPassRequested = true }
        } while anotherPassRequested
        pass = nil
    }

    private func finish(_ report: KeyLibrarySync.SyncReport) {
        store.catchUp()
        status = .synced(Date(), report)
    }

    nonisolated static func volume(of folder: URL) -> String? {
        KeyLibrarySync.volumeIdentifier(of: folder)
    }

    private static func status(for error: Error) -> Status {
        if case KeyLibrarySync.SyncError.unreachable(let path) = error { return .unreachable(path) }
        return .failed(error.localizedDescription)
    }

    /// Where the folder is now. A bookmark follows a share remounted under
    /// another name or a folder moved; it is resolved without mounting
    /// anything or asking for credentials, which would stall the pass.
    nonisolated private static func resolve(bookmark: Data?, fallback: URL) -> URL {
        guard let bookmark else { return fallback }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                 relativeTo: nil, bookmarkDataIsStale: &stale) else { return fallback }
        // The same folder spelt through a symlink (/var and /private/var)
        // keeps the name the user chose.
        let same = url.resolvingSymlinksInPath().path == fallback.resolvingSymlinksInPath().path
        return same ? fallback : url
    }

    // MARK: Backups

    var backupFolder: URL? {
        get { defaults.string(forKey: Keys.backupFolderPath).map { URL(fileURLWithPath: $0, isDirectory: true) } }
        set {
            objectWillChange.send()
            defaults.set(newValue?.path, forKey: Keys.backupFolderPath)
        }
    }

    var backupFrequency: BackupFrequency {
        get { defaults.string(forKey: Keys.backupFrequency).flatMap(BackupFrequency.init) ?? .off }
        set {
            objectWillChange.send()
            defaults.set(newValue.rawValue, forKey: Keys.backupFrequency)
        }
    }

    /// How many of this station's backups are kept. Thirty daily backups is
    /// a month to notice that something went missing.
    var backupKeep: Int {
        get { (defaults.object(forKey: Keys.backupKeep) as? Int).map { max(1, $0) } ?? 30 }
        set {
            objectWillChange.send()
            defaults.set(max(1, newValue), forKey: Keys.backupKeep)
        }
    }

    /// Backs up if a folder and a frequency are set and the last backup is at
    /// least a period old. Failures wait for the next occasion; "Back Up Now"
    /// is where an error is shown.
    func backUpIfDue(now: Date = Date()) async {
        guard backupFolder != nil, let interval = backupFrequency.interval else { return }
        // Launch, a restored window and app activation all ask within the
        // same second, before the first backup has finished and recorded
        // itself; they wait for it rather than start their own.
        if let backup {
            _ = try? await backup.value
            return
        }
        if let lastBackup, now.timeIntervalSince(lastBackup) < interval { return }
        _ = try? await backUpNow(at: now)
    }

    /// Writes a backup and prunes this station's old ones. One already
    /// running is waited for instead of a second being started: two zips of
    /// the same library into the same file name, with a prune running beside
    /// them, help nobody.
    @discardableResult
    func backUpNow(at date: Date = Date()) async throws -> URL {
        if let backup { return try await backup.value }
        guard let folder = backupFolder else { throw KeyLibraryBackup.BackupError.nothingToBackUp }
        let root = store.root, station = store.station, keep = backupKeep
        backupsStarted += 1
        let task = Task.detached(priority: .utility) { () throws -> URL in
            let url = try KeyLibraryBackup.makeBackup(of: root, into: folder, station: station, date: date)
            KeyLibraryBackup.prune(folder: folder, keep: keep, station: station)
            return url
        }
        backup = task
        defer { backup = nil }
        let url = try await task.value
        lastBackup = date
        defaults.set(date, forKey: Keys.lastBackup)
        return url
    }

    /// Merges a backup into the library — nothing is removed — and passes
    /// what it brought back on to the shared folder.
    @discardableResult
    func restore(from zip: URL) async throws -> KeyLibrarySync.SyncReport {
        let root = store.root, station = store.station
        let report = try await Task.detached(priority: .userInitiated) {
            try KeyLibraryBackup.restore(from: zip, mergingInto: root, station: station)
        }.value
        store.reload()
        requestSync()
        return report
    }
}
