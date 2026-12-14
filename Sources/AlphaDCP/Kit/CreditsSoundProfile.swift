import Foundation
import AVFoundation
import SoundAnalysis
import AlphaSubDCPRead

// MARK: - Credits detection: listening
//
// Credits play over music, and nobody speaks. That is not enough to find
// them — plenty of film is music without dialogue — but it separates the two
// things the picture cannot: text beside footage in the credits from a sign
// in the last scene, and a mid-credit scene from credits over images.
//
// Apple's built-in sound classifier (SoundAnalysis, `.version1`) scores
// "speech" and "music" for 1.5-second windows, on device, with no model to
// ship. Speech is listened for on the CENTRE channel — where cinema mixes put
// dialogue, so music in the surrounds cannot drown it — and music on the
// left/right pair. A stereo or mono package uses what it has.
//
// The sound only ever adjusts confidence and settles ambiguity. It never
// moves a marker: a frame is decided by the picture.

/// Speech and music over part of a composition, in composition seconds.
public struct CreditsSoundProfile: Sendable, Equatable {

    public struct Window: Sendable, Equatable {
        public var start: Double
        public var end: Double
        public var speech: Float
        public var music: Float

        public init(start: Double, end: Double, speech: Float, music: Float) {
            self.start = start
            self.end = end
            self.speech = speech
            self.music = music
        }
    }

    public var windows: [Window]

    public init(windows: [Window]) {
        self.windows = windows.sorted { $0.start < $1.start }
    }

    /// Mean scores of the windows around `seconds`, nil where nothing was heard.
    public func scores(at seconds: Double, halfWidth: Double = 0.5) -> (speech: Float, music: Float)? {
        let lo = seconds - halfWidth, hi = seconds + halfWidth
        // Windows are sorted by start: skip those that end before `lo`.
        var first = 0, last = windows.count
        while first < last {
            let mid = (first + last) / 2
            if windows[mid].start + 3 < lo { first = mid + 1 } else { last = mid }
        }
        var speech: Float = 0, music: Float = 0, n: Float = 0
        var i = first
        while i < windows.count, windows[i].start < hi {
            if windows[i].end > lo {
                speech += windows[i].speech
                music += windows[i].music
                n += 1
            }
            i += 1
        }
        return n > 0 ? (speech / n, music / n) : nil
    }

    public func merged(with other: CreditsSoundProfile) -> CreditsSoundProfile {
        CreditsSoundProfile(windows: windows + other.windows)
    }
}

public enum CreditsSoundAnalyzer {

    public static let speechLabel = "speech"
    public static let musicLabel = "music"

    /// Listen to `composition` over composition frames `range`.
    ///
    /// `composition` must already be playable — linked sound resolved through
    /// `DCPSourcePreview.playable` — because the extractor reads files. Nil
    /// when the composition carries no sound at all.
    public static func profile(of composition: DCPComposition, frames range: Range<Int>,
                               contentKeys: [UUID: Data],
                               isCancelled: @escaping @Sendable () -> Bool) throws -> CreditsSoundProfile? {
        guard composition.reels.contains(where: { $0.sound?.filePath != nil }) else { return nil }
        let window = composition.windowed(range)
        let offset = Double(range.lowerBound) / max(1, composition.editRate)

        let extractor = DCPMediaExtractor()
        extractor.contentKeys = contentKeys
        var centre: StreamClassifier?
        var sides: StreamClassifier?
        var setupFailure: Error?
        var position: AVAudioFramePosition = 0

        do {
            try extractor.streamDiscreteAudio(
                composition: window,
                onFormat: { _, rate, _ in
                    do {
                        centre = try StreamClassifier(sampleRate: rate, label: speechLabel)
                        sides = try StreamClassifier(sampleRate: rate, label: musicLabel)
                    } catch {
                        setupFailure = error
                        extractor.cancel()
                    }
                },
                chunk: { samples, frames, channels in
                    if isCancelled() { extractor.cancel(); return }
                    guard let centre, let sides else { return }
                    centre.analyze(samples, frames: frames, channels: channels, pick: .centre, at: position)
                    sides.analyze(samples, frames: frames, channels: channels, pick: .leftRight, at: position)
                    position += AVAudioFramePosition(frames)
                })
        } catch {
            if isCancelled() { throw CancellationError() }
            throw setupFailure ?? error
        }
        if isCancelled() { throw CancellationError() }
        if let setupFailure { throw setupFailure }
        guard let centre, let sides else { return nil }

        let speech = try centre.finish()
        let music = try sides.finish()
        // Both analyzers window the same stream the same way; pair them by
        // start time rather than by index, in case one dropped a window.
        var musicByStart: [Int: Float] = [:]
        for w in music { musicByStart[Int((w.start * 1000).rounded())] = w.score }
        return CreditsSoundProfile(windows: speech.map { w in
            CreditsSoundProfile.Window(start: w.start + offset, end: w.end + offset,
                                       speech: w.score,
                                       music: musicByStart[Int((w.start * 1000).rounded())] ?? 0)
        })
    }

    /// One mono stream through the classifier, keeping one label's score.
    final class StreamClassifier: NSObject, SNResultsObserving, @unchecked Sendable {
        enum Pick { case centre, leftRight }

        private let analyzer: SNAudioStreamAnalyzer
        private let format: AVAudioFormat
        private let label: String
        private let lock = NSLock()
        private var windows: [(start: Double, end: Double, score: Float)] = []
        private var failure: Error?

        init(sampleRate: Double, label: String) throws {
            guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else {
                throw CocoaError(.featureUnsupported)
            }
            self.format = format
            self.label = label
            self.analyzer = SNAudioStreamAnalyzer(format: format)
            super.init()
            let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
            request.windowDuration = CMTime(seconds: 1.5, preferredTimescale: 48_000)
            request.overlapFactor = 0.5
            try analyzer.add(request, withObserver: self)
        }

        func analyze(_ samples: UnsafeBufferPointer<Int16>, frames: Int, channels: Int,
                     pick: Pick, at position: AVAudioFramePosition) {
            guard frames > 0, channels > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
                  let out = buffer.floatChannelData?[0] else { return }
            buffer.frameLength = AVAudioFrameCount(frames)
            let scale: Float = 1 / 32768
            for f in 0..<frames {
                let base = f * channels
                switch pick {
                case .centre:
                    if channels >= 3 {
                        out[f] = Float(samples[base + 2]) * scale
                    } else {
                        var s: Float = 0
                        for c in 0..<channels { s += Float(samples[base + c]) }
                        out[f] = s * scale / Float(channels)
                    }
                case .leftRight:
                    out[f] = channels >= 2
                        ? (Float(samples[base]) + Float(samples[base + 1])) * scale / 2
                        : Float(samples[base]) * scale
                }
            }
            analyzer.analyze(buffer, atAudioFramePosition: position)
        }

        func finish() throws -> [(start: Double, end: Double, score: Float)] {
            analyzer.completeAnalysis()
            return try lock.withLock {
                if let failure { throw failure }
                return windows
            }
        }

        func request(_ request: SNRequest, didProduce result: SNResult) {
            guard let result = result as? SNClassificationResult else { return }
            let score = Float(result.classification(forIdentifier: label)?.confidence ?? 0)
            lock.withLock {
                windows.append((result.timeRange.start.seconds, result.timeRange.end.seconds, score))
            }
        }

        func request(_ request: SNRequest, didFailWithError error: Error) {
            lock.withLock { failure = error }
        }
    }
}
