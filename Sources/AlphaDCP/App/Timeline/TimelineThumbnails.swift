import Foundation
import CoreGraphics
import AlphaSubDCPPlayback

// MARK: - Picture-lane thumbnails
//
// Frames for the picture lane, decoded with the decoder the player already
// uses (Grok, `GrokDecoder`) at a reduced JPEG 2000 resolution, so a 2K frame
// comes out 256 pixels wide: one small process per thumbnail, at utility
// priority, two at a time, never on the main thread.
//
// Only what the window shows is asked for. A frame already decoded is drawn
// from the cache; a frame no longer wanted that has not started yet is
// dropped, so a zoom or a scroll never leaves a queue of stale decodes
// behind. Where a thumbnail cannot be had cheaply — an encrypted track
// (the timeline has no keys), a linked video not yet encoded, no decoder —
// the lane draws its clean clip block instead.
//
// Everything here is bounded: the decoded frames (least recently used go
// first), the frames and files that failed, and the open track files. A file
// that fails once is not asked again — an encrypted track the timeline was
// not told about fails on its first frame, and trying the next four hundred
// would read four hundred frames for nothing.

/// One frame of one picture track file.
struct TimelineThumbnailKey: Hashable {
    let path: String
    let frame: Int
}

@MainActor
final class TimelineThumbnailLoader {

    /// Called whenever a thumbnail lands, with the frame that landed.
    var onChange: ((TimelineThumbnailKey) -> Void)?
    /// Decodes running at once.
    var maxConcurrent = 2
    /// Thumbnails kept.
    var cacheLimit = 400
    /// Failed frames remembered (beyond it the oldest are forgotten).
    var failureLimit = 1000
    /// How long an answer of `canDecode` stands before the disk is asked again.
    var fileCheckInterval: CFAbsoluteTime = 5

    private(set) var images: [TimelineThumbnailKey: CGImage] = [:]
    /// Decoded frames per file, sorted: `nearestImage` is a binary search.
    private var framesByPath: [String: [Int]] = [:]
    /// Least-recently-used order of `images`: the tick each was last used at.
    private var lastUse: [TimelineThumbnailKey: UInt64] = [:]
    private var useTick: UInt64 = 0
    private var failed: Set<TimelineThumbnailKey> = []
    /// Failed frames remembered now.
    var failedCount: Int { failed.count }
    private var failedOrder: [TimelineThumbnailKey] = []
    private(set) var failedFiles: Set<String> = []
    private var fileChecks: [String: (exists: Bool, at: CFAbsoluteTime)] = [:]
    private var queue: [TimelineThumbnailKey] = []
    /// What the last request asked for: never evicted to make room.
    private var wanted: Set<TimelineThumbnailKey> = []
    private var running: Set<TimelineThumbnailKey> = []
    private let reader: TimelineThumbnailReader
    private lazy var decoderAvailable = decoderCheck()
    private let decoderCheck: () -> Bool

    init(reader: TimelineThumbnailReader = TimelineThumbnailReader(),
         decoderAvailable: @escaping () -> Bool = { GrokDecoder().isAvailable }) {
        self.reader = reader
        self.decoderCheck = decoderAvailable
    }

    /// Whether `path` is a plaintext picture track file this loader can read.
    /// The disk is asked at most every `fileCheckInterval`: this runs for
    /// every picture reel on every redraw of the lane.
    func canDecode(path: String) -> Bool {
        guard decoderAvailable, !failedFiles.contains(path), path.hasPrefix("/") else { return false }
        let now = CFAbsoluteTimeGetCurrent()
        if let check = fileChecks[path], now - check.at < fileCheckInterval { return check.exists }
        let exists = FileManager.default.fileExists(atPath: path)
        if fileChecks.count > 256 { fileChecks.removeAll() }
        fileChecks[path] = (exists, now)
        return exists
    }

    func image(for key: TimelineThumbnailKey) -> CGImage? {
        guard let image = images[key] else { return nil }
        touch(key)
        return image
    }

    /// The decoded frame of the same file nearest to `key.frame` within
    /// `maxDistance` frames: shown while the tile's own frame decodes. Ties go
    /// to the earlier frame.
    func nearestImage(to key: TimelineThumbnailKey, in range: ClosedRange<Int>, maxDistance: Int) -> CGImage? {
        if let exact = images[key] {
            touch(key)
            return exact
        }
        guard let frames = framesByPath[key.path], maxDistance >= 0 else { return nil }
        // Only the decoded frames inside both the range and the distance can
        // answer: found by binary search, then read in order.
        let lower = max(range.lowerBound, key.frame - maxDistance)
        let upper = min(range.upperBound, key.frame + maxDistance)
        guard lower <= upper else { return nil }
        var best: Int?
        var bestDistance = Int.max
        var index = Self.insertionIndex(of: lower, in: frames)
        while index < frames.count, frames[index] <= upper {
            let distance = abs(frames[index] - key.frame)
            if distance < bestDistance { best = frames[index]; bestDistance = distance }
            index += 1
        }
        guard let best else { return nil }
        let found = TimelineThumbnailKey(path: key.path, frame: best)
        guard let image = images[found] else { return nil }
        touch(found)
        return image
    }

    /// Asks for exactly these frames, in order of need. What is missing is
    /// queued; what was queued and is no longer wanted is dropped.
    func request(_ keys: [TimelineThumbnailKey]) {
        var seen = Set<TimelineThumbnailKey>()
        queue = keys.filter {
            seen.insert($0).inserted && images[$0] == nil && !failed.contains($0) && !running.contains($0)
                && !failedFiles.contains($0.path)
        }
        wanted = seen
        trimCache(keeping: seen)
        pump()
    }

    /// A decoded frame, as a decode delivers it. Internal for the tests.
    func store(_ image: CGImage, for key: TimelineThumbnailKey) {
        if images.updateValue(image, forKey: key) == nil {
            var frames = framesByPath[key.path] ?? []
            frames.insert(key.frame, at: Self.insertionIndex(of: key.frame, in: frames))
            framesByPath[key.path] = frames
        }
        touch(key)
        trimCache(keeping: wanted)
    }

    /// A frame that would not decode: the frame and its whole file are not
    /// asked again. Internal for the tests.
    func recordFailure(_ key: TimelineThumbnailKey) {
        if failed.insert(key).inserted { failedOrder.append(key) }
        if failed.count > failureLimit {
            let drop = failedOrder.prefix(failed.count - failureLimit / 2)
            for old in drop { failed.remove(old) }
            failedOrder.removeFirst(drop.count)
        }
        if failedFiles.count >= 256 { failedFiles.removeAll() }
        failedFiles.insert(key.path)
        queue.removeAll { $0.path == key.path }
    }

    private func touch(_ key: TimelineThumbnailKey) {
        useTick &+= 1
        lastUse[key] = useTick
    }

    private func pump() {
        while running.count < maxConcurrent, !queue.isEmpty {
            let key = queue.removeFirst()
            running.insert(key)
            let reader = self.reader
            Task.detached(priority: .utility) { [weak self] in
                let result = await reader.thumbnail(key)
                await MainActor.run {
                    guard let self else { return }
                    self.running.remove(key)
                    switch result {
                    case .success(let image):
                        self.store(image, for: key)
                        self.onChange?(key)
                    case .failure:
                        self.recordFailure(key)
                    }
                    self.pump()
                }
            }
        }
    }

    /// Least recently used first, never one of `wanted`.
    private func trimCache(keeping wanted: Set<TimelineThumbnailKey>) {
        guard images.count > cacheLimit else { return }
        let removable = images.keys.filter { !wanted.contains($0) }
            .sorted { (lastUse[$0] ?? 0) < (lastUse[$1] ?? 0) }
        for key in removable.prefix(images.count - cacheLimit) {
            images[key] = nil
            lastUse[key] = nil
            if var frames = framesByPath[key.path] {
                let index = Self.insertionIndex(of: key.frame, in: frames)
                if frames.indices.contains(index), frames[index] == key.frame { frames.remove(at: index) }
                framesByPath[key.path] = frames.isEmpty ? nil : frames
            }
        }
    }

    /// The index of the first element of `sorted` not below `value`.
    static func insertionIndex(of value: Int, in sorted: [Int]) -> Int {
        var low = 0, high = sorted.count
        while low < high {
            let mid = (low + high) / 2
            if sorted[mid] < value { low = mid + 1 } else { high = mid }
        }
        return low
    }
}

/// Reads codestreams (one file handle per track file, so serialised) and
/// decodes them off the main thread. At most `maxOpenFiles` track files stay
/// open; the least recently read is closed first, and one not read for
/// `idleTimeout` is closed on the next read.
actor TimelineThumbnailReader {
    struct FileError: Error {}

    private var readers: [String: (reader: MXFPictureReader, lastUse: CFAbsoluteTime)] = [:]
    private let decoder = GrokDecoder(qualityOfService: .utility, threadCount: 1)
    private let converter = XYZColorConverter()
    let maxOpenFiles: Int
    let idleTimeout: CFAbsoluteTime

    init(maxOpenFiles: Int = 4, idleTimeout: CFAbsoluteTime = 60) {
        self.maxOpenFiles = max(1, maxOpenFiles)
        self.idleTimeout = idleTimeout
    }

    /// Track files open now.
    var openFileCount: Int { readers.count }

    func thumbnail(_ key: TimelineThumbnailKey) async -> Result<CGImage, Error> {
        let codestream: Data
        do {
            codestream = try read(key)
        } catch {
            // A file that failed is not kept open.
            readers[key.path] = nil
            return .failure(error)
        }
        let decoder = self.decoder
        let converter = self.converter
        return await Task.detached(priority: .utility) { () -> Result<CGImage, Error> in
            do {
                let info = try J2KCodestreamInfo(codestream: codestream)
                // About 256 pixels across: plenty for a lane tile at 2x.
                var reduce = 0
                while (info.width >> (reduce + 1)) >= 200, reduce < 4 { reduce += 1 }
                let frame = try decoder.decodeToPlanar(codestream, reduce: reduce)
                return .success(try converter.cgImage(from: frame))
            } catch {
                return .failure(error)
            }
        }.value
    }

    private func read(_ key: TimelineThumbnailKey) throws -> Data {
        let now = CFAbsoluteTimeGetCurrent()
        closeIdle(now: now, except: key.path)
        let reader: MXFPictureReader
        if let open = readers[key.path] {
            reader = open.reader
        } else {
            guard let opened = try? MXFPictureReader(url: URL(fileURLWithPath: key.path)),
                  let count = try? opened.frameCount(), count > 0 else { throw FileError() }
            reader = opened
        }
        readers[key.path] = (reader, now)
        evictOverflow()
        return try reader.codestream(at: key.frame)
    }

    private func closeIdle(now: CFAbsoluteTime, except path: String) {
        for (other, entry) in readers where other != path && now - entry.lastUse > idleTimeout {
            readers[other] = nil
        }
    }

    private func evictOverflow() {
        while readers.count > maxOpenFiles,
              let oldest = readers.min(by: { $0.value.lastUse < $1.value.lastUse })?.key {
            readers[oldest] = nil
        }
    }
}
