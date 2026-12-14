import Foundation
import AlphaSubDCPPlayback

// MARK: - Reading the picture track files frame by frame
//
// Nothing in a package's XML says what is inside a JPEG 2000 frame. The CPL
// names a frame rate and an aspect, the MXF descriptor names a container size
// — and a frame encoded with the wrong profile, the wrong number of guard
// bits, a 4K stream missing its POC, or a budget overrun at 48 fps sails past
// every check that only reads XML. easyDCP opens the frames; so do we.
//
// Only markers are parsed (see `J2KCodestream`), so the cost is the read. Two
// depths, mirroring easyDCP's "JPEG 2000 Code Streams" and its "(probe only)"
// variant:
//
//   * `.probe`  — a handful of frames per track file: the first, the last and
//                 an even spread between. Seconds, even over a network, and it
//                 catches every encoder-setting defect, because an encoder
//                 writes the same headers on every frame.
//   * `.all`    — every frame. What catches a budget overrun on one hard
//                 frame in a 170 000-frame feature; costs a full read.

public enum J2KScanDepth: Sendable, Equatable {
    case none
    case probe(framesPerTrack: Int)
    case all

    public static let standardProbe = J2KScanDepth.probe(framesPerTrack: 10)
}

extension PackageContext {

    /// What the scan of one picture track file found.
    public struct PictureFact: Sendable, Equatable {
        /// One defect, folded across every frame it occurred on.
        public struct Occurrence: Sendable, Equatable {
            public var issue: J2KIssue
            public var frames: Int
            /// 0-based index of the first frame it was seen on.
            public var firstFrame: Int
        }

        public var assetID: UUID?
        public var relativePath: String
        /// The rate the byte budget is measured at: the CPL's FrameRate when it
        /// states one (stereoscopic: 48 for a 24 fps 3D track), else its
        /// EditRate. Nil when neither could be read.
        public var frameRate: Double?
        public var frameCount: Int = 0
        public var framesExamined: Int = 0
        public var sampled: Bool = false
        /// Why the frames could not be read at all — encrypted without a key,
        /// not an MXF, no picture frames. Nil when the scan ran.
        public var unreadable: String?
        public var occurrences: [Occurrence] = []

        // What the first readable frame declared, for cross-frame and
        // cross-reel consistency.
        public var profile: J2KCinemaProfile?
        public var width: Int = 0
        public var height: Int = 0
        public var levels: Int?
        public var guardBits: Int?
        /// Frames whose headers differ from the first frame's, by what.
        public var inconsistencies: [Occurrence] = []

        // Bytes, over the frames examined.
        public var totalBytes: Int = 0
        public var largestFrameBytes: Int = 0
        public var largestFrameIndex: Int = 0
        public var largestComponentBytes: Int = 0

        public var averageFrameBytes: Double {
            framesExamined == 0 ? 0 : Double(totalBytes) / Double(framesExamined)
        }
        /// Megabits per second at `frameRate`.
        public func megabitsPerSecond(bytes: Double) -> Double? {
            guard let frameRate, frameRate > 0 else { return nil }
            return bytes * 8 * frameRate / 1_000_000
        }
    }
}

/// Where a picture scan has got to, for a progress display. Set it around a
/// validation run (`PictureScanProgress.$current.withValue(...)`); the scan
/// calls it as it opens each track file and every few frames.
public final class PictureScanProgress: Sendable {
    /// `file` (its name) is `fileIndex` of `fileCount`; `frame` of `frames`
    /// frames to read in it have been read.
    public typealias Handler = @Sendable (_ file: String, _ fileIndex: Int, _ fileCount: Int,
                                          _ frame: Int, _ frames: Int) -> Void
    let handler: Handler

    public init(_ handler: @escaping Handler) { self.handler = handler }

    @TaskLocal public static var current: PictureScanProgress?
}

enum PictureEssenceScanner {

    /// Scans every picture track file the package ships, once each.
    static func scan(_ ctx: PackageContext, depth: J2KScanDepth) -> [PackageContext.PictureFact] {
        guard depth != .none else { return [] }
        var seen: Set<UUID> = []
        var tracks: [(asset: ParsedCPL.TrackAsset, id: UUID, url: URL, relativePath: String)] = []
        for cpl in ctx.cpls {
            for reel in cpl.reels {
                guard let asset = reel.picture, let id = asset.id, seen.insert(id).inserted,
                      let file = ctx.file(for: id) else { continue }
                tracks.append((asset, id, file.url, file.relativePath))
            }
        }
        var out: [PackageContext.PictureFact] = []
        for (index, track) in tracks.enumerated() {
            var fact = PackageContext.PictureFact(assetID: track.id, relativePath: track.relativePath)
            fact.frameRate = rate(track.asset.frameRateRaw)
                ?? track.asset.editRate.map { Double($0.num) / Double(max(1, $0.den)) }
            let progress = PictureScanProgress.current.map { reporter in
                { (frame: Int, frames: Int) in
                    reporter.handler(track.url.lastPathComponent, index, tracks.count, frame, frames)
                }
            }
            scan(track.url, into: &fact, depth: depth, keys: ctx.options.contentKeys, progress: progress)
            out.append(fact)
        }
        return out
    }

    /// "48 1" → 48.0; "24000 1001" → 23.976.
    static func rate(_ raw: String?) -> Double? {
        guard let raw else { return nil }
        let parts = raw.split(whereSeparator: { $0 == " " || $0 == "/" }).compactMap { Double($0) }
        guard let num = parts.first, num > 0 else { return nil }
        let den = parts.count > 1 && parts[1] > 0 ? parts[1] : 1
        return num / den
    }

    static func scan(_ url: URL, into fact: inout PackageContext.PictureFact,
                     depth: J2KScanDepth, keys: [Data],
                     progress: ((_ frame: Int, _ frames: Int) -> Void)? = nil) {
        progress?(0, 0)
        guard let opened = open(url, keys: keys) else {
            fact.unreadable = "The picture track file could not be read as frame-wrapped JPEG 2000 MXF."
            return
        }
        guard let reader = opened.reader else {
            fact.unreadable = opened.why
            return
        }
        guard let count = try? reader.frameCount(), count > 0 else {
            fact.unreadable = "The picture track file holds no JPEG 2000 frames."
            return
        }
        fact.frameCount = count
        let indices = frames(count: count, depth: depth)
        fact.sampled = indices.count < count

        var occurrences: [String: PackageContext.PictureFact.Occurrence] = [:]
        var order: [String] = []
        var drift: [String: PackageContext.PictureFact.Occurrence] = [:]
        var driftOrder: [String] = []

        func note(_ issue: J2KIssue, frame: Int,
                  in table: inout [String: PackageContext.PictureFact.Occurrence], order: inout [String]) {
            let key = "\(issue.family.rawValue)/\(issue.key)"
            if table[key] == nil {
                table[key] = .init(issue: issue, frames: 1, firstFrame: frame)
                order.append(key)
            } else {
                table[key]!.frames += 1
            }
        }

        progress?(0, indices.count)
        defer { progress?(indices.count, indices.count) }
        for (position, i) in indices.enumerated() {
            if position % 24 == 0 {
                // A cancelled QC stops reading the picture.
                if Task.isCancelled { break }
                progress?(position, indices.count)
            }
            // A frame that will not come out of the container is itself the
            // finding; carry on with the next one.
            let data: Data
            do {
                data = try autoreleasepool { try reader.codestream(at: i) }
            } catch {
                note(J2KIssue(.structure, "unreadable-frame", .error,
                              "A frame could not be read from the MXF: \(error.localizedDescription)"),
                     frame: i, in: &occurrences, order: &order)
                continue
            }
            let cs = J2KCodestream.parse(data)
            fact.framesExamined += 1
            fact.totalBytes += cs.length
            if cs.length > fact.largestFrameBytes {
                fact.largestFrameBytes = cs.length
                fact.largestFrameIndex = i
            }
            let parts = cs.tilePartSizes
            if parts.count >= 3 { fact.largestComponentBytes = max(fact.largestComponentBytes, parts[0 ..< 3].max() ?? 0) }

            for issue in J2KCinemaProfile.check(cs, fps: fact.frameRate) {
                note(issue, frame: i, in: &occurrences, order: &order)
            }

            // Consistency against the first frame that parsed.
            if let siz = cs.size {
                if fact.profile == nil {
                    fact.profile = J2KCinemaProfile.forImage(width: siz.width, height: siz.height)
                    fact.width = siz.width
                    fact.height = siz.height
                    fact.levels = cs.cod?.style.levels
                    fact.guardBits = cs.qcd?.guardBits
                } else {
                    if siz.width != fact.width || siz.height != fact.height {
                        note(J2KIssue(.coding, "drift-size", .error,
                                      "Frames change size within the track file (\(fact.width)×\(fact.height), then \(siz.width)×\(siz.height))."),
                             frame: i, in: &drift, order: &driftOrder)
                    }
                    if let l = cs.cod?.style.levels, let first = fact.levels, l != first {
                        note(J2KIssue(.coding, "drift-levels", .error,
                                      "Frames change their number of wavelet decomposition levels within the track file (\(first), then \(l))."),
                             frame: i, in: &drift, order: &driftOrder)
                    }
                    if let g = cs.qcd?.guardBits, let first = fact.guardBits, g != first {
                        note(J2KIssue(.coding, "drift-guard-bits", .error,
                                      "Frames change their number of guard bits within the track file (\(first), then \(g))."),
                             frame: i, in: &drift, order: &driftOrder)
                    }
                }
            }
        }
        fact.occurrences = order.compactMap { occurrences[$0] }
        fact.inconsistencies = driftOrder.compactMap { drift[$0] }
    }

    /// Which frames to read.
    static func frames(count: Int, depth: J2KScanDepth) -> [Int] {
        switch depth {
        case .none: return []
        case .all: return Array(0 ..< count)
        case .probe(let n):
            guard n > 0, count > n else { return Array(0 ..< count) }
            guard n > 1 else { return [count / 2] }
            // First, last, and an even spread between.
            let picks = (0 ..< n).map { Int((Double($0) * Double(count - 1) / Double(n - 1)).rounded()) }
            return Array(Set(picks)).sorted()
        }
    }

    /// The reader for a track file, with the content key that opens it when it
    /// is encrypted. `reader` nil + `why` = readable container, no way in.
    private static func open(_ url: URL, keys: [Data]) -> (reader: MXFPictureReader?, why: String?)? {
        guard let plain = try? MXFPictureReader(url: url), let count = try? plain.frameCount(), count > 0 else {
            return nil
        }
        do {
            _ = try plain.codestream(at: 0)
            // Readable without a key. Whether the bytes are a valid codestream
            // is the scan's question, not this one's.
            return (plain, nil)
        } catch {
            // Only an encrypted frame is worth retrying with keys; any other
            // failure is a defect of the file, reported frame by frame.
            guard error.localizedDescription.localizedCaseInsensitiveContains("encrypt") else {
                return (plain, nil)
            }
        }
        for key in keys {
            guard let keyed = try? MXFPictureReader(url: url, pictureKey: key),
                  let first = try? keyed.codestream(at: 0), first.starts(with: [0xFF, 0x4F]) else { continue }
            return (keyed, nil)
        }
        return (nil, keys.isEmpty
            ? "The picture is encrypted and no content key is loaded, so its frames were not checked."
            : "The picture is encrypted and none of the loaded content keys opens it, so its frames were not checked.")
    }
}
