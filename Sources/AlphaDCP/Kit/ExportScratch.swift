import Foundation
import AlphaSubCore
import AlphaSubDCPRead

// MARK: - Scratch that outlives a killed export
//
// An export's scratch — a feature's J2K frames, its picture and sound MXFs,
// the WAVs read out of a video — is hundreds of GB, and is removed when the
// job ends however it ends. A crash or a force quit ends nothing: on
// 2026-10-04 three relaunches over running exports left 46 GB in the temp
// folder, and the next export failed for want of space.
//
// So every scratch folder is recorded when it is made and forgotten when it
// is removed. At launch, before an export can start, anything still recorded
// is an orphan and goes, with the strays in the places scratch is made.

public enum ExportScratch {

    static let defaultsKey = "ExportScratch.live"

    /// A fresh scratch folder in `directory`, recorded until `release`.
    public static func make(in directory: URL, prefix: String = ".AlphaDCP-sources",
                            defaults: UserDefaults = .standard) -> URL {
        let url = directory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        updateRecord(in: defaults) { $0.append(url.path) }
        return url
    }

    /// Remove a scratch folder and forget it.
    public static func release(_ url: URL, defaults: UserDefaults = .standard) {
        try? FileManager.default.removeItem(at: url)
        updateRecord(in: defaults) { $0.removeAll { $0 == url.path } }
    }

    /// The record is read, changed and written back in one go: an export
    /// makes its folder on one thread while the launch sweep, on another,
    /// takes the orphans off the list.
    private static let recordLock = NSLock()

    private static func updateRecord(in defaults: UserDefaults, _ change: (inout [String]) -> Void) {
        recordLock.lock()
        defer { recordLock.unlock() }
        var live = defaults.stringArray(forKey: defaultsKey) ?? []
        change(&live)
        defaults.set(live, forKey: defaultsKey)
    }

    /// Delete every recorded scratch folder still on disk, and the strays in
    /// `temporary` and `previewCaches`. Call once at launch, before any export
    /// or preview can start. Returns the bytes freed.
    ///
    /// A recorded folder on a drive that is not mounted stays recorded, to be
    /// swept the next time the drive is there.
    ///
    /// Preview scratch in `defaultPreviewCache` goes whatever its age, as it
    /// always did: that folder is this account's alone. In a chosen location
    /// — possibly a scratch volume other Macs write to — only scratch
    /// untouched for a day is taken.
    @discardableResult
    public static func sweepOrphans(temporary: URL = FileManager.default.temporaryDirectory,
                                    previewCaches: [URL] = DCPSourcePreview.knownCaches,
                                    defaultPreviewCache: URL = DCPSourcePreview.defaultCache,
                                    defaults: UserDefaults = .standard,
                                    now: Date = Date()) -> Int64 {
        sweepOrphans(temporary: temporary, previewCaches: previewCaches,
                     defaultPreviewCache: defaultPreviewCache, defaults: defaults, now: now,
                     afterDeletingRecorded: {})
    }

    /// `sweepOrphans`, with a moment the tests can stand in: the recorded
    /// folders are gone and the record has not been written yet.
    @discardableResult
    static func sweepOrphans(temporary: URL, previewCaches: [URL], defaultPreviewCache: URL,
                             defaults: UserDefaults, now: Date,
                             afterDeletingRecorded: () -> Void) -> Int64 {
        let fm = FileManager.default
        var freed: Int64 = 0
        var dealtWith: Set<String> = []
        for path in defaults.stringArray(forKey: defaultsKey) ?? [] {
            let url = URL(fileURLWithPath: path)
            let parent = url.deletingLastPathComponent()
            // Its drive is away: it stays recorded for another launch.
            guard fm.fileExists(atPath: parent.path) else { continue }
            dealtWith.insert(path)
            if fm.fileExists(atPath: path) {
                freed += size(of: url)
                try? fm.removeItem(at: url)
            }
        }
        afterDeletingRecorded()
        // Only what this pass dealt with comes off the record. Writing back
        // the list as it was read took with it the folder of an export that
        // had started while a large orphan was being deleted, and that
        // export, killed in its turn, was never swept.
        updateRecord(in: defaults) { $0.removeAll(where: dealtWith.contains) }

        // Scratch the shared package writer and earlier builds made in the
        // temp folder. `alphasub-dcpwrite-` is also AlphaSUB's prefix, so
        // only a folder untouched for a day is taken: AlphaSUB may be
        // writing a DCP right now.
        let dayAgo = Date().addingTimeInterval(-86_400)
        for url in contents(of: temporary) {
            let name = url.lastPathComponent
            let ours = name.hasPrefix("AlphaDCP-sources-") || name.hasPrefix(".AlphaDCP-sources-")
            let shared = name.hasPrefix("alphasub-dcpwrite-") && modified(url) < dayAgo
            guard ours || shared else { continue }
            freed += size(of: url)
            try? fm.removeItem(at: url)
        }

        // A sound preview interrupted half-way.
        for previewCache in previewCaches {
            freed += sweepPreviewScratch(
                in: previewCache,
                isDefault: previewCache.standardizedFileURL == defaultPreviewCache.standardizedFileURL, now: now)
        }
        return freed
    }

    private static func sweepPreviewScratch(in previewCache: URL, isDefault: Bool, now: Date) -> Int64 {
        var freed: Int64 = 0
        // Never what this process is writing in: the sweep runs beside a
        // project opened at launch, whose sound is prepared at once.
        for file in DCPSourcePreview.ownFiles(in: previewCache, matching: DCPSourcePreview.isScratchName)
        where (isDefault || now.timeIntervalSince(file.used) > 86_400)
            && !DCPSourcePreview.isBeingWritten(file.url) {
            freed += bytes(of: file)
            try? FileManager.default.removeItem(at: file.url)
        }
        return freed
    }

    /// A chosen location, at launch, once `CacheLocationMonitor` has found
    /// it: its interrupted preview scratch a day old, and its previews to
    /// `settings`. Run on its own, after the default location's sweep, so a
    /// share that hangs holds up nothing but this.
    @discardableResult
    public static func sweepChosenLocation(_ previewCache: URL, settings: CacheSettings = .load(),
                                           now: Date = Date()) -> Int64 {
        sweepPreviewScratch(in: previewCache, isDefault: false, now: now)
            + DCPSourcePreview.sweep(cache: previewCache, policy: settings.policy, now: now).freedBytes
    }

    /// The caches that are not scratch but were never bounded either: sound
    /// previews of linked sources, the sound extracted from packages (shared
    /// with AlphaSUB), and what the shared package leaves in the temp folder.
    /// Each is rebuilt on demand. Call at launch, off the main thread.
    ///
    /// The previews follow `settings`, in the active folder and the default
    /// one. The extracted sound keeps AlphaShared's own rule whatever the
    /// settings say: the sister app may be playing it.
    @discardableResult
    public static func sweepCaches(temporary: URL = FileManager.default.temporaryDirectory,
                                   previewCaches: [URL] = DCPSourcePreview.knownCaches,
                                   mediaCache: URL = DCPMediaExtractor.cacheRoot,
                                   settings: CacheSettings = .load(),
                                   now: Date = Date()) -> Int64 {
        sweepPreviews(previewCaches: previewCaches, settings: settings, now: now)
            + DCPMediaExtractor.sweepCache(now: now, root: mediaCache).freedBytes
            + DiskCacheJanitor.sweepTemporaryLeftovers(in: temporary, now: now).freedBytes
    }

    /// The previews alone, to `settings`: what a change in Settings applies
    /// at once. The extracted sound is not touched.
    @discardableResult
    public static func sweepPreviews(previewCaches: [URL] = DCPSourcePreview.knownCaches,
                                     settings: CacheSettings = .load(), now: Date = Date()) -> Int64 {
        previewCaches.reduce(Int64(0)) {
            $0 + DCPSourcePreview.sweep(cache: $1, policy: settings.policy, now: now).freedBytes
        }
    }

    /// Settings ▸ General ▸ Clear Caches: the same caches as `sweepCaches`,
    /// emptied rather than trimmed. Anything touched in the last two minutes
    /// stays — an extraction or a preview being written now, in this app or
    /// AlphaSUB — and so does scratch, which belongs to `sweepOrphans`.
    /// Returns the bytes freed. Off the main thread: it walks the folders.
    @discardableResult
    public static func clearCaches(temporary: URL = FileManager.default.temporaryDirectory,
                                   previewCaches: [URL] = DCPSourcePreview.knownCaches,
                                   mediaCache: URL = DCPMediaExtractor.cacheRoot,
                                   now: Date = Date()) -> Int64 {
        previewCaches.reduce(Int64(0)) {
            $0 + DCPSourcePreview.sweep(cache: $1, policy: everything, now: now).freedBytes
        }
            + DCPMediaExtractor.sweepCache(policy: everything, now: now, root: mediaCache).freedBytes
            + DiskCacheJanitor.sweepTemporaryLeftovers(in: temporary, now: now).freedBytes
    }

    /// Settings ▸ Caches ▸ a new location, "Clear Old Caches": the previews
    /// in the folder that was in use, emptied as `clearCaches` empties them,
    /// with what a preview interrupted there left behind. `previewCache` is
    /// the `<root>/AlphaDCP/SourcePreview` folder, never the chosen root: the
    /// two folders AlphaDCP made are removed once empty, nothing above them.
    @discardableResult
    public static func clearPreviewCache(at previewCache: URL, now: Date = Date()) -> Int64 {
        // Any other folder is refused: this empties what it is given.
        guard CacheLocation.isPreviewCache(previewCache) else { return 0 }
        var freed = DCPSourcePreview.sweep(cache: previewCache, policy: everything, now: now).freedBytes
        // Scratch only once a day old: another Mac may be writing a preview
        // into a shared scratch volume right now.
        for file in DCPSourcePreview.ownFiles(in: previewCache, matching: DCPSourcePreview.isScratchName)
        where now.timeIntervalSince(file.used) > 86_400 && !DCPSourcePreview.isBeingWritten(file.url) {
            freed += bytes(of: file)
            try? FileManager.default.removeItem(at: file.url)
        }
        let fm = FileManager.default
        let appFolder = previewCache.deletingLastPathComponent()
        for folder in [previewCache, appFolder] where (try? fm.contentsOfDirectory(atPath: folder.path))?.isEmpty == true {
            try? fm.removeItem(at: folder)
        }
        return freed
    }

    /// Everything but what was touched in the last two minutes.
    private static let everything = DiskCacheJanitor.Policy(maxAge: 120, maxBytes: 0, recentGrace: 120)

    /// What `clearCaches` would look at, on disk: previews and extracted sound.
    public static func cacheSize(previewCaches: [URL] = DCPSourcePreview.knownCaches,
                                 mediaCache: URL = DCPMediaExtractor.cacheRoot) -> Int64 {
        previewCaches.reduce(Int64(0)) { $0 + previewSize(at: $1) } + size(of: mediaCache)
    }

    /// AlphaDCP's previews and their scratch in one folder — nothing else
    /// that may be there: what a change of location leaves.
    public static func previewSize(at previewCache: URL) -> Int64 {
        DCPSourcePreview.ownFiles(in: previewCache) {
            DCPSourcePreview.isPreviewName($0) || DCPSourcePreview.isScratchName($0)
        }.reduce(Int64(0)) { $0 + bytes(of: $1) }
    }

    private static func contents(of directory: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    }

    private static func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
    }

    private static func bytes(of file: DCPSourcePreview.OwnFile) -> Int64 {
        file.isDirectory ? size(of: file.url) : file.bytes
    }

    private static func size(of url: URL) -> Int64 {
        guard let walker = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in walker {
            total += Int64((try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
        }
        return total
    }
}
