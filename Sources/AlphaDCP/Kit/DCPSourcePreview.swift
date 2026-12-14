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
// twice.

public enum DCPSourcePreview {

    public static var defaultCache: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AlphaDCP/SourcePreview", isDirectory: true)
    }

    /// Playback and the waveform can both ask for the same preview at once;
    /// the second waits for the first rather than writing it twice.
    private static let lock = NSLock()

    /// Sound only: a linked video is encoded at export, and playback shows
    /// its reels as not yet made rather than encoding hours of picture to
    /// preview them.
    public static func needsPreview(_ composition: DCPComposition) -> Bool {
        composition.reels.contains { $0.soundSourceID != nil }
    }

    /// Whether playing `composition` would first have to write a preview — for
    /// saying so before a feature-length wait.
    public static func needsWriting(_ composition: DCPComposition, project: DCPProject,
                                    cache: URL = defaultCache) -> Bool {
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
                                cache: URL = defaultCache,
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

        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let scratch = cache.appendingPathComponent("prep-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        // Written beside its final name and moved into place, so an interrupted
        // write never leaves a file that looks like a finished preview.
        let partial = cache.appendingPathComponent("\(UUID().uuidString).partial")
        let label = String(localized: "Preparing “\(source.name)” for playback")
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
        // A new preview is the moment the cache grows past its limits.
        sweep(cache: cache, keeping: url)
        return (url, plan.durationFrames)
    }

    /// Previews unused for two weeks go, then the least recently used until
    /// the folder is under 15 GB (`DiskCacheJanitor.Policy.mediaDefault`).
    /// `prep-` and `.partial` scratch is `ExportScratch.sweepOrphans`'s.
    @discardableResult
    public static func sweep(cache: URL = defaultCache, keeping url: URL? = nil,
                             policy: DiskCacheJanitor.Policy = .mediaDefault,
                             now: Date = Date()) -> DiskCacheJanitor.Result {
        DiskCacheJanitor.sweep(cache, policy: policy, now: now) { entry in
            let name = entry.lastPathComponent
            return entry.lastPathComponent == url?.lastPathComponent
                || name.hasPrefix("prep-") || name.hasSuffix(".partial")
        }
    }

    /// One preview per source: an older one is a layout or a file that no
    /// longer exists in the project.
    private static func prune(source id: UUID, keeping url: URL, cache: URL) {
        let prefix = id.uuidString.lowercased()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: cache.path) else { return }
        for name in names where name.hasPrefix(prefix) && name != url.lastPathComponent {
            try? FileManager.default.removeItem(at: cache.appendingPathComponent(name))
        }
    }
}
