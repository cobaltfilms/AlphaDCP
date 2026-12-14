import Foundation
import CoreGraphics
import AlphaSubDCPNaming

// MARK: - Credits detection: the run
//
// Measures the head and tail windows of a composition, hands the samples to
// CreditsDetector, and settles each marker on one frame by decoding every
// frame around its edge. Knows nothing about where the frames or the sound
// come from: a `CreditsFrameSource` and an optional sound provider are passed
// in, which is what lets the whole run be tested with drawn frames.
//
// Cost, for the default 15-minute tail at 24 fps: about 3,600 small decodes
// for the samples (two frames each, every half second), a few dozen for the
// matte, and roughly 40 per marker for refinement.

/// What to detect, and how far to look.
public struct CreditsDetectionRequest: Sendable, Equatable {
    public var options: CreditsDetectionOptions
    /// The tail window is at least this long…
    public var tailMinutes: Double
    /// …and at least this share of the composition.
    public var tailFraction: Double = 0.2
    /// Credits that reach the start of the window widen it by
    /// `extendMinutes` at a time, up to this share of the composition.
    public var maxTailFraction: Double = 0.4
    public var extendMinutes: Double = 10
    /// The head window, for title credits.
    public var headMinutes: Double
    /// Seconds between samples.
    public var sampleInterval: Double = 0.5
    /// Frames between the two frames of a sample, to measure motion.
    public var pairGap: Int = 4
    public var tuning: CreditsTuning = .default

    public init(options: CreditsDetectionOptions, tailMinutes: Double = 15, headMinutes: Double = 10) {
        self.options = options
        self.tailMinutes = tailMinutes
        self.headMinutes = headMinutes
    }
}

public struct CreditsProgress: Sendable, Equatable {
    public enum Stage: Sendable, Equatable { case endCredits, titleCredits, refining }
    public var stage: Stage
    /// Of the whole run, 0…1.
    public var fraction: Double
}

public struct CreditsDetectionResult: Sendable, Equatable {
    public var proposals: [CreditsProposal]
    public var notes: [CreditsNote]
    /// Whether the sound took part.
    public var usedSound: Bool
}

public struct CreditsAnalyzer: Sendable {
    public typealias SoundProvider = @Sendable (Range<Int>) async throws -> CreditsSoundProfile?

    let source: any CreditsFrameSource
    let textFinder: any CreditsTextFinder
    let sound: SoundProvider?
    let reelDurations: [Int]
    let fps: Double

    public init(source: any CreditsFrameSource,
                textFinder: any CreditsTextFinder = LayeredCreditsTextFinder(),
                sound: SoundProvider? = nil,
                reelDurations: [Int],
                fps: Double) {
        self.source = source
        self.textFinder = textFinder
        self.sound = sound
        self.reelDurations = reelDurations
        self.fps = max(1, fps)
    }

    /// Samples are measured on planes no wider than this.
    static let analysisWidth = 700
    /// Largest vertical shift searched between two frames of a pair, in
    /// analysis-plane pixels — a fast roll at the default pair gap.
    static let maxShift = 24

    public func run(_ request: CreditsDetectionRequest,
                    progress: @escaping @Sendable (CreditsProgress) -> Void = { _ in },
                    isCancelled: @escaping @Sendable () -> Bool = { false }) async throws -> CreditsDetectionResult {
        let total = reelDurations.reduce(0, +)
        var notes = source.notes
        guard total > 0, !request.options.isEmpty else {
            return CreditsDetectionResult(proposals: [], notes: notes, usedSound: false)
        }
        let tuning = request.tuning
        let stride = max(1, Int((request.sampleInterval * fps).rounded()))
        let wantsEnd = request.options.needsEndCredits
        let wantsTitle = request.options.contains(.titleCredits)
        // Rough weights of each stage in the progress bar.
        let endShare = wantsEnd ? (wantsTitle ? 0.6 : 0.8) : 0
        let titleShare = wantsTitle ? (wantsEnd ? 0.2 : 0.8) : 0

        var boundaries: [CreditsBoundary] = []
        var areas: [DCPMarkerLabel: CGRect] = [:]
        var usedSound = false
        var soundFailed = false

        func listen(_ range: Range<Int>) async -> CreditsSoundProfile? {
            guard let sound, !soundFailed else { return nil }
            do {
                let profile = try await sound(range)
                if profile != nil { usedSound = true }
                return profile
            } catch {
                soundFailed = true
                notes.append(.soundUnavailable(isCancelled() ? nil : error.localizedDescription))
                return nil
            }
        }

        // MARK: End credits
        if wantsEnd {
            var length = min(total, max(Int(request.tailMinutes * 60 * fps),
                                        Int(request.tailFraction * Double(total))))
            let maxLength = min(total, max(length, Int(request.maxTailFraction * Double(total))))
            var range = (total - length)..<total
            let active = try await activeArea(range, isCancelled: isCancelled)
            var samples = try await measure(range, active: active, stride: stride, request: request,
                                            isCancelled: isCancelled) { f in
                progress(CreditsProgress(stage: .endCredits, fraction: f * endShare * 0.8))
            }
            var profile = await listen(range)
            attach(profile, to: &samples)

            var block: EndCreditsBlock?
            var kinds: [CreditsSampleKind] = []
            while true {
                kinds = CreditsDetector.classify(samples, fps: fps, tuning: tuning)
                block = CreditsDetector.endCreditsBlock(samples, kinds: kinds, fps: fps, tuning: tuning)
                guard let found = block, found.reachesWindowStart, range.lowerBound > 0 else { break }
                guard length < maxLength else { notes.append(.windowLimited); break }
                // The credits may start before the window: widen it and
                // measure only what is new.
                length = min(maxLength, length + Int(request.extendMinutes * 60 * fps))
                let extra = (total - length)..<range.lowerBound
                var more = try await measure(extra, active: active, stride: stride, request: request,
                                             isCancelled: isCancelled) { _ in }
                if let heard = await listen(extra) {
                    profile = profile.map { $0.merged(with: heard) } ?? heard
                }
                attach(profile, to: &more)
                samples = more + samples
                range = extra.lowerBound..<total
            }
            if let block {
                let found = CreditsDetector.endBoundaries(block, samples: samples, kinds: kinds,
                                                          fps: fps, tuning: tuning)
                boundaries += found
                for b in found { areas[b.label] = active }
            } else {
                notes.append(.noEndCredits)
            }
            progress(CreditsProgress(stage: .endCredits, fraction: endShare))
        }

        // MARK: Title credits
        if wantsTitle {
            let head = 0..<min(total, Int(request.headMinutes * 60 * fps))
            let active = try await activeArea(head, isCancelled: isCancelled)
            let samples = try await measure(head, active: active, stride: stride, request: request,
                                            isCancelled: isCancelled) { f in
                progress(CreditsProgress(stage: .titleCredits, fraction: endShare + f * titleShare))
            }
            let kinds = CreditsDetector.classify(samples, fps: fps, tuning: tuning)
            // Read each candidate once, on its middle sample: the words are
            // what tell a credit from a lamp Vision boxed as text, and from a
            // paragraph of prose that belongs to the film.
            let candidates = CreditsDetector.titleCandidates(samples, kinds: kinds, fps: fps, tuning: tuning)
            let middles = candidates.map { samples[($0.samples.lowerBound + $0.samples.upperBound - 1) / 2].frame }
            let planes = try await source.planes(at: middles, isCancelled: isCancelled)
            var readings: [Int: CreditsTextReading] = [:]
            for (span, frame) in zip(candidates, middles) {
                if isCancelled() { throw CancellationError() }
                guard let plane = planes[frame] else { continue }
                readings[span.samples.lowerBound] = CreditsTextReading(lines: textFinder.recognizedText(in: plane))
            }
            let found = CreditsDetector.titleBoundaries(samples, kinds: kinds, readings: readings,
                                                        fps: fps, tuning: tuning)
            if found.isEmpty { notes.append(.noTitleCredits) }
            boundaries += found
            for b in found { areas[b.label] = active }
        }

        // MARK: Refinement
        // Every edge a requested marker needs — including the partner a
        // borrowed marker takes its frame from.
        let requested = Set(request.options.labels)
        let partners = Set(boundaries.filter { requested.contains($0.label) }.compactMap(\.sameAs))
        let toRefine = boundaries.filter { $0.sameAs == nil && (requested.contains($0.label) || partners.contains($0.label)) }
        var refinements: [DCPMarkerLabel: CreditsRefinement] = [:]
        var thumbnails: [Int: LumaPlane] = [:]
        let base = endShare + titleShare
        for (index, boundary) in toRefine.enumerated() {
            if isCancelled() { throw CancellationError() }
            let range = boundary.searchRange(stride: stride, tuning: tuning)
            let planes = try await source.planes(at: Array(range), isCancelled: isCancelled)
            let ordered = planes.sorted { $0.key < $1.key }.map { (frame: $0.key, plane: $0.value) }
            let dense = denseFrames(ordered, active: areas[boundary.label] ?? CGRect(x: 0, y: 0, width: 1, height: 1),
                                    tuning: tuning)
            let settled = CreditsDetector.refine(boundary, dense: dense, tuning: tuning)
            refinements[boundary.label] = settled
            if let plane = planes[settled.frame] {
                thumbnails[settled.frame] = plane.downsampled(by: max(1, plane.width / 256))
            }
            progress(CreditsProgress(stage: .refining,
                                     fraction: base + (1 - base) * Double(index + 1) / Double(toRefine.count)))
        }

        let proposals = CreditsDetector.proposals(for: boundaries, refinements: refinements,
                                                  options: request.options,
                                                  reelDurations: reelDurations, thumbnails: thumbnails)
        progress(CreditsProgress(stage: .refining, fraction: 1))
        return CreditsDetectionResult(proposals: proposals, notes: notes, usedSound: usedSound)
    }

    // MARK: Measuring

    /// The picture's matte, from frames spread over the whole window.
    func activeArea(_ range: Range<Int>, isCancelled: @escaping @Sendable () -> Bool) async throws -> CGRect {
        let count = 40
        let step = max(1, range.count / count)
        let frames = Array(Swift.stride(from: range.lowerBound, to: range.upperBound, by: step))
        let planes = try await source.planes(at: frames, isCancelled: isCancelled)
        let analysis = planes.values.map(Self.analysisPlane)
        guard let first = analysis.first else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        return CreditsFeatureExtractor.activeArea(of: analysis.filter {
            $0.width == first.width && $0.height == first.height
        })
    }

    /// One sample every `stride` frames across `range`, in batches so progress
    /// and cancellation are serviced while a feature's worth is read.
    func measure(_ range: Range<Int>, active: CGRect, stride: Int, request: CreditsDetectionRequest,
                 isCancelled: @escaping @Sendable () -> Bool,
                 progress: (Double) -> Void) async throws -> [CreditsSample] {
        let gap = max(1, request.pairGap)
        let starts = Array(Swift.stride(from: range.lowerBound, to: max(range.lowerBound, range.upperBound - gap),
                                        by: stride))
        var samples: [CreditsSample] = []
        samples.reserveCapacity(starts.count)
        let batch = 24
        var done = 0
        while done < starts.count {
            if isCancelled() { throw CancellationError() }
            let chunk = starts[done..<min(starts.count, done + batch)]
            let planes = try await source.planes(at: chunk.flatMap { [$0, $0 + gap] }, isCancelled: isCancelled)
            // Measured on every core. Each sample is its own two frames and
            // nothing else — a downsample, two profiles and a text search —
            // and they were taken one after another on a single thread while
            // the decoder that feeds them ran three at a time: on a feature's
            // tail that is three thousand text searches in a row, and the run
            // spent its minutes here rather than in the decode.
            let frames = Array(chunk)
            let tuning = request.tuning
            var measured = [CreditsSample?](repeating: nil, count: frames.count)
            measured.withUnsafeMutableBufferPointer { buffer in
                nonisolated(unsafe) let slots = buffer
                DispatchQueue.concurrentPerform(iterations: frames.count) { index in
                    let frame = frames[index]
                    guard let a = planes[frame], let b = planes[frame + gap] else { return }
                    slots[index] = sample(frame: frame, a, b, gap: gap, active: active, tuning: tuning)
                }
            }
            samples.append(contentsOf: measured.compactMap { $0 })
            done += chunk.count
            progress(Double(done) / Double(max(1, starts.count)))
        }
        return samples
    }

    func sample(frame: Int, _ a: LumaPlane, _ b: LumaPlane, gap: Int, active: CGRect,
                tuning: CreditsTuning) -> CreditsSample {
        let pa = Self.analysisPlane(a), pb = Self.analysisPlane(b)
        let rows = CreditsFeatureExtractor.shift(from: CreditsFeatureExtractor.rowProfile(pa, active: active),
                                                 to: CreditsFeatureExtractor.rowProfile(pb, active: active),
                                                 maxShift: Self.maxShift)
        let cols = CreditsFeatureExtractor.shift(from: CreditsFeatureExtractor.columnProfile(pa, active: active),
                                                 to: CreditsFeatureExtractor.columnProfile(pb, active: active),
                                                 maxShift: Self.maxShift)
        // Motion first: a rising picture keeps its low text (a roll entering
        // from the bottom), a still one loses it (a burned-in subtitle).
        let rising = rows.ncc >= tuning.rollMinNCC && rows.shift / Float(gap) >= tuning.motionShift
        let features = CreditsFeatureExtractor.features(of: pa, active: active,
                                                        textBoxes: textFinder.textBoxes(in: a),
                                                        tuning: tuning, keepLowText: rising)
        return CreditsSample(frame: frame, features: features,
                             dy: rows.shift / Float(gap),
                             // A column profile that matches nothing says
                             // nothing about sideways drift.
                             dx: cols.ncc >= 0.5 ? cols.shift / Float(gap) : 0,
                             ncc: rows.ncc,
                             planeHeight: pa.pixelRanges(of: active).y.count)
    }

    /// Every frame of a refinement window, measured against the one before.
    func denseFrames(_ planes: [(frame: Int, plane: LumaPlane)], active: CGRect,
                     tuning: CreditsTuning) -> [CreditsDenseFrame] {
        var result: [CreditsDenseFrame] = []
        var previous: (frame: Int, profile: [Float])?
        for (frame, plane) in planes {
            let analysis = Self.analysisPlane(plane)
            let profile = CreditsFeatureExtractor.rowProfile(analysis, active: active)
            // The first frame has nothing to be compared with; it is taken as
            // continuing whatever came before it.
            var motion: (shift: Float, ncc: Float) = (0, 1)
            if let previous, previous.frame == frame - 1 {
                motion = CreditsFeatureExtractor.shift(from: previous.profile, to: profile, maxShift: Self.maxShift)
            }
            let rising = motion.ncc >= tuning.motionMinNCC && motion.shift >= tuning.motionShift
            let features = CreditsFeatureExtractor.features(of: analysis, active: active,
                                                            textBoxes: textFinder.textBoxes(in: plane),
                                                            tuning: tuning, keepLowText: rising)
            result.append(CreditsDenseFrame(
                frame: frame, litFraction: features.litFraction, darkFraction: features.darkFraction,
                hasText: features.hasText && features.textCoverage >= tuning.minTextCoverage,
                histogram: features.histogram, dy: motion.shift, ncc: motion.ncc,
                peak: CreditsFeatureExtractor.peak(of: plane, active: active)))
            previous = (frame, profile)
        }
        return result
    }

    func attach(_ profile: CreditsSoundProfile?, to samples: inout [CreditsSample]) {
        guard let profile else { return }
        for i in samples.indices {
            if let scores = profile.scores(at: Double(samples[i].frame) / fps) {
                samples[i].speech = scores.speech
                samples[i].music = scores.music
            }
        }
    }

    static func analysisPlane(_ plane: LumaPlane) -> LumaPlane {
        plane.width > analysisWidth ? plane.downsampled(by: 2) : plane
    }
}
