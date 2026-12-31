import Foundation
import AlphaSubCore

// MARK: - How long AlphaDCP's previews live, and where
//
// Settings ▸ General ▸ Caches (GitHub issue cobaltfilms/AlphaDCP#32). Until
// then the rule was fixed at two weeks unused and 15 GB, and the previews
// were always on the system disk, which is the disk that fills first on a
// station with a fast scratch volume beside it.
//
// Two caches, two owners:
//
// - The sound previews of linked sources are AlphaDCP's alone
//   (`DCPSourcePreview`). Their retention and their location are decided
//   here.
// - The sound read out of DCPs (`DCPMediaExtractor`, in AlphaShared) is
//   shared with AlphaSUB, in a folder AlphaShared names and sweeps with its
//   own rule (`DiskCacheJanitor.Policy.mediaDefault`). These settings do not
//   touch it: the sister app may be playing what it extracted an hour ago.
//   It takes a setting once AlphaShared offers one for both apps.
//
// A chosen location is never swept itself: the previews go into
// `<location>/AlphaDCP/SourcePreview`, only files AlphaDCP names are ever
// removed from there, and a location where either folder is a link or a
// file is not used at all.

public struct CacheSettings: Equatable, Sendable {
    public static let defaultMaxAgeDays = 14
    public static let defaultMaxGigabytes = 15

    /// The choices the pane offers; nil is "never by age" / "no limit".
    public static let maxAgeChoices: [Int?] = [3, 7, 14, 30, 90, nil]
    public static let maxGigabyteChoices: [Int?] = [5, 10, 15, 25, 50, 100, nil]

    /// Bounds a stored value is clamped to: a hand-edited preference must not
    /// overflow when it becomes seconds or bytes.
    public static let maxAgeDaysRange = 1...36_500
    public static let maxGigabytesRange = 1...1_000_000

    /// Days unused before a preview goes; nil: never by age.
    public var maxAgeDays: Int?
    /// The size the previews are trimmed to; nil: no limit.
    public var maxGigabytes: Int?
    /// Where the previews go; nil: the system's caches folder.
    public var folder: Folder?

    public struct Folder: Equatable, Sendable {
        public var path: String
        /// The volume the folder was chosen on. A folder of the same path on
        /// another volume — the mount point left behind on the system disk
        /// when the drive is not there — is not that folder.
        public var volumeUUID: String?
        /// For a volume that reports no identity (some network shares): the
        /// id written into `<folder>/AlphaDCP` when it was chosen. The folder
        /// is that folder only while the same id is found there.
        public var marker: String?

        public init(path: String, volumeUUID: String?, marker: String? = nil) {
            self.path = path
            self.volumeUUID = volumeUUID
            self.marker = marker
        }

        public var url: URL { URL(fileURLWithPath: path, isDirectory: true) }
    }

    public init(maxAgeDays: Int? = CacheSettings.defaultMaxAgeDays,
                maxGigabytes: Int? = CacheSettings.defaultMaxGigabytes,
                folder: Folder? = nil) {
        self.maxAgeDays = maxAgeDays.map { min(max($0, Self.maxAgeDaysRange.lowerBound), Self.maxAgeDaysRange.upperBound) }
        self.maxGigabytes = maxGigabytes.map {
            min(max($0, Self.maxGigabytesRange.lowerBound), Self.maxGigabytesRange.upperBound)
        }
        self.folder = folder
    }

    /// The defaults keys. A missing key is the default; 0 is "never" / "no
    /// limit", so `@AppStorage` with the default value reads them as stored.
    public enum Key {
        public static let maxAgeDays = "alphadcp.caches.maxAgeDays"
        public static let maxGigabytes = "alphadcp.caches.maxGigabytes"
        public static let folderPath = "alphadcp.caches.folderPath"
        public static let folderVolume = "alphadcp.caches.folderVolumeUUID"
        public static let folderMarker = "alphadcp.caches.folderMarker"
    }

    public static func load(from defaults: UserDefaults = .standard) -> CacheSettings {
        func limit(_ key: String, _ fallback: Int) -> Int? {
            guard let number = defaults.object(forKey: key) as? NSNumber else { return fallback }
            // Read as a double first: a huge or fractional hand-set value
            // must clamp, not trap.
            let value = number.doubleValue
            guard value.isFinite, value >= 1 else { return nil }
            return value >= 1e12 ? Int(1e12) : Int(value)
        }
        var settings = CacheSettings(maxAgeDays: limit(Key.maxAgeDays, defaultMaxAgeDays),
                                     maxGigabytes: limit(Key.maxGigabytes, defaultMaxGigabytes))
        if let path = defaults.string(forKey: Key.folderPath), path.hasPrefix("/") {
            settings.folder = Folder(path: path, volumeUUID: defaults.string(forKey: Key.folderVolume),
                                     marker: defaults.string(forKey: Key.folderMarker))
        }
        return settings
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(maxAgeDays ?? 0, forKey: Key.maxAgeDays)
        defaults.set(maxGigabytes ?? 0, forKey: Key.maxGigabytes)
        Self.setFolder(folder, in: defaults)
    }

    /// The location alone, leaving the limits as they are stored (the pane
    /// binds those to their keys directly).
    public static func setFolder(_ folder: Folder?, in defaults: UserDefaults = .standard) {
        func set(_ value: String?, _ key: String) {
            if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        set(folder?.path, Key.folderPath)
        set(folder?.volumeUUID, Key.folderVolume)
        set(folder?.marker, Key.folderMarker)
    }

    /// The previews' policy: exactly what was chosen.
    public var policy: DiskCacheJanitor.Policy {
        DiskCacheJanitor.Policy(
            maxAge: maxAgeDays.map { TimeInterval($0) * 86_400 } ?? .infinity,
            maxBytes: maxGigabytes.map { Int64($0) * 1_000_000_000 } ?? .max)
    }
}

// MARK: - Where the previews are

public enum CacheLocation {
    /// The folder AlphaDCP makes inside a chosen location. The only part of
    /// that location it ever writes, sweeps or clears.
    public static let appFolderName = "AlphaDCP"
    static let previewFolderName = "SourcePreview"
    /// In `<location>/AlphaDCP`, for a volume with no identity.
    static let markerName = ".alphadcp-cache-location"

    /// `~/Library/Caches`, where the previews are unless another folder was chosen.
    ///
    /// Under a test runner, a folder of the run's own: a test that opens a
    /// composition with linked sound writes a preview where the app would,
    /// and the sweep after it holds the folder to the default ceiling: a
    /// test's small preview could have a project's far larger one removed
    /// from the real folder.
    public static var systemCaches: URL {
        testRunCaches ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }

    /// `<temp>/AlphaDCP-test-caches-<pid>` when XCTest is loaded in this
    /// process, which it never is in the app.
    static let testRunCaches: URL? = {
        guard NSClassFromString("XCTestCase") != nil else { return nil }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("AlphaDCP-test-caches-\(ProcessInfo.processInfo.processIdentifier)",
                                    isDirectory: true)
        // Gone with the run that made it.
        atexit_b { try? FileManager.default.removeItem(at: folder) }
        return folder
    }()

    /// The preview folder under a caches root: `<root>/AlphaDCP/SourcePreview`.
    public static func previewCache(under root: URL) -> URL {
        root.appendingPathComponent(appFolderName, isDirectory: true)
            .appendingPathComponent(previewFolderName, isDirectory: true)
    }

    /// Whether `url` is a preview folder this app names — `…/AlphaDCP/SourcePreview`.
    public static func isPreviewCache(_ url: URL) -> Bool {
        url.lastPathComponent == previewFolderName
            && url.deletingLastPathComponent().lastPathComponent == appFolderName
    }

    /// A folder that may be swept: neither it nor its parent is a link or a
    /// file (`lstat`, not followed). Missing is fine — there is nothing to
    /// sweep, and the writer creates real folders.
    public static func isSafeFolder(_ url: URL, fileManager: FileManager = .default) -> Bool {
        for path in [url.path, url.deletingLastPathComponent().path] {
            guard let type = (try? fileManager.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
            else { continue }   // absent
            if type != .typeDirectory { return false }
        }
        return true
    }

    public struct Resolved: Equatable, Sendable {
        /// Where previews are read and written now.
        public var previewCache: URL
        /// A folder was chosen and cannot be used now: the disk is not
        /// connected, the folder is gone, read-only, on another volume, or
        /// holds a link where AlphaDCP's folders go. The default location
        /// stands in, and the pane says so.
        public var isFallback: Bool
    }

    /// Where the previews go with `settings`. Never fails: a chosen folder
    /// that cannot be used now falls back to the default, so neither
    /// playback nor an export ever waits on a missing disk. It touches the
    /// disk: call it off the main thread (`CacheLocationMonitor`).
    public static func resolve(_ settings: CacheSettings, systemCaches: URL = CacheLocation.systemCaches,
                               fileManager: FileManager = .default) -> Resolved {
        let fallback = previewCache(under: systemCaches)
        guard let folder = settings.folder else { return Resolved(previewCache: fallback, isFallback: false) }
        guard isUsable(folder, fileManager: fileManager) else {
            return Resolved(previewCache: fallback, isFallback: true)
        }
        return Resolved(previewCache: previewCache(under: folder.url), isFallback: false)
    }

    /// The chosen folder is there, is a real folder, can be written, is the
    /// folder that was chosen (the same volume identity, or — on a volume
    /// without one — the marker written then), and holds no link or file
    /// where `AlphaDCP` or `AlphaDCP/SourcePreview` go. The folder itself is
    /// never created: a path under /Volumes made while the drive is away
    /// would put the previews on the system disk, under the drive's name.
    public static func isUsable(_ folder: CacheSettings.Folder, fileManager: FileManager = .default) -> Bool {
        guard let type = (try? fileManager.attributesOfItem(atPath: folder.path))?[.type] as? FileAttributeType,
              type == .typeDirectory || type == .typeSymbolicLink,
              fileManager.isWritableFile(atPath: folder.path) else { return false }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue
        else { return false }
        if let expected = folder.volumeUUID {
            guard volumeUUID(of: folder.url) == expected else { return false }
        } else {
            guard let marker = folder.marker, readMarker(in: folder.url) == marker else { return false }
        }
        return isSafeFolder(previewCache(under: folder.url), fileManager: fileManager)
    }

    /// The identity of the volume holding `url`, if the file system has one.
    public static func volumeUUID(of url: URL) -> String? {
        (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
    }

    /// What to store for a folder the operator just chose: its volume's
    /// identity, or — where the volume has none — a marker written now into
    /// `<folder>/AlphaDCP`. Nil when the folder cannot take AlphaDCP's
    /// folders (a link or a file is in the way, or it cannot be written).
    ///
    /// An `AlphaDCP` folder already there keeps its permissions — it may be
    /// shared on purpose; only a folder made here is the owner's alone.
    public static func choose(_ url: URL, fileManager: FileManager = .default,
                              volumeUUID identity: (URL) -> String? = CacheLocation.volumeUUID(of:))
        -> CacheSettings.Folder? {
        let folder = url.standardizedFileURL
        guard fileManager.isWritableFile(atPath: folder.path),
              isSafeFolder(previewCache(under: folder), fileManager: fileManager) else { return nil }
        if let uuid = identity(folder) {
            return CacheSettings.Folder(path: folder.path, volumeUUID: uuid)
        }
        let id = UUID().uuidString
        let appFolder = folder.appendingPathComponent(appFolderName, isDirectory: true)
        do {
            if !fileManager.fileExists(atPath: appFolder.path) {
                try fileManager.createDirectory(at: appFolder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
            }
            try Data(id.utf8).write(to: appFolder.appendingPathComponent(markerName), options: .withoutOverwriting)
        } catch {
            // An existing marker from an earlier choice of the same folder.
            guard let existing = readMarker(in: folder) else { return nil }
            return CacheSettings.Folder(path: folder.path, volumeUUID: nil, marker: existing)
        }
        return CacheSettings.Folder(path: folder.path, volumeUUID: nil, marker: id)
    }

    static func readMarker(in folder: URL) -> String? {
        let url = folder.appendingPathComponent(appFolderName, isDirectory: true)
            .appendingPathComponent(markerName)
        guard isSafeFolder(previewCache(under: folder)),
              let data = try? Data(contentsOf: url), data.count < 100 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Every preview folder a sweep should look at now: where previews are
    /// written, and the default location, which holds what was written
    /// before a folder was chosen or while it was away. Touches the disk.
    public static func previewCaches(_ settings: CacheSettings,
                                     systemCaches: URL = CacheLocation.systemCaches,
                                     fileManager: FileManager = .default) -> [URL] {
        let active = resolve(settings, systemCaches: systemCaches, fileManager: fileManager).previewCache
        let fallback = previewCache(under: systemCaches)
        return active.standardizedFileURL == fallback.standardizedFileURL ? [active] : [active, fallback]
    }
}

// MARK: - One at a time

/// Work that is asked for again while it runs is not started twice: the later
/// callers get the running one's result. For measuring the caches each time
/// Settings is shown — on a share that hangs, one measure waits, not one per
/// visit.
public final class SingleFlight<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private let queue: DispatchQueue
    private var running = false
    private var waiting: [(Value) -> Void] = []

    public init(label: String) {
        queue = DispatchQueue(label: label, qos: .utility)
    }

    public func run(_ work: @escaping () -> Value, completion: @escaping (Value) -> Void) {
        lock.lock()
        waiting.append(completion)
        if running {
            lock.unlock()
            return
        }
        running = true
        lock.unlock()
        queue.async { [self] in
            let value = work()
            lock.lock()
            let done = waiting
            waiting = []
            running = false
            lock.unlock()
            done.forEach { $0(value) }
        }
    }
}

// MARK: - The location, known without waiting

/// The last resolved location, read without touching the disk. The chosen
/// folder may be on a network share that hangs: only this monitor's own
/// queue ever waits on it. Playback reads `current`, which is the default
/// location until the first resolution has come back.
public final class CacheLocationMonitor: @unchecked Sendable {
    public static let shared = CacheLocationMonitor()

    private let lock = NSLock()
    private var resolved: CacheLocation.Resolved?
    private var resolvedAt: Date = .distantPast
    private var inFlight = false
    private let queue = DispatchQueue(label: "AlphaDCP.CacheLocationMonitor", qos: .utility)
    private let settings: @Sendable () -> CacheSettings
    private let systemCaches: URL
    /// How old a resolution may be before reading it starts a new one.
    let staleAfter: TimeInterval

    public init(settings: @escaping @Sendable () -> CacheSettings = { CacheSettings.load() },
                systemCaches: URL = CacheLocation.systemCaches, staleAfter: TimeInterval = 30) {
        self.settings = settings
        self.systemCaches = systemCaches
        self.staleAfter = staleAfter
    }

    /// Never blocks. Starts a resolution in the background when the last one
    /// is old.
    public var current: CacheLocation.Resolved {
        lock.lock()
        let value = resolved
        let stale = Date().timeIntervalSince(resolvedAt) > staleAfter
        lock.unlock()
        if stale { refresh() }
        return value ?? CacheLocation.Resolved(previewCache: CacheLocation.previewCache(under: systemCaches),
                                               isFallback: false)
    }

    /// Resolve again on the monitor's queue; `completion` gets the result
    /// there. One resolution at a time: one stuck on a hung share does not
    /// pile others up behind it. A request made while one runs (the settings
    /// just changed) gets a fresh resolution after it, never the old answer.
    public func refresh(completion: (@Sendable (CacheLocation.Resolved) -> Void)? = nil) {
        lock.lock()
        if let completion { waiting.append(completion) }
        if inFlight {
            again = true
            lock.unlock()
            return
        }
        inFlight = true
        lock.unlock()
        run()
    }

    private var waiting: [@Sendable (CacheLocation.Resolved) -> Void] = []
    private var again = false

    private func run() {
        queue.async { [self] in
            let value = CacheLocation.resolve(settings(), systemCaches: systemCaches)
            lock.lock()
            resolved = value
            resolvedAt = Date()
            if again {
                again = false
                lock.unlock()
                run()
                return
            }
            inFlight = false
            let done = waiting
            waiting = []
            lock.unlock()
            done.forEach { $0(value) }
        }
    }
}
