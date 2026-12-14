import Foundation
import AVFoundation
import os
import AlphaSubJ2K
import AlphaSubColor
import AlphaSubDCPPlayback

// MARK: - Playing a linked video before export
//
// A reel whose picture is a linked video has no JPEG 2000 track file until the
// DCP is exported (DCPSourceMaterializer). This is its picture for playback in
// the meantime: frames read straight from the video with AVFoundation and put
// through the export's own converter (DCDMFrameConverter) — the same crop, the
// same fit into the DCI container, the same colour space and white-point
// adaptation — so what plays is what the export will encode, less the
// compression. Nothing is written.
//
// Previewed at 2K whatever the container: a 4K frame is four times the pixels
// to convert for a picture the viewer shows smaller anyway, which is the same
// trade the JPEG 2000 path makes with its reduced decode. Aspect, crop and
// colour are identical; only the pixel count differs.
//
// Reads are sequential when they can be. Playback asks for frames in order,
// a few at once from parallel decode workers, so requests arrive nearly in
// order: a short forward gap is read through (the frames passed on the way are
// kept, converted, for the requests about to arrive), a frame just behind comes
// from the recent frames, and anything else — a scrub, a jump — reopens the
// reader at that frame. The converter reuses its buffers between calls, so
// reads and conversions run one at a time, on the provider's own serial queue.
//
// Never on Swift's cooperative pool: AVAssetReader blocks, and it has been
// seen to block for good (copyNextSampleBuffer waiting on a decoder that never
// answers, 2026-11-05). With a lock held there, every parallel decode worker
// parked a cooperative thread behind it until the pool ran out, and nothing
// async in the app ran again: no subtitle import, no save, no QC. So the reads
// happen on a dispatch queue the async side only awaits, and a read that takes
// longer than `stallTimeout` is cancelled and the reader reopened next time.

public final class DCPLinkedPictureProvider: DCPPlanarPictureProvider, @unchecked Sendable {

    public enum ProviderError: LocalizedError {
        case notADCIRate(String, Int)
        case offline(String, String)
        case noVideoTrack(String)
        case readFailed(String, String)
        case pastTheEnd(String, Int)

        public var errorDescription: String? {
            switch self {
            case .notADCIRate(let name, let rate):
                let rateText = "\(rate)"
                return String(localized: "“\(name)” can't be played at \(rateText) fps: it isn't a DCI frame rate.")
            case .offline(let name, let path):
                return String(localized: "“\(name)” is offline: \(path) can't be reached. Mount its volume, or relink it in Assets.")
            case .noVideoTrack(let name):
                return String(localized: "“\(name)” has no video track to play.")
            case .readFailed(let name, let reason):
                return String(localized: "“\(name)” could not be read: \(reason)")
            case .pastTheEnd(let name, let frame):
                let frameText = "\(frame)"
                return String(localized: "“\(name)” ends before frame \(frameText).")
            }
        }
    }

    /// Frames available at the composition's rate, from the start of the video.
    public let frameCount: Int

    private let name: String
    private let asset: AVURLAsset
    private let track: AVAssetTrack
    private let sourceFPS: Double
    private let targetFPS: Double
    private let conform: Bool
    private let converter: DCDMFrameConverter
    private let size: (width: Int, height: Int)
    private let precision: Int

    private let queue = DispatchQueue(label: "be.cobaltfilms.alphadcp.linked-picture", qos: .userInitiated)
    private var reader: AVAssetReader?
    private var output: AVAssetReaderTrackOutput?
    /// The source frame the open reader returns next, and where it was opened.
    private var nextSourceFrame = 0
    private var openedAt = 0
    /// Recently converted frames, by source frame, oldest first.
    private var recent: [Int: Data] = [:]
    private var recentOrder: [Int] = []
    /// About a second of 2K planes (~10 MB each).
    static let recentLimit = 24
    /// How far ahead of the reader a request may be and still be read through
    /// rather than reopened at.
    static let readThrough = 24
    /// A frame not out of the decoder after this long is taken as a stall.
    /// Long-GOP seeks take a second or two at worst.
    static let stallTimeout: TimeInterval = 10

    /// The picture of `source` for a composition at `rate` fps.
    public init(source: DCPPictureSource, rate: Int) throws {
        guard let profile = source.profile(rate: rate) else {
            throw ProviderError.notADCIRate(source.name, rate)
        }
        // A master on a network volume that isn't mounted would otherwise
        // read as a movie with no picture in it.
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw ProviderError.offline(source.name, source.path)
        }
        let asset = AVURLAsset(url: URL(fileURLWithPath: source.path))
        guard let track = asset.tracks(withMediaType: .video).first else {
            throw ProviderError.noVideoTrack(source.name)
        }
        let preview = DCIProfile(container: .k2, aspect: profile.aspect,
                                 frameRate: profile.frameRate, bitDepth: profile.bitDepth)
        self.name = source.name
        self.asset = asset
        self.track = track
        let nominal = Double(track.nominalFrameRate)
        self.sourceFPS = nominal > 0 ? nominal : source.sourceFrameRate
        self.targetFPS = Double(rate)
        self.conform = source.rateHandling == .conform
        self.frameCount = source.frameCount(atRate: rate)
        self.converter = DCDMFrameConverter(profile: preview,
                                            sourceSpace: source.colorSpace,
                                            adaptation: source.adaptation,
                                            sourceCrop: source.crop?.rect)
        self.size = preview.size
        self.precision = preview.bitDepth
    }

    deinit { reader?.cancelReading() }

    public func planarFrame(at index: Int) async throws -> DCPPlanarFrame {
        let planes: Data = try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                continuation.resume(with: Result { try planar(atSourceFrame: sourceFrame(for: index)) })
            }
        }
        return DCPPlanarFrame(width: size.width, height: size.height,
                              precision: precision, planarData: planes)
    }

    /// The source frame shown at output frame `index` — see
    /// `DCPPictureSource.sourceFrame(forOutputFrame:…)`, which credits
    /// detection shares so it measures the frame playback shows.
    func sourceFrame(for index: Int) -> Int {
        DCPPictureSource.sourceFrame(forOutputFrame: index, targetFPS: targetFPS, sourceFPS: sourceFPS,
                                     rateHandling: conform ? .conform : .resample)
    }

    // MARK: Reading

    private func planar(atSourceFrame frame: Int) throws -> Data {
        if let hit = recent[frame] { return hit }
        if reader == nil || frame < nextSourceFrame || frame - nextSourceFrame > Self.readThrough {
            try open(at: frame)
        }
        while true {
            // One autorelease pool per frame: a background loop never drains
            // one of its own, and decode buffers pile up until the decoder
            // refuses (the 1,950-frame "Cannot Decode", 2026-09-10).
            let read: (number: Int, planes: Data?)? = try autoreleasepool {
                guard let sample = try nextSample() else { return nil }
                let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
                let number = Int((pts * sourceFPS).rounded())
                // A frame before where the reader was opened (it starts at the
                // sample holding the seek time) is passed over unconverted.
                guard number >= openedAt, let buffer = CMSampleBufferGetImageBuffer(sample) else {
                    return (number, nil)
                }
                return (number, try converter.planarFrame(from: buffer))
            }
            guard let read else {
                if reader?.status == .failed, let failure = reader?.error {
                    reader = nil
                    output = nil
                    throw ProviderError.readFailed(name, failure.localizedDescription)
                }
                throw ProviderError.pastTheEnd(name, frame)
            }
            nextSourceFrame = read.number + 1
            if let planes = read.planes { remember(read.number, planes) }
            if read.number >= frame {
                // A gap in the file's timing: show the nearest frame after it.
                return recent[frame] ?? read.planes ?? Data()
            }
        }
    }

    /// The reader's next sample, or a throw when the decoder stalls: a
    /// watchdog cancels the reader, which makes the blocked copy return.
    private func nextSample() throws -> CMSampleBuffer? {
        guard let reader, let output else { return nil }
        let stalled = OSAllocatedUnfairLock(initialState: false)
        let watchdog = DispatchWorkItem {
            stalled.withLock { $0 = true }
            reader.cancelReading()
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.stallTimeout, execute: watchdog)
        let sample = output.copyNextSampleBuffer()
        watchdog.cancel()
        if stalled.withLock({ $0 }) {
            self.reader = nil
            self.output = nil
            throw ProviderError.readFailed(name, String(localized: "the video decoder stopped responding."))
        }
        return sample
    }

    private func open(at frame: Int) throws {
        reader?.cancelReading()
        reader = nil
        output = nil
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) }
        catch { throw ProviderError.readFailed(name, error.localizedDescription) }
        // 16-bit RGBA out of the decoder, as the transcoder reads it: a 10- or
        // 12-bit master keeps its depth all the way to the planes.
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_64RGBALE,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw ProviderError.readFailed(name, String(localized: "The video format can't be read at 16 bits."))
        }
        reader.add(output)
        if frame > 0 {
            reader.timeRange = CMTimeRange(start: CMTime(seconds: Double(frame) / sourceFPS,
                                                         preferredTimescale: 600_000),
                                           duration: .positiveInfinity)
        }
        guard reader.startReading() else {
            throw ProviderError.readFailed(name, reader.error?.localizedDescription
                                           ?? String(localized: "unknown error"))
        }
        self.reader = reader
        self.output = output
        nextSourceFrame = frame
        openedAt = frame
    }

    private func remember(_ frame: Int, _ planes: Data) {
        if recent[frame] == nil { recentOrder.append(frame) }
        recent[frame] = planes
        while recentOrder.count > Self.recentLimit {
            recent[recentOrder.removeFirst()] = nil
        }
    }
}
