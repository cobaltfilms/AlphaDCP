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
        var live = defaults.stringArray(forKey: defaultsKey) ?? []
        live.append(url.path)
        defaults.set(live, forKey: defaultsKey)
        return url
    }

    /// Remove a scratch folder and forget it.
    public static func release(_ url: URL, defaults: UserDefaults = .standard) {
        try? FileManager.default.removeItem(at: url)
        let live = (defaults.stringArray(forKey: defaultsKey) ?? []).filter { $0 != url.path }
        defaults.set(live, forKey: defaultsKey)
    }

    /// Delete every recorded scratch folder still on disk, and the strays in
    /// `temporary` and `previewCache`. Call once at launch, before any export
    /// or preview can start. Returns the bytes freed.
    ///
    /// A recorded folder on a drive that is not mounted stays recorded, to be
    /// swept the next time the drive is there.
    @discardableResult
    public static func sweepOrphans(temporary: URL = FileManager.default.temporaryDirectory,
                                    previewCache: URL? = DCPSourcePreview.defaultCache,
                                    defaults: UserDefaults = .standard) -> Int64 {
        let fm = FileManager.default
        var freed: Int64 = 0
        var kept: [String] = []
        for path in defaults.stringArray(forKey: defaultsKey) ?? [] {
            let url = URL(fileURLWithPath: path)
            let parent = url.deletingLastPathComponent()
            guard fm.fileExists(atPath: parent.path) else { kept.append(path); continue }
            if fm.fileExists(atPath: path) {
                freed += size(of: url)
                try? fm.removeItem(at: url)
            }
        }
        defaults.set(kept, forKey: defaultsKey)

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
        if let previewCache {
            for url in contents(of: previewCache) {
                let name = url.lastPathComponent
                guard name.hasPrefix("prep-") || name.hasSuffix(".partial") else { continue }
                freed += size(of: url)
                try? fm.removeItem(at: url)
            }
        }
        return freed
    }

    /// The caches that are not scratch but were never bounded either: sound
    /// previews of linked sources, the sound extracted from packages (shared
    /// with AlphaSUB), and what the shared package leaves in the temp folder.
    /// Each is rebuilt on demand. Call at launch, off the main thread.
    @discardableResult
    public static func sweepCaches(temporary: URL = FileManager.default.temporaryDirectory,
                                   previewCache: URL = DCPSourcePreview.defaultCache) -> Int64 {
        DCPSourcePreview.sweep(cache: previewCache).freedBytes
            + DCPMediaExtractor.sweepCache().freedBytes
            + DiskCacheJanitor.sweepTemporaryLeftovers(in: temporary).freedBytes
    }

    /// Settings ▸ General ▸ Clear Caches: the same caches as `sweepCaches`,
    /// emptied rather than trimmed. Anything touched in the last two minutes
    /// stays — an extraction or a preview being written now, in this app or
    /// AlphaSUB — and so does scratch, which belongs to `sweepOrphans`.
    /// Returns the bytes freed. Off the main thread: it walks the folders.
    @discardableResult
    public static func clearCaches(temporary: URL = FileManager.default.temporaryDirectory,
                                   previewCache: URL = DCPSourcePreview.defaultCache,
                                   mediaCache: URL = DCPMediaExtractor.cacheRoot,
                                   now: Date = Date()) -> Int64 {
        let everything = DiskCacheJanitor.Policy(maxAge: 120, maxBytes: 0, recentGrace: 120)
        return DCPSourcePreview.sweep(cache: previewCache, policy: everything, now: now).freedBytes
            + DCPMediaExtractor.sweepCache(policy: everything, now: now, root: mediaCache).freedBytes
            + DiskCacheJanitor.sweepTemporaryLeftovers(in: temporary, now: now).freedBytes
    }

    /// What `clearCaches` would look at, on disk: previews and extracted sound.
    public static func cacheSize(previewCache: URL = DCPSourcePreview.defaultCache,
                                 mediaCache: URL = DCPMediaExtractor.cacheRoot) -> Int64 {
        size(of: previewCache) + size(of: mediaCache)
    }

    private static func contents(of directory: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    }

    private static func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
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
