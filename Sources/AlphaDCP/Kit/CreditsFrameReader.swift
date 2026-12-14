import Foundation
import AVFoundation
import CoreGraphics
import CoreMedia
import AlphaSubDCPRead
import AlphaSubDCPPlayback

// MARK: - Credits detection: reading the picture
//
// Detection measures what the DCP will contain, reel by reel, whatever each
// reel's picture is:
//
//   - a JPEG 2000 track file: one codestream per frame, decoded by Grok at a
//     reduced resolution (about 1000 pixels across), keeping only Y' — DCDM
//     luminance needs no colour conversion to be measured;
//   - a linked video, not yet encoded: read with AVFoundation, scaled down in
//     the decoder, the source's crop applied. The fit into the DCI container
//     only adds black bars, so it is left out rather than measured.
//
// Not DCPFrameSource, which playback uses: it hands back display-ready BGRA
// after a colour conversion, always converts linked video at full 2K, decodes
// at user-initiated priority and caches for scrubbing. A scan wants the
// opposite on every count, and running it through the player's source would
// also compete with the picture on screen.

/// Planes for composition frames — the one thing the analyzer needs from the
/// picture, so its tests can draw frames instead of decoding them.
public protocol CreditsFrameSource: Sendable {
    /// Planes for `frames`, in linear light, about 1000 pixels across. A frame
    /// that cannot be read is simply absent from the result.
    func planes(at frames: [Int], isCancelled: @escaping @Sendable () -> Bool) async throws -> [Int: LumaPlane]
    /// Reels that cannot be read at all, and why — reported with the result.
    var notes: [CreditsNote] { get }
}

/// Something the operator should know about a detection run.
public enum CreditsNote: Sendable, Equatable {
    public enum ReelIssue: Sendable, Equatable {
        case noPicture
        case sourceMissing
        case keyMissing
        case decoderMissing
        case unreadable(String)
    }
    /// A reel was left out of the scan.
    case reelSkipped(reel: Int, ReelIssue)
    /// The sound could not be listened to; the picture decided alone.
    case soundUnavailable(String?)
    /// No end credits were found in the scanned window.
    case noEndCredits
    /// No opening title credits were found in the scanned window.
    case noTitleCredits
    /// The credits run into the start of the widest window scanned, so they
    /// may begin earlier than proposed.
    case windowLimited
}

/// Which frames to read in one pass, per source.
public enum CreditsReadPlan {
    /// Intra-only video (ProRes, DNx, JPEG) can start anywhere for the price
    /// of one frame, so nearby frames are grouped into short bursts and the
    /// rest skipped — over a network volume that is the difference between
    /// reading a few thousand frames and reading the whole window. Long-GOP
    /// video would decode from a keyframe for every burst, so it is read in
    /// one pass instead.
    public static func ranges(for frames: [Int], intraOnly: Bool, mergeGap: Int = 8) -> [ClosedRange<Int>] {
        let sorted = Array(Set(frames)).sorted()
        guard let first = sorted.first, let last = sorted.last else { return [] }
        guard intraOnly else { return [first...last] }
        var result: [ClosedRange<Int>] = []
        var lo = first, hi = first
        for f in sorted.dropFirst() {
            if f - hi <= mergeGap { hi = f } else {
                result.append(lo...hi)
                lo = f; hi = f
            }
        }
        result.append(lo...hi)
        return result
    }

    /// Codecs whose every frame is a keyframe.
    static let intraOnlyCodecs: Set<FourCharCode> = [
        "apcn", "apch", "apcs", "apco", "ap4h", "ap4x",   // ProRes 422 / HQ / LT / Proxy / 4444 / XQ
        "AVdn", "AVdh",                                   // DNxHD / DNxHR
        "jpeg", "mjpa", "mjpb",                           // Motion JPEG
        "2vuy", "v210", "r408", "v408", "raw ",           // uncompressed
    ].reduce(into: Set<FourCharCode>()) { set, code in
        set.insert(code.utf8.reduce(0) { ($0 << 8) | FourCharCode($1) })
    }
}

/// The picture of every reel of one composition, for credits detection.
public final class CompositionPictureReader: CreditsFrameSource, @unchecked Sendable {

    enum ReelPicture {
        case trackFile(url: URL, key: Data?, entryPoint: Int)
        case linked(DCPPictureSource, entryPoint: Int)
        case none
    }

    public let notes: [CreditsNote]
    private let reels: [ReelPicture]
    private let reelDurations: [Int]
    private let rate: Int
    private let decoder: GrokDecoder
    private let targetWidth: Int
    private let maxConcurrentDecodes: Int

    /// As many decodes at once as the machine has cores, less four kept for
    /// the player, the interface and the measuring that follows each decode —
    /// and never fewer than three. It was a flat three: on a fourteen-core Mac
    /// the detector sat at a quarter of the machine with the operator watching
    /// a progress bar, which is the one time nothing else needs the cores.
    public static var defaultConcurrentDecodes: Int {
        max(3, ProcessInfo.processInfo.activeProcessorCount - 4)
    }

    private let lock = NSLock()
    private var trackFiles: [Int: MXFPictureReader] = [:]
    private var reduceLevels: [Int: Int] = [:]
    private var linked: [Int: LinkedLumaReader] = [:]

    /// - Parameters:
    ///   - decoder: `.utility` by default: detection is background work and
    ///     must not take the performance cores from playback.
    ///   - maxConcurrentDecodes: Grok is one process per frame; see
    ///     `defaultConcurrentDecodes`.
    public init(composition: DCPComposition,
                pictureSources: [DCPPictureSource],
                contentKeys: [UUID: Data],
                decoder: GrokDecoder = GrokDecoder(qualityOfService: .utility, threadCount: 1),
                targetWidth: Int = 1024,
                maxConcurrentDecodes: Int = CompositionPictureReader.defaultConcurrentDecodes) {
        var reels: [ReelPicture] = []
        var notes: [CreditsNote] = []
        for (index, reel) in composition.reels.enumerated() {
            if let sourceID = reel.pictureSourceID {
                if let source = pictureSources.first(where: { $0.id == sourceID }) {
                    reels.append(.linked(source, entryPoint: reel.picture?.entryPoint ?? 0))
                } else {
                    reels.append(.none)
                    notes.append(.reelSkipped(reel: index + 1, .sourceMissing))
                }
                continue
            }
            guard let picture = reel.picture, let path = picture.filePath, !path.isEmpty else {
                reels.append(.none)
                notes.append(.reelSkipped(reel: index + 1, .noPicture))
                continue
            }
            if let keyID = picture.keyID, contentKeys[keyID] == nil {
                reels.append(.none)
                notes.append(.reelSkipped(reel: index + 1, .keyMissing))
                continue
            }
            guard decoder.isAvailable else {
                reels.append(.none)
                notes.append(.reelSkipped(reel: index + 1, .decoderMissing))
                continue
            }
            reels.append(.trackFile(url: URL(fileURLWithPath: path),
                                    key: picture.keyID.flatMap { contentKeys[$0] },
                                    entryPoint: picture.entryPoint))
        }
        self.reels = reels
        self.notes = notes
        self.reelDurations = composition.reels.map(\.durationEditUnits)
        self.rate = max(1, Int(composition.editRate.rounded()))
        self.decoder = decoder
        self.targetWidth = targetWidth
        self.maxConcurrentDecodes = max(1, maxConcurrentDecodes)
    }

    public func planes(at frames: [Int], isCancelled: @escaping @Sendable () -> Bool) async throws -> [Int: LumaPlane] {
        var byReel: [Int: [(frame: Int, local: Int)]] = [:]
        for frame in Set(frames).sorted() {
            guard let place = CreditsTimebase.locate(frame, reelDurations: reelDurations) else { continue }
            byReel[place.reel, default: []].append((frame, place.offset))
        }
        var result: [Int: LumaPlane] = [:]
        for (reel, items) in byReel.sorted(by: { $0.key < $1.key }) {
            if isCancelled() { throw CancellationError() }
            switch reels[reel] {
            case .trackFile(let url, let key, let entryPoint):
                let planes = try await trackFilePlanes(reel: reel, url: url, key: key,
                                                       items: items.map { ($0.frame, entryPoint + $0.local) },
                                                       isCancelled: isCancelled)
                result.merge(planes) { a, _ in a }
            case .linked(let source, let entryPoint):
                let reader = try linkedReader(reel: reel, source: source)
                let planes = try reader.planes(items.map { ($0.frame, entryPoint + $0.local) },
                                               isCancelled: isCancelled)
                result.merge(planes) { a, _ in a }
            case .none:
                continue
            }
        }
        return result
    }

    // MARK: Track files

    private func trackFilePlanes(reel: Int, url: URL, key: Data?,
                                 items: [(frame: Int, fileFrame: Int)],
                                 isCancelled: @escaping @Sendable () -> Bool) async throws -> [Int: LumaPlane] {
        // Codestreams are read one at a time — the reader owns one file
        // handle — and decoded several at once.
        let (codestreams, reduce): ([(Int, Data)], Int) = try lock.withLock {
            let reader: MXFPictureReader
            if let open = trackFiles[reel] {
                reader = open
            } else {
                reader = try MXFPictureReader(url: url, pictureKey: key)
                trackFiles[reel] = reader
            }
            let count = (try? reader.frameCount()) ?? .max
            var streams: [(Int, Data)] = []
            for item in items where item.fileFrame < count {
                if let data = try? reader.codestream(at: item.fileFrame) { streams.append((item.frame, data)) }
            }
            if reduceLevels[reel] == nil, let first = streams.first,
               let info = try? J2KCodestreamInfo(codestream: first.1) {
                var r = 0
                while (info.width >> r) > targetWidth + targetWidth / 4, r < 3 { r += 1 }
                reduceLevels[reel] = r
            }
            return (streams, reduceLevels[reel] ?? 1)
        }

        let decoder = self.decoder
        var result: [Int: LumaPlane] = [:]
        try await withThrowingTaskGroup(of: (Int, LumaPlane?).self) { group in
            var next = 0
            func add() {
                let (frame, data) = codestreams[next]
                next += 1
                group.addTask {
                    let plane: LumaPlane? = autoreleasepool {
                        guard let decoded = try? decoder.decodeToPlanar(data, reduce: reduce) else { return nil }
                        let info = decoded.info
                        return LumaPlane.fromPlanar16(decoded.planarData, width: info.width, height: info.height,
                                                      component: min(1, info.componentCount - 1),
                                                      precision: info.precision, transfer: .dcdm)
                    }
                    return (frame, plane)
                }
            }
            for _ in 0..<min(maxConcurrentDecodes, codestreams.count) { add() }
            while let (frame, plane) = try await group.next() {
                if let plane { result[frame] = plane }
                if isCancelled() { group.cancelAll(); throw CancellationError() }
                if next < codestreams.count { add() }
            }
        }
        return result
    }

    // MARK: Linked video

    private func linkedReader(reel: Int, source: DCPPictureSource) throws -> LinkedLumaReader {
        try lock.withLock {
            if let open = linked[reel] { return open }
            // One reader per SOURCE would be enough, but reels are few and a
            // per-reel reader keeps each one's position its own.
            let reader = try LinkedLumaReader(source: source, rate: rate, targetWidth: targetWidth)
            linked[reel] = reader
            return reader
        }
    }
}

/// Luma planes straight from a linked video, scaled in the decoder.
final class LinkedLumaReader {

    private let name: String
    private let asset: AVURLAsset
    private let track: AVAssetTrack
    private let sourceFPS: Double
    private let targetFPS: Double
    private let rateHandling: DCPPictureSource.RateHandling
    private let size: (width: Int, height: Int)
    private let crop: CGRect
    let intraOnly: Bool

    init(source: DCPPictureSource, rate: Int, targetWidth: Int) throws {
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw DCPLinkedPictureProvider.ProviderError.offline(source.name, source.path)
        }
        let asset = AVURLAsset(url: URL(fileURLWithPath: source.path))
        guard let track = asset.tracks(withMediaType: .video).first else {
            throw DCPLinkedPictureProvider.ProviderError.noVideoTrack(source.name)
        }
        self.name = source.name
        self.asset = asset
        self.track = track
        let nominal = Double(track.nominalFrameRate)
        self.sourceFPS = nominal > 0 ? nominal : source.sourceFrameRate
        self.targetFPS = Double(rate)
        self.rateHandling = source.rateHandling

        let natural = track.naturalSize
        let sourceW = max(1, Double(abs(natural.width) > 0 ? abs(natural.width) : CGFloat(source.sourceWidth)))
        let sourceH = max(1, Double(abs(natural.height) > 0 ? abs(natural.height) : CGFloat(source.sourceHeight)))
        let cropRect = source.crop?.rect ?? CGRect(x: 0, y: 0, width: sourceW, height: sourceH)
        // Scaled so the CROP comes out about `targetWidth` across.
        let scale = min(1, Double(targetWidth) / max(1, Double(cropRect.width)))
        let even = { (v: Double) in max(2, Int(v.rounded()) & ~1) }
        self.size = (even(sourceW * scale), even(sourceH * scale))
        let sx = Double(size.width) / sourceW, sy = Double(size.height) / sourceH
        self.crop = CGRect(x: cropRect.minX * sx, y: cropRect.minY * sy,
                           width: cropRect.width * sx, height: cropRect.height * sy)

        let subtype = (track.formatDescriptions.first).map {
            CMFormatDescriptionGetMediaSubType($0 as! CMFormatDescription)
        }
        self.intraOnly = subtype.map { CreditsReadPlan.intraOnlyCodecs.contains($0) } ?? false
    }

    /// Planes for `items`, keyed by composition frame. `fileFrame` is the
    /// frame at the composition's rate from the start of the video.
    func planes(_ items: [(frame: Int, fileFrame: Int)],
                isCancelled: () -> Bool) throws -> [Int: LumaPlane] {
        var wantedBySource: [Int: [Int]] = [:]
        for item in items {
            let s = DCPPictureSource.sourceFrame(forOutputFrame: item.fileFrame, targetFPS: targetFPS,
                                                 sourceFPS: sourceFPS, rateHandling: rateHandling)
            wantedBySource[s, default: []].append(item.frame)
        }
        var bySource: [Int: LumaPlane] = [:]
        for range in CreditsReadPlan.ranges(for: Array(wantedBySource.keys), intraOnly: intraOnly) {
            if isCancelled() { throw CancellationError() }
            try read(range, wanted: Set(wantedBySource.keys), into: &bySource)
        }
        var result: [Int: LumaPlane] = [:]
        for (sourceFrame, frames) in wantedBySource {
            guard let plane = bySource[sourceFrame] else { continue }
            for frame in frames { result[frame] = plane }
        }
        return result
    }

    private func read(_ range: ClosedRange<Int>, wanted: Set<Int>, into planes: inout [Int: LumaPlane]) throws {
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) }
        catch { throw DCPLinkedPictureProvider.ProviderError.readFailed(name, error.localizedDescription) }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: size.width,
            kCVPixelBufferHeightKey as String: size.height,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw DCPLinkedPictureProvider.ProviderError.readFailed(name, "track output rejected")
        }
        reader.add(output)
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: Double(range.lowerBound) / sourceFPS, preferredTimescale: 600_000),
            end: CMTime(seconds: (Double(range.upperBound) + 0.5) / sourceFPS, preferredTimescale: 600_000))
        guard reader.startReading() else {
            throw DCPLinkedPictureProvider.ProviderError.readFailed(
                name, reader.error?.localizedDescription ?? "startReading failed")
        }
        defer { reader.cancelReading() }

        while true {
            // One pool per frame: a background loop never drains its own, and
            // decode buffers pile up until the decoder refuses (the ProRes
            // "Cannot Decode" after ~1,950 frames, 2026-09-10).
            let more: Bool = autoreleasepool {
                guard let sample = output.copyNextSampleBuffer() else { return false }
                let number = Int((CMSampleBufferGetPresentationTimeStamp(sample).seconds * sourceFPS).rounded())
                guard wanted.contains(number), planes[number] == nil,
                      let buffer = CMSampleBufferGetImageBuffer(sample) else { return number <= range.upperBound }
                CVPixelBufferLockBaseAddress(buffer, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
                if let base = CVPixelBufferGetBaseAddress(buffer) {
                    planes[number] = LumaPlane.fromBGRA(
                        base, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
                        bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), region: crop, transfer: .video)
                }
                return number < range.upperBound
            }
            if !more { break }
        }
        if reader.status == .failed, let error = reader.error {
            throw DCPLinkedPictureProvider.ProviderError.readFailed(name, error.localizedDescription)
        }
    }
}
