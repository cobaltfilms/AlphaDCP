import Foundation
import CryptoKit
import AlphaSubCore
import AlphaSubDCPRead
import AlphaSubDCPNaming

// MARK: - Hearing a linked source before the DCP exists
//
// A linked sound source has no track file until export, and playback, the
// monitor and the timeline waveform all read a composition's sound through the
// shared extractor, which reads track files. So they are handed a PLAYABLE
// composition: every linked sound slot pointed at a preview of its source —
// the whole source as one sound track file, written by the same writer and in
// the same channel order the export uses, so what is heard is what ships.
//
// One preview per source, not per reel: the slot keeps its own entry point and
// duration, and the extractor windows the preview exactly as it windows a
// packaged MXF. Moving a reel's entry point, or cutting a reel in two, reads
// the same file. It is rewritten only when the source changes (its files, its
// routing, the package layout or the edit rate), and the previous preview of
// that source is removed then. They are rebuilt on the next play, so they are
// a cache with limits (`sweep`): "Caches, which the system may purge" was
// the whole policy until 2026-12-08, when one Mac held 15 GB of previews of
// sources from projects long closed, two of them the same 8 GB file linked
// twice. How long they live and where they are is Settings ▸ General ▸
// Caches (`CacheSettings`).

public enum DCPSourcePreview {

    /// `~/Library/Caches/AlphaDCP/SourcePreview`: where previews are unless
    /// another folder was chosen, and where they go while it is away.
    public static var defaultCache: URL {
        CacheLocation.previewCache(under: CacheLocation.systemCaches)
    }

    /// Where previews are read and written now: the last location
    /// `CacheLocationMonitor` resolved, read without touching the disk, so
    /// starting playback never waits on a chosen folder's disk.
    public static var activeCache: URL {
        CacheLocationMonitor.shared.current.previewCache
    }

    /// Every preview folder a sweep looks at now: the default one first,
    /// then the active one if it is another. From `CacheLocationMonitor`'s
    /// last answer: nothing waits on a chosen folder's disk to learn where
    /// it is, and the default folder is never behind it in the queue.
    public static var knownCaches: [URL] {
        knownCaches(active: activeCache, default: defaultCache)
    }

    static func knownCaches(active: URL, default fallback: URL) -> [URL] {
        active.standardizedFileURL == fallback.standardizedFileURL ? [fallback] : [fallback, active]
    }

    /// A name this app gives a preview: `<source uuid>-<16 hex digits>.mxf`.
    /// Only such files are ever removed from a preview folder by a sweep —
    /// whatever else is in it, put there by someone else, stays.
    public static func isPreviewName(_ name: String) -> Bool {
        name.range(of: #"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}-[0-9a-f]{16}\.mxf$"#,
                   options: .regularExpression) != nil
    }

    /// The scratch a preview being written leaves: `prep-…` and `….partial`.
    public static func isScratchName(_ name: String) -> Bool {
        name.hasPrefix("prep-") || name.hasSuffix(".partial")
    }

    /// Playback and the waveform can both ask for the same preview at once;
    /// the second waits for the first rather than writing it twice.
    private static let lock = NSLock()

    /// The scratch this process is writing in right now, by name — each name
    /// carries a UUID of its own. `ExportScratch.sweepOrphans` takes an
    /// interrupted preview's scratch whatever its age, and it runs at launch
    /// beside a project opened at launch, whose sound is prepared at once:
    /// it took the folder that preview was working in, and the viewer said
    /// the sound "could not be read as a WAV".
    private static let writingLock = NSLock()
    private static var writing: Set<String> = []

    static func isBeingWritten(_ url: URL) -> Bool {
        writingLock.lock()
        defer { writingLock.unlock() }
        return writing.contains(url.lastPathComponent)
    }

    private static func setWriting(_ scratch: [URL], _ live: Bool) {
        writingLock.lock()
        defer { writingLock.unlock() }
        for name in scratch.map(\.lastPathComponent) {
            if live { writing.insert(name) } else { writing.remove(name) }
        }
    }

    /// Runs `body` with `scratch` marked as being written.
    static func whileWriting<T>(in scratch: [URL], _ body: () throws -> T) rethrows -> T {
        setWriting(scratch, true)
        defer { setWriting(scratch, false) }
        return try body()
    }

    /// Sound only: a linked video is encoded at export, and playback shows
    /// its reels as not yet made rather than encoding hours of picture to
    /// preview them.
    public static func needsPreview(_ composition: DCPComposition) -> Bool {
        composition.reels.contains { $0.soundSourceID != nil }
    }

    /// Whether playing `composition` would first have to write a preview — for
    /// saying so before a feature-length wait.
    public static func needsWriting(_ composition: DCPComposition, project: DCPProject,
                                    cache: URL = activeCache) -> Bool {
        var seen = Set<UUID>()
        for reel in composition.reels {
            guard let ref = reel.sound, let id = ref.sourceTrackID, seen.insert(id).inserted,
                  let source = project.soundSources?.first(where: { $0.id == id }),
                  let url = previewURL(for: source, project: project,
                                       editRateNum: ref.editRateNum, editRateDen: ref.editRateDen,
                                       cache: cache) else { continue }
            if !FileManager.default.fileExists(atPath: url.path) { return true }
        }
        return false
    }

    /// `composition` as playback and the waveform read it.
    public static func playable(_ composition: DCPComposition, project: DCPProject,
                                cache: URL = activeCache,
                                progress: @escaping (String, Double) -> Void = { _, _ in }) throws -> DCPComposition {
        guard needsPreview(composition) else { return composition }
        var result = composition
        var files: [UUID: (url: URL, frames: Int)] = [:]
        for (index, reel) in composition.reels.enumerated() {
            guard var ref = reel.sound, let id = ref.sourceTrackID else { continue }
            guard let source = project.soundSources?.first(where: { $0.id == id }) else {
                throw DCPSourceMaterializer.MaterializeError.missingSource(reel: index + 1)
            }
            if files[id] == nil {
                files[id] = try previewFile(for: source, project: project, reel: index + 1,
                                            editRateNum: ref.editRateNum, editRateDen: ref.editRateDen,
                                            cache: cache, progress: progress)
            }
            guard let file = files[id] else { continue }
            ref.filePath = file.url.path
            ref.packagePath = nil
            ref.intrinsicDuration = file.frames
            ref.hashB64 = nil
            ref.sourceTrackID = nil
            result.reels[index].sound = ref
        }
        return result
    }

    /// Where the preview of `source` at this edit rate lives. Named by the
    /// source and a digest of everything its sound depends on, so a changed
    /// file, routing, layout or rate names a different preview.
    static func previewURL(for source: DCPSoundSource, project: DCPProject,
                           editRateNum: Int, editRateDen: Int, cache: URL) -> URL? {
        guard let plan = project.soundWrapPlan(for: source.routing, editRateNum: editRateNum,
                                               editRateDen: editRateDen) else { return nil }
        var key = "\(project.profile)|\(editRateNum)/\(editRateDen)|\(plan.durationFrames)|\(plan.mcaConfig ?? "-")"
        var stamps: [String: String] = [:]
        for channel in plan.channels {
            key += "|\(channel.sourcePath ?? "-"):\(channel.channelInFile)"
            guard let path = channel.sourcePath else { continue }
            if stamps[path] == nil {
                let attributes = try? FileManager.default.attributesOfItem(atPath: path)
                let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
                let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                stamps[path] = "\(size):\(modified)"
            }
            key += ":\(stamps[path] ?? "")"
        }
        let digest = SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return cache.appendingPathComponent("\(source.id.uuidString.lowercased())-\(digest).mxf")
    }

    static func previewFile(for source: DCPSoundSource, project: DCPProject, reel: Int,
                            editRateNum: Int, editRateDen: Int, cache: URL,
                            progress: @escaping (String, Double) -> Void) throws -> (url: URL, frames: Int) {
        guard let plan = project.soundWrapPlan(for: source.routing, editRateNum: editRateNum,
                                               editRateDen: editRateDen),
              let url = previewURL(for: source, project: project, editRateNum: editRateNum,
                                   editRateDen: editRateDen, cache: cache) else {
            throw DCPSourceMaterializer.MaterializeError.nothingToWrite(reel: reel, name: source.name)
        }
        lock.lock()
        defer { lock.unlock() }
        if FileManager.default.fileExists(atPath: url.path) {
            DiskCacheJanitor.markUsed(url)
            return (url, plan.durationFrames)
        }

        // Owner-only: a chosen folder may be on a scratch disk other
        // accounts can read, and a preview is a feature's sound.
        try PrivateFiles.ensureDirectory(cache)
        let scratch = cache.appendingPathComponent("prep-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        // Written beside its final name and moved into place, so an interrupted
        // write never leaves a file that looks like a finished preview.
        let partial = cache.appendingPathComponent("\(UUID().uuidString).partial")
        let label = String(localized: "Preparing “\(source.name)” for playback")
        // Marked before either exists and until the preview has its name:
        // the launch sweep must not take them from under this write.
        try whileWriting(in: [scratch, partial]) {
            do {
                try DCPSourceMaterializer.writeSoundTrack(
                    plan: plan, durationFrames: plan.durationFrames, offsetFrames: 0,
                    assetUUID: UUID(), to: partial, scratch: scratch,
                    cache: DCPSourceMaterializer.SourceCache()) { detail, within in
                        progress(detail.map { "\(label) — \($0)" } ?? label, within)
                    }
            } catch {
                try? FileManager.default.removeItem(at: partial)
                throw error
            }
            prune(source: source.id, keeping: url, cache: cache)
            try FileManager.default.moveItem(at: partial, to: url)
        }
        // A new preview is the moment the cache grows past its limits.
        sweep(cache: cache, keeping: url, policy: CacheSettings.load().policy)
        return (url, plan.durationFrames)
    }

    /// Previews unused for `policy.maxAge` go, then the least recently used
    /// until the previews total under `policy.maxBytes` — the settings'
    /// choice, passed by the callers; two weeks and 15 GB by default.
    ///
    /// Done here rather than by `DiskCacheJanitor.sweep`, which removes any
    /// entry of the folder: only regular files with a preview's name are
    /// looked at, counted or removed, and nothing at all is done in a folder
    /// that is, or sits in, a link (`CacheLocation.isSafeFolder`). `prep-` and
    /// `.partial` scratch is `ExportScratch.sweepOrphans`'s.
    @discardableResult
    public static func sweep(cache: URL = activeCache, keeping url: URL? = nil,
                             policy: DiskCacheJanitor.Policy = .mediaDefault,
                             now: Date = Date()) -> DiskCacheJanitor.Result {
        var result = DiskCacheJanitor.Result()
        let previews = ownFiles(in: cache, matching: isPreviewName).filter { !$0.isDirectory }
        guard !previews.isEmpty else { return result }
        var total = previews.reduce(Int64(0)) { $0 + $1.bytes }
        var survivors: [OwnFile] = []
        for entry in previews {
            if entry.url.lastPathComponent != url?.lastPathComponent,
               now.timeIntervalSince(entry.used) > policy.maxAge, remove(entry.url) {
                result.removedEntries += 1
                result.freedBytes += entry.bytes
                total -= entry.bytes
            } else {
                survivors.append(entry)
            }
        }
        for entry in survivors.sorted(by: { $0.used < $1.used }) where total > policy.maxBytes {
            guard now.timeIntervalSince(entry.used) > policy.recentGrace else { break }
            guard entry.url.lastPathComponent != url?.lastPathComponent else { continue }
            if remove(entry.url) {
                result.removedEntries += 1
                result.freedBytes += entry.bytes
                total -= entry.bytes
            }
        }
        return result
    }

    struct OwnFile {
        let url: URL
        let used: Date
        let bytes: Int64
        let isDirectory: Bool
    }

    /// The entries of `folder` this app made, by name, that are what they
    /// claim to be: never a link, whatever it is named. Empty when the
    /// folder itself is not safe to sweep.
    static func ownFiles(in folder: URL, matching matches: (String) -> Bool) -> [OwnFile] {
        guard CacheLocation.isSafeFolder(folder),
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        var files: [OwnFile] = []
        for name in names where matches(name) {
            let url = folder.appendingPathComponent(name)
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let type = attributes[.type] as? FileAttributeType,
                  type == .typeRegular || type == .typeDirectory else { continue }
            let used = attributes[.modificationDate] as? Date ?? .distantPast
            let bytes = Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?
                .totalFileAllocatedSize ?? 0)
            files.append(OwnFile(url: url, used: used, bytes: bytes, isDirectory: type == .typeDirectory))
        }
        return files
    }

    private static func remove(_ url: URL) -> Bool {
        (try? FileManager.default.removeItem(at: url)) != nil
    }

    /// One preview per source: an older one is a layout or a file that no
    /// longer exists in the project.
    private static func prune(source id: UUID, keeping url: URL, cache: URL) {
        let prefix = id.uuidString.lowercased()
        for file in ownFiles(in: cache, matching: isPreviewName)
        where file.url.lastPathComponent.hasPrefix(prefix) && file.url.lastPathComponent != url.lastPathComponent {
            _ = remove(file.url)
        }
    }
}
