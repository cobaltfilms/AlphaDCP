import Foundation
import CoreGraphics
import AlphaSubDCPNaming
import AlphaSubDCPPlayback

// MARK: - Credits detection: from measured samples to proposed markers
//
// Pure decisions over `CreditsSample`s — no decoding, no Vision, no sound —
// so every rule here is tested with samples written by hand. The analyzer
// (CreditsAnalyzer) does the measuring and calls these in order:
//
//   classify → endCreditsBlock / titleBoundaries → refine → proposals
//
// What the markers mean is fixed by the standards, not by this file:
//   - FFxx / LFxx: the first / last frame with ANY intensity of that credit
//     kind (SMPTE ST 2067-3 Table 19). A fade-in counts from its first lit
//     frame, not from the first legible one.
//   - End Credits (FFEC/LFEC) are the cards; Moving Credits (FFMC/LFMC) the
//     roll (RDD 52 §8.5 note). Each pair brackets its own kind, so in the
//     usual cards-then-roll film LFEC comes before FFMC. Decided with Paul,
//     2026-09-13.
//   - No roll: FFMC = FFEC. No cards: FFEC = FFMC (and LFEC = LFMC). The
//     proposal says which rule put it there.
//
// Nothing here is final. Every proposal carries its reason and a confidence,
// and the operator places what they have checked.

/// Every threshold the detector uses, in one place, with the units said.
public struct CreditsTuning: Sendable, Equatable {
    // Levels — linear light relative to peak white (see LumaPlane).
    /// Darker than this is "black" for the dark fraction.
    public var darkLevel: Float = 0.01
    /// Brighter than this is "lit": any intensity above the black floor.
    public var litLevel: Float = 0.004
    /// Edges that never rise above this across the scan are matte.
    public var matteLevel: Float = 0.002
    /// At most this much of each side may be taken as matte.
    public var maxMatteFraction: Float = 0.3
    /// Text only in the bottom fifth, in fewer lines than this, is a subtitle.
    public var subtitleRegionFraction: CGFloat = 0.2
    public var subtitleMaxLines: Int = 3

    // One sample.
    /// A frame this dark with no text is black.
    public var blackDarkFraction: Float = 0.97
    /// …and a frame lit over no more than this share of its pixels.
    public var blackMaxLitFraction: Float = 0.001
    /// A card is sparse ink on a flat ground: at least this share of the
    /// picture in its two fullest histogram bins…
    public var cardDominantShare: Float = 0.9
    /// …with no more than this share of it lit — the ink.
    public var cardMaxInkFraction: Float = 0.2
    /// Or a flat colour card, lit all over, this flat.
    public var flatColourDominantShare: Float = 0.96

    /// Whether a picture this flat and this lit is a card's background.
    ///
    /// "Mostly dark" is not enough, and was the first rule: the low-key car
    /// scenes of ASC StEM-2 are 70–93% dark and read as cards, pulling FFEC
    /// back three and a half minutes into the film. Measured there and on
    /// a real short film, real cards and rolls are ≥ 0.92 flat with ≤ 9% lit;
    /// the dark scenes 0.52–0.90 flat with 22–63% lit.
    public func isCardBackground(dominantShare: Float, litFraction: Float) -> Bool {
        (dominantShare >= cardDominantShare && litFraction <= cardMaxInkFraction)
            || dominantShare >= flatColourDominantShare
    }
    /// Less text than this share of the picture is noise.
    public var minTextCoverage: Float = 0.0005
    /// A roll matches its shifted self at least this well.
    public var rollMinNCC: Float = 0.8
    /// Roll speed, in picture heights per second.
    public var rollMinSpeed: Float = 0.02
    public var rollMaxSpeed: Float = 0.5
    /// Sideways drift allowed, as a share of the vertical motion.
    public var rollMaxDriftRatio: Float = 0.25
    /// Rolling text over photographed picture needs at least this many lines.
    public var rollOverPictureMinBoxes: Int = 3
    /// A roll with no text found must still be lit over this share.
    public var rollMinLitFraction: Float = 0.002

    // Runs of samples.
    /// Majority filter half-width, in samples (2 → five samples).
    public var smoothingRadius: Int = 2
    /// A roll has to last this many samples…
    public var rollMinSamples: Int = 6
    /// …with at least this share of them…
    public var rollMinSteadyShare: Float = 0.7
    /// …within this fraction of the median speed.
    public var rollSpeedTolerance: Float = 0.3
    /// A rise this rigid (frame-to-frame correlation) over a picture at least
    /// this dark is a roll even with no card background and no text found.
    public var rigidRollNCC: Float = 0.97
    public var rigidRollDarkFraction: Float = 0.5
    public var cardMinSamples: Int = 2

    // The end-credit block.
    public var maxBlackGapSeconds: Double = 10
    /// Picture inside the credits — a mid- or post-credit scene — up to this.
    public var maxSceneGapSeconds: Double = 120
    /// …and no more than this in all, however many gaps it comes in.
    public var maxPictureInCreditsSeconds: Double = 150
    public var minBlockSeconds: Double = 20
    /// Credits cut off from the rest by a scene must last this long to count.
    public var minSegmentSeconds: Double = 10

    // Title credits.
    public var titleMinSeconds: Double = 1
    public var titleMaxGapSeconds: Double = 90

    // Frame-accurate refinement.
    /// Histogram distance between neighbouring frames that makes a cut.
    public var cutMinDistance: Float = 0.25
    /// Vertical motion, px per frame on the analysis plane, that counts as moving.
    public var motionShift: Float = 0.1
    /// …sustained for this many frames.
    public var motionFrames: Int = 6
    /// How much brighter than the darkest frame of a refinement window a
    /// frame's peak must be to count as lit (linear light). Grain is covered
    /// by the other half of the rule (twice the darkest peak); this only has
    /// to clear digital black. Lowered from 0.0005 for fades that start
    /// barely above black — though StEM-2's director card still lands one
    /// frame after its hand-placed FFEC: that first frame is below twice the
    /// noise in the black around it.
    public var blackPeakMargin: Float = 0.0002
    /// Below this correlation a frame-to-frame shift is not trusted.
    public var motionMinNCC: Float = 0.5

    // Sound (0…1 classifier scores).
    public var speechAbsent: Float = 0.2
    public var speechPresent: Float = 0.5
    public var musicPresent: Float = 0.3

    /// Proposals at or above this start ticked in the review.
    public var preselectConfidence: Double = 0.7

    public init() {}

    public static let `default` = CreditsTuning()
}

/// What the operator asked to detect — the three options of the sheet.
public struct CreditsDetectionOptions: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// FFEC + FFMC — what RDD 52 §8.5 requires of a feature.
    public static let endCreditStarts = CreditsDetectionOptions(rawValue: 1 << 0)
    /// LFEC + LFMC.
    public static let endCreditEnds = CreditsDetectionOptions(rawValue: 1 << 1)
    /// FFTC + LFTC — opening title credits.
    public static let titleCredits = CreditsDetectionOptions(rawValue: 1 << 2)

    public var labels: [DCPMarkerLabel] {
        var result: [DCPMarkerLabel] = []
        if contains(.endCreditStarts) { result += [.ffec, .ffmc] }
        if contains(.endCreditEnds) { result += [.lfec, .lfmc] }
        if contains(.titleCredits) { result += [.fftc, .lftc] }
        return result
    }

    public var needsEndCredits: Bool { contains(.endCreditStarts) || contains(.endCreditEnds) }
}

/// One sampled moment: a frame, measured, and how it moved relative to a
/// frame a few later.
public struct CreditsSample: Sendable, Equatable {
    /// Composition frame of the measured frame.
    public var frame: Int
    public var features: CreditsFrameFeatures
    /// Vertical motion in pixels per frame on the analysis plane; positive is
    /// upward, the way credits roll.
    public var dy: Float
    public var dx: Float
    /// How well the two frames match once shifted by `dy` (0…1).
    public var ncc: Float
    /// Height of the active picture on the analysis plane, to turn `dy` into
    /// picture heights per second.
    public var planeHeight: Int
    /// Classifier scores for this moment's sound, nil when there is none.
    public var speech: Float?
    public var music: Float?

    public init(frame: Int, features: CreditsFrameFeatures, dy: Float = 0, dx: Float = 0,
                ncc: Float = 0, planeHeight: Int = 1, speech: Float? = nil, music: Float? = nil) {
        self.frame = frame
        self.features = features
        self.dy = dy
        self.dx = dx
        self.ncc = ncc
        self.planeHeight = planeHeight
        self.speech = speech
        self.music = music
    }

    /// Upward speed in picture heights per second.
    func speed(fps: Double) -> Float { dy * Float(fps) / Float(max(1, planeHeight)) }
}

public enum CreditsSampleKind: String, Sendable, Equatable {
    case picture, black, cardCredits, rollingCredits, textOverPicture

    public var isCredits: Bool { self == .cardCredits || self == .rollingCredits }
}

/// A run of samples of one kind.
public struct CreditsSpan: Sendable, Equatable {
    public var kind: CreditsSampleKind
    public var samples: Range<Int>
}

/// The credits at the end of the composition, as spans of samples.
public struct EndCreditsBlock: Sendable, Equatable {
    /// Card and roll spans, in time order. Text over picture that the sound
    /// says belongs to the credits is carried as a card span.
    public var spans: [CreditsSpan]
    /// The block runs into the start of the scanned window, so the credits
    /// may begin earlier still: the analyzer widens the window and asks again.
    public var reachesWindowStart: Bool
}

/// Where a marker's frame is to be found, before refinement: between two
/// samples, one inside the span it marks and one outside.
public struct CreditsBoundary: Sendable, Equatable {
    public enum Edge: Sendable, Equatable { case rise, fall }

    public var label: DCPMarkerLabel
    public var edge: Edge
    /// The sample frame nearest the edge that is inside the span.
    public var insideFrame: Int
    /// The neighbouring sample frame outside it, nil at the edge of the window.
    public var outsideFrame: Int?
    public var outsideKind: CreditsSampleKind?
    /// Whether the span being marked is a roll. Together with `outsideKind`
    /// it says whether the edge is a change of motion (a card that starts to
    /// roll) rather than a change of picture.
    public var insideMoves: Bool
    public var confidence: Double
    /// Set when this marker takes another's frame by RDD 52's note (FFMC =
    /// FFEC with no roll, and so on). It is not searched for.
    public var sameAs: DCPMarkerLabel?
    /// Median roll speed, as seconds per screen height, for the reason text.
    public var secondsPerScreen: Double?

    /// A card starting to roll, or a roll stopping on a card.
    public var isMotionEdge: Bool {
        guard let outsideKind else { return false }
        return insideMoves ? outsideKind == .cardCredits : outsideKind == .rollingCredits
    }

    /// The composition frames refinement has to decode to settle the edge.
    public func searchRange(stride: Int, tuning: CreditsTuning = .default) -> ClosedRange<Int> {
        let other = outsideFrame ?? insideFrame
        let margin = stride + (isMotionEdge ? tuning.motionFrames : 0)
        // A sample the coarse pass called black may still be the dim tail of
        // a fade, so the search reaches two seconds further into the black.
        let fadeRoom = outsideKind == .black ? 4 * stride : 0
        let lo = max(0, min(insideFrame, other) - margin - (edge == .rise ? fadeRoom : 0))
        return lo...max(lo, max(insideFrame, other) + margin + (edge == .fall ? fadeRoom : 0))
    }
}

/// One decoded frame of a refinement window.
public struct CreditsDenseFrame: Sendable, Equatable {
    public var frame: Int
    public var litFraction: Float
    public var darkFraction: Float
    public var hasText: Bool
    public var histogram: [Float]
    /// Vertical shift from the previous frame of the window, px, up positive.
    public var dy: Float
    public var ncc: Float
    /// Brightest value in the frame — see `CreditsFrameFeatures.peak`.
    public var peak: Float

    public init(frame: Int, litFraction: Float, darkFraction: Float, hasText: Bool,
                histogram: [Float], dy: Float = 0, ncc: Float = 0, peak: Float = 1) {
        self.frame = frame
        self.litFraction = litFraction
        self.darkFraction = darkFraction
        self.hasText = hasText
        self.histogram = histogram
        self.dy = dy
        self.ncc = ncc
        self.peak = peak
    }
}

/// Why a proposal sits on its frame — rendered to a sentence by the app.
public enum CreditsReason: Sendable, Equatable {
    /// First frame after a hard cut into the credits.
    case cutToCredits
    /// First lit frame after black.
    case outOfBlack
    /// Last frame before a cut away from the credits.
    case cutFromCredits
    /// Last lit frame before black.
    case intoBlack
    /// First frame the text moves.
    case rollStarts(secondsPerScreen: Double?)
    /// Last frame the text moves.
    case rollStops
    /// The last frame before the roll starts — where the cards end.
    case beforeRoll
    /// No clear cut, fade or motion change: the first frame with text found.
    case textAppears
    /// …the last frame with text found.
    case textDisappears
    /// Placed on another marker's frame by RDD 52's note.
    case sameAs(DCPMarkerLabel)
}

/// The outcome of refining one boundary.
public struct CreditsRefinement: Sendable, Equatable {
    public var frame: Int
    public var reason: CreditsReason
    /// False when refinement fell back to "where the text was found".
    public var isClear: Bool

    public init(frame: Int, reason: CreditsReason, isClear: Bool) {
        self.frame = frame
        self.reason = reason
        self.isClear = isClear
    }
}

/// A marker the detector proposes, for the operator to check and place.
public struct CreditsProposal: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let label: DCPMarkerLabel
    public var compositionFrame: Int
    public var reel: Int
    public var offset: Int
    public let confidence: Double
    public let reason: CreditsReason
    /// The proposed frame, small, for the review list.
    public let thumbnail: LumaPlane?

    public init(id: UUID = UUID(), label: DCPMarkerLabel, compositionFrame: Int,
                reel: Int, offset: Int, confidence: Double, reason: CreditsReason,
                thumbnail: LumaPlane? = nil) {
        self.id = id
        self.label = label
        self.compositionFrame = compositionFrame
        self.reel = reel
        self.offset = offset
        self.confidence = confidence
        self.reason = reason
        self.thumbnail = thumbnail
    }
}

/// Composition frame ↔ (reel, reel-local offset) over ALL reels.
///
/// Not the playback source's index: that one skips reels with no picture, so
/// its frame N is not composition frame N as soon as one reel is sound-only.
public enum CreditsTimebase {
    public static func locate(_ frame: Int, reelDurations: [Int]) -> (reel: Int, offset: Int)? {
        guard let hit = ReelSegmentMap(counts: reelDurations).locate(frame) else { return nil }
        return (hit.segment, hit.local)
    }

    public static func compositionFrame(reel: Int, offset: Int, reelDurations: [Int]) -> Int {
        reelDurations.prefix(max(0, min(reel, reelDurations.count))).reduce(0, +) + offset
    }
}

public enum CreditsDetector {

    // MARK: Classification

    /// One kind per sample, smoothed so a single odd sample neither starts nor
    /// breaks a run.
    public static func classify(_ samples: [CreditsSample], fps: Double,
                                tuning: CreditsTuning = .default) -> [CreditsSampleKind] {
        guard !samples.isEmpty else { return [] }
        var kinds = majorityFiltered(samples.map { rawKind($0, fps: fps, tuning: tuning) },
                                     radius: tuning.smoothingRadius)

        // A roll has to be long and steady; anything shorter or jerkier is a
        // card that happened to move (a push-in, a wobble) or text over a
        // camera move. Demoted, not dropped: it is still text.
        for span in spans(kinds) where span.kind == .rollingCredits {
            if span.samples.count < tuning.rollMinSamples
                || !isSteady(span.samples.map { samples[$0].speed(fps: fps) }, tuning) {
                for i in span.samples {
                    kinds[i] = isUniform(samples[i].features, tuning) ? .cardCredits : .textOverPicture
                }
            }
        }
        // A card shorter than a second is a flash of text, not a credit.
        for span in spans(kinds) where span.kind == .cardCredits && span.samples.count < tuning.cardMinSamples {
            for i in span.samples { kinds[i] = .picture }
        }
        return kinds
    }

    static func rawKind(_ sample: CreditsSample, fps: Double, tuning: CreditsTuning) -> CreditsSampleKind {
        let f = sample.features
        let hasText = f.hasText && f.textCoverage >= tuning.minTextCoverage
        let uniform = isUniform(f, tuning)
        let speed = sample.speed(fps: fps)
        let drifting = abs(sample.dx) >= tuning.rollMaxDriftRatio * abs(sample.dy)
        let moving = sample.ncc >= tuning.rollMinNCC
            && speed >= tuning.rollMinSpeed && speed <= tuning.rollMaxSpeed && !drifting
        // A dark picture moving up as one rigid sheet is a digital roll,
        // whatever else it looks like. One feature's densest wall of names is
        // 25–32% ink — no card background, no text found — and read as
        // picture, which cut its roll in two and put LFMC two minutes early.
        if moving, sample.ncc >= tuning.rigidRollNCC, f.darkFraction >= tuning.rigidRollDarkFraction {
            return .rollingCredits
        }
        if !hasText {
            // A flat, lit picture climbing steadily is a roll whether or not
            // its words were found — on ASC StEM-2 the motion was measured
            // perfectly over a roll the text finder saw nothing in.
            if moving, uniform, f.litFraction >= tuning.rollMinLitFraction { return .rollingCredits }
            return f.darkFraction >= tuning.blackDarkFraction ? .black : .picture
        }
        if moving, uniform || f.textBoxes.count >= tuning.rollOverPictureMinBoxes {
            return .rollingCredits
        }
        return uniform ? .cardCredits : .textOverPicture
    }

    /// Most of a roll moves at one speed. Judged against the median, not the
    /// mean: the black frame a roll ends on — absorbed into its span, its
    /// speed meaningless — once pushed the spread past the limit and demoted
    /// the last hundred seconds of a feature's roll to cards.
    static func isSteady(_ speeds: [Float], _ tuning: CreditsTuning) -> Bool {
        let sorted = speeds.sorted()
        guard !sorted.isEmpty else { return false }
        let median = sorted[sorted.count / 2]
        guard median > 0 else { return false }
        let steady = speeds.filter { abs($0 - median) <= tuning.rollSpeedTolerance * median }.count
        return Float(steady) >= tuning.rollMinSteadyShare * Float(speeds.count)
    }

    static func isUniform(_ f: CreditsFrameFeatures, _ tuning: CreditsTuning) -> Bool {
        tuning.isCardBackground(dominantShare: f.dominantBinShare, litFraction: f.litFraction)
    }

    /// Each kind replaced by the most common kind around it. A tie keeps the
    /// sample's own kind, so edges between two long runs do not move.
    static func majorityFiltered(_ kinds: [CreditsSampleKind], radius: Int) -> [CreditsSampleKind] {
        guard radius > 0, kinds.count > 2 else { return kinds }
        return kinds.indices.map { i in
            let window = kinds[max(0, i - radius)...min(kinds.count - 1, i + radius)]
            var counts: [CreditsSampleKind: Int] = [:]
            for k in window { counts[k, default: 0] += 1 }
            let best = counts.values.max() ?? 0
            return counts[kinds[i]] == best ? kinds[i]
                : counts.first { $0.value == best }.map(\.key) ?? kinds[i]
        }
    }

    /// Consecutive samples of one kind.
    public static func spans(_ kinds: [CreditsSampleKind]) -> [CreditsSpan] {
        var result: [CreditsSpan] = []
        var start = 0
        for i in 1...max(1, kinds.count) where i == kinds.count || kinds[i] != kinds[start] {
            guard start < kinds.count else { break }
            result.append(CreditsSpan(kind: kinds[start], samples: start..<i))
            start = i
        }
        return result
    }

    /// Frames between samples — the median spacing, so one late sample does
    /// not skew it.
    public static func stride(of samples: [CreditsSample]) -> Int {
        guard samples.count > 1 else { return 1 }
        let gaps = zip(samples.dropFirst(), samples).map { $0.frame - $1.frame }.sorted()
        return max(1, gaps[gaps.count / 2])
    }

    static func seconds(_ span: CreditsSpan, _ samples: [CreditsSample], stride: Int, fps: Double) -> Double {
        let first = samples[span.samples.lowerBound].frame
        let last = samples[span.samples.upperBound - 1].frame
        return Double(last - first + stride) / max(1, fps)
    }

    // MARK: End credits

    /// The credits that close the composition, found by walking back from its
    /// last frame.
    ///
    /// Trailing black and one short trailing scene (a post-credit scene) are
    /// stepped over. Then card and roll spans are collected backwards, across
    /// black of up to `maxBlackGapSeconds` and picture of up to
    /// `maxSceneGapSeconds` in total since the last credit — a mid-credit
    /// scene — until a longer stretch of picture says the film itself has been
    /// reached. Text over picture joins the credits only when it touches them
    /// and the sound has music and no dialogue: credits running beside
    /// footage. Without sound it is left out, which errs towards a later FFEC
    /// the operator can drag, rather than one in the middle of the last scene.
    public static func endCreditsBlock(_ samples: [CreditsSample], kinds: [CreditsSampleKind],
                                       fps: Double, tuning: CreditsTuning = .default) -> EndCreditsBlock? {
        guard samples.count == kinds.count, !samples.isEmpty else { return nil }
        let stride = stride(of: samples)
        let all = spans(kinds)
        var i = all.count - 1

        var steppedOverScene = false
        while i >= 0 {
            let span = all[i]
            if span.kind == .black { i -= 1; continue }
            if !span.kind.isCredits, !steppedOverScene,
               seconds(span, samples, stride: stride, fps: fps) <= tuning.maxSceneGapSeconds {
                steppedOverScene = true
                i -= 1
                continue
            }
            break
        }
        guard i >= 0, all[i].kind.isCredits else { return nil }

        // Collected in SEGMENTS: a new one starts wherever picture, not just
        // black, separates two credits. A leading segment too short to be
        // credits on its own — the "Three years later" card before the last
        // scene — is dropped afterwards, or it would pull FFEC back into the
        // film.
        var segments: [[CreditsSpan]] = [[all[i]]]
        var gap = 0.0
        var gapHasPicture = false
        // All the picture the block has crossed, never reset: one mid-credit
        // scene is a gap, a film of dark scenes with a text-like blip in each
        // is not credits, however short each gap is.
        var pictureCrossed = 0.0
        var j = i - 1
        while j >= 0 {
            let span = all[j]
            let length = seconds(span, samples, stride: stride, fps: fps)
            var credit: CreditsSpan?
            if span.kind.isCredits {
                credit = span
            } else if span.kind == .textOverPicture, gap == 0, soundSaysCredits(span, samples, tuning) {
                credit = CreditsSpan(kind: .cardCredits, samples: span.samples)
            }
            if let credit {
                if gapHasPicture { segments.insert([credit], at: 0) } else { segments[0].insert(credit, at: 0) }
                gap = 0
                gapHasPicture = false
            } else {
                if span.kind == .black, length > tuning.maxBlackGapSeconds { break }
                gap += length
                if span.kind != .black {
                    gapHasPicture = true
                    pictureCrossed += length
                }
                if gap > tuning.maxSceneGapSeconds || pictureCrossed > tuning.maxPictureInCreditsSeconds { break }
            }
            j -= 1
        }
        let secondsOf = { (spans: [CreditsSpan]) in
            spans.reduce(0) { $0 + seconds($1, samples, stride: stride, fps: fps) }
        }
        var dropped = false
        while segments.count > 1, secondsOf(segments[0]) < tuning.minSegmentSeconds {
            segments.removeFirst()
            dropped = true
        }
        let block = segments.flatMap { $0 }

        guard secondsOf(block) >= tuning.minBlockSeconds else { return nil }
        return EndCreditsBlock(spans: block, reachesWindowStart: j < 0 && !dropped)
    }

    /// Music and no dialogue over the whole span. Nil scores (no sound) are
    /// never agreement.
    static func soundSaysCredits(_ span: CreditsSpan, _ samples: [CreditsSample],
                                 _ tuning: CreditsTuning) -> Bool {
        guard let (speech, music) = soundMeans(span, samples) else { return false }
        return speech <= tuning.speechAbsent && music >= tuning.musicPresent
    }

    static func soundMeans(_ span: CreditsSpan, _ samples: [CreditsSample]) -> (speech: Float, music: Float)? {
        let scored = span.samples.compactMap { i -> (Float, Float)? in
            guard let s = samples[i].speech, let m = samples[i].music else { return nil }
            return (s, m)
        }
        guard !scored.isEmpty else { return nil }
        let n = Float(scored.count)
        return (scored.reduce(0) { $0 + $1.0 } / n, scored.reduce(0) { $0 + $1.1 } / n)
    }

    /// How much a span looks like credits, 0…1.
    static func confidence(of span: CreditsSpan, _ samples: [CreditsSample],
                           tuning: CreditsTuning) -> Double {
        let members = span.samples.map { samples[$0] }
        let n = Float(max(1, members.count))
        var c: Double
        if span.kind == .rollingCredits {
            c = 0.75
            if members.reduce(0, { $0 + $1.ncc }) / n >= 0.9 { c += 0.1 }
        } else {
            c = 0.6
            if members.reduce(0, { $0 + $1.features.darkFraction }) / n >= 0.8 { c += 0.1 }
        }
        if let (speech, music) = soundMeans(span, samples) {
            if speech <= tuning.speechAbsent, music >= tuning.musicPresent { c += 0.1 }
            if speech >= tuning.speechPresent { c -= 0.2 }
        }
        return min(0.95, max(0.05, c))
    }

    /// The four end-credit edges of a block.
    public static func endBoundaries(_ block: EndCreditsBlock, samples: [CreditsSample],
                                     kinds: [CreditsSampleKind], fps: Double,
                                     tuning: CreditsTuning = .default) -> [CreditsBoundary] {
        guard let first = block.spans.first else { return [] }
        let cards = block.spans.filter { $0.kind == .cardCredits }
        let rolls = block.spans.filter { $0.kind == .rollingCredits }

        func rise(_ label: DCPMarkerLabel, _ span: CreditsSpan) -> CreditsBoundary {
            let i = span.samples.lowerBound
            return CreditsBoundary(
                label: label, edge: .rise, insideFrame: samples[i].frame,
                outsideFrame: i > 0 ? samples[i - 1].frame : nil,
                outsideKind: i > 0 ? kinds[i - 1] : nil,
                insideMoves: span.kind == .rollingCredits,
                confidence: confidence(of: span, samples, tuning: tuning),
                secondsPerScreen: secondsPerScreen(span, samples, fps: fps))
        }
        func fall(_ label: DCPMarkerLabel, _ span: CreditsSpan) -> CreditsBoundary {
            let i = span.samples.upperBound - 1
            return CreditsBoundary(
                label: label, edge: .fall, insideFrame: samples[i].frame,
                outsideFrame: i + 1 < samples.count ? samples[i + 1].frame : nil,
                outsideKind: i + 1 < kinds.count ? kinds[i + 1] : nil,
                insideMoves: span.kind == .rollingCredits,
                confidence: confidence(of: span, samples, tuning: tuning))
        }
        func same(_ label: DCPMarkerLabel, as other: CreditsBoundary) -> CreditsBoundary {
            var b = other
            b.label = label
            b.sameAs = other.label
            // Taking another marker's frame is legitimate, but it is also what
            // a missed roll looks like: never pre-ticked.
            b.confidence = min(other.confidence, tuning.preselectConfidence - 0.1)
            return b
        }

        let ffec = rise(.ffec, cards.first.map { $0.samples.lowerBound < first.samples.lowerBound ? $0 : first } ?? first)
        let ffmc = rolls.first.map { rise(.ffmc, $0) } ?? same(.ffmc, as: ffec)
        let lfmcOwn = rolls.last.map { fall(.lfmc, $0) }
        let lfecOwn = cards.last.map { fall(.lfec, $0) }
        let lfec = lfecOwn ?? lfmcOwn.map { same(.lfec, as: $0) }
        let lfmc = lfmcOwn ?? lfecOwn.map { same(.lfmc, as: $0) }
        return [ffec, ffmc] + [lfec, lfmc].compactMap { $0 }
    }

    static func secondsPerScreen(_ span: CreditsSpan, _ samples: [CreditsSample], fps: Double) -> Double? {
        guard span.kind == .rollingCredits else { return nil }
        let speeds = span.samples.map { samples[$0].speed(fps: fps) }.sorted()
        let median = speeds[speeds.count / 2]
        return median > 0 ? 1 / Double(median) : nil
    }

    // MARK: Title credits

    /// The text of the head window that could be title credits, one card at a
    /// time: every stretch of text, cut again at each black sample inside it,
    /// keeping pieces a second or more long. The analyzer reads each piece
    /// (OCR) before `titleBoundaries` decides.
    ///
    /// Cut at the black because the majority filter folds a short black into
    /// the cards around it: in one feature the last logo and the "… présentent"
    /// card came out as one stretch, and a reading of its middle
    /// could never find the card FFTC belongs on.
    public static func titleCandidates(_ samples: [CreditsSample], kinds: [CreditsSampleKind],
                                       fps: Double, tuning: CreditsTuning = .default) -> [CreditsSpan] {
        guard samples.count == kinds.count, !samples.isEmpty else { return [] }
        let stride = stride(of: samples)
        let isBlack = { (s: CreditsSample) in
            !s.features.hasText && s.features.darkFraction >= tuning.blackDarkFraction
        }
        var pieces: [CreditsSpan] = []
        for span in spans(kinds) where span.kind.isCredits || span.kind == .textOverPicture {
            var start: Int?
            for i in span.samples.lowerBound...span.samples.upperBound {
                if i < span.samples.upperBound, !isBlack(samples[i]) {
                    if start == nil { start = i }
                } else if let s = start {
                    pieces.append(CreditsSpan(kind: span.kind, samples: s..<i))
                    start = nil
                }
            }
        }
        return pieces.filter { seconds($0, samples, stride: stride, fps: fps) >= tuning.titleMinSeconds }
    }

    /// Opening titles in the head window: FFTC on the first stretch of text of
    /// a second or more, LFTC at the end of the last one reached through gaps
    /// no longer than `titleMaxGapSeconds`.
    ///
    /// Title credits are the hard case — text over live picture, no roll, and
    /// logos and signage that look just like them — so these are never placed
    /// unasked. `readings` is what OCR read on each candidate (keyed by the
    /// span's first sample), and it decides two things the picture cannot:
    ///   - text over picture that reads as nothing is not text at all — in
    ///     one feature, lamps and sequins in the party scenes, which carried
    ///     LFTC two minutes into the film;
    ///   - a paragraph of prose is the film, not a credit, and ends the titles
    ///     (an opening intertitle of several sentences, in the film it was found on).
    /// A candidate with no reading is kept as it is.
    public static func titleBoundaries(_ samples: [CreditsSample], kinds: [CreditsSampleKind],
                                       readings: [Int: CreditsTextReading] = [:],
                                       fps: Double, tuning: CreditsTuning = .default) -> [CreditsBoundary] {
        var run: [CreditsSpan] = []
        for span in titleCandidates(samples, kinds: kinds, fps: fps, tuning: tuning) {
            let reading = readings[span.samples.lowerBound]
            if span.kind == .textOverPicture, let reading, !reading.isText { continue }
            if let reading, reading.isProse {
                if run.isEmpty { continue } else { break }
            }
            if let previous = run.last {
                let gap = Double(samples[span.samples.lowerBound].frame
                                 - samples[previous.samples.upperBound - 1].frame) / max(1, fps)
                guard gap <= tuning.titleMaxGapSeconds else { break }
            }
            run.append(span)
        }
        // Distributor and funder logos come before the credits proper, which
        // open on "X présente(nt)" (Paul, 2026-09-13): FFTC goes on that card
        // when there is one. Without one, the first text it is.
        if let presents = run.firstIndex(where: { readings[$0.samples.lowerBound]?.presents == true }) {
            run.removeFirst(presents)
        }
        guard let first = run.first, let last = run.last else { return [] }
        let vocabulary = run.contains { readings[$0.samples.lowerBound]?.vocabulary == true }
        let confidence = min(tuning.preselectConfidence - 0.05, 0.45 + (vocabulary ? 0.2 : 0))
        let i = first.samples.lowerBound, k = last.samples.upperBound - 1
        return [
            CreditsBoundary(label: .fftc, edge: .rise, insideFrame: samples[i].frame,
                            outsideFrame: i > 0 ? samples[i - 1].frame : nil,
                            outsideKind: i > 0 ? kinds[i - 1] : nil,
                            insideMoves: false, confidence: confidence),
            CreditsBoundary(label: .lftc, edge: .fall, insideFrame: samples[k].frame,
                            outsideFrame: k + 1 < samples.count ? samples[k + 1].frame : nil,
                            outsideKind: k + 1 < kinds.count ? kinds[k + 1] : nil,
                            insideMoves: false, confidence: confidence),
        ]
    }

    // MARK: Refinement

    /// Settle a boundary on one frame, from every frame decoded around it.
    ///
    /// In order of preference:
    /// 1. A change of motion (a card that starts rolling): the first — or,
    ///    falling, last — frame of steady movement.
    /// 2. Black on the outside: the first / last LIT frame, which is where a
    ///    fade begins to have "any intensity".
    /// 3. A hard cut: the strongest histogram jump on the outside of the edge.
    /// 4. Otherwise the first / last frame with text found, reported as
    ///    unclear so the confidence drops.
    public static func refine(_ boundary: CreditsBoundary, dense: [CreditsDenseFrame],
                              tuning: CreditsTuning = .default) -> CreditsRefinement {
        let frames = dense.sorted { $0.frame < $1.frame }
        guard !frames.isEmpty else {
            return CreditsRefinement(frame: boundary.insideFrame,
                                     reason: boundary.edge == .rise ? .textAppears : .textDisappears,
                                     isClear: false)
        }
        var inside = frames.firstIndex { $0.frame >= boundary.insideFrame } ?? frames.count - 1
        // Black is measured against the darkest frame of the window, not a
        // fixed level. The last frames of a fade — dim logos no text finder
        // reads — sit below any fixed "lit" level and still carry "any
        // intensity": a fixed level put LFEC two seconds early on a real short.
        let floor = frames.map(\.peak).min() ?? 0
        let blackPeak = max(floor * 2, floor + tuning.blackPeakMargin)
        let isBlack = { (f: CreditsDenseFrame) in
            !f.hasText && f.litFraction <= tuning.blackMaxLitFraction && f.peak <= blackPeak
        }
        // The sample nearest the edge can itself be the black beyond it — the
        // majority filter folds a lone black sample into the span it ends —
        // so the search starts from the nearest lit frame on the inside.
        switch boundary.edge {
        case .rise: while inside + 1 < frames.count, isBlack(frames[inside]) { inside += 1 }
        case .fall: while inside > 0, isBlack(frames[inside]) { inside -= 1 }
        }
        let moving = { (f: CreditsDenseFrame) in
            f.ncc >= tuning.motionMinNCC && f.dy >= tuning.motionShift
        }
        let still = { (f: CreditsDenseFrame) in !moving(f) }

        switch boundary.edge {
        case .rise:
            if boundary.isMotionEdge, let start = rollStart(in: frames, moving: moving, tuning: tuning) {
                return CreditsRefinement(frame: frames[start].frame,
                                         reason: .rollStarts(secondsPerScreen: boundary.secondsPerScreen),
                                         isClear: true)
            }
            if let lastBlack = frames[...inside].lastIndex(where: isBlack), lastBlack < inside {
                return CreditsRefinement(frame: frames[lastBlack + 1].frame, reason: .outOfBlack, isClear: true)
            }
            if let cut = strongestCut(in: frames, pairs: 1...max(1, inside), tuning: tuning) {
                return CreditsRefinement(frame: frames[cut].frame, reason: .cutToCredits, isClear: true)
            }
            var first = inside
            while first > 0, frames[first - 1].hasText { first -= 1 }
            return CreditsRefinement(frame: frames[first].frame, reason: .textAppears, isClear: false)

        case .fall:
            if boundary.isMotionEdge {
                // A roll that stops on a card: the last moving frame. A card
                // that starts rolling: the last frame before it moves.
                if boundary.insideMoves,
                   let stop = firstRun(of: still, in: frames, from: inside, length: tuning.motionFrames),
                   stop > 0 {
                    return CreditsRefinement(frame: frames[stop - 1].frame, reason: .rollStops, isClear: true)
                }
                if !boundary.insideMoves,
                   let start = rollStart(in: frames, moving: moving, tuning: tuning), start > 0 {
                    return CreditsRefinement(frame: frames[start - 1].frame, reason: .beforeRoll, isClear: true)
                }
            }
            if let firstBlack = frames[inside...].firstIndex(where: isBlack), firstBlack > inside {
                return CreditsRefinement(frame: frames[firstBlack - 1].frame, reason: .intoBlack, isClear: true)
            }
            if inside + 1 < frames.count,
               let cut = strongestCut(in: frames, pairs: (inside + 1)...(frames.count - 1), tuning: tuning) {
                return CreditsRefinement(frame: frames[cut - 1].frame, reason: .cutFromCredits, isClear: true)
            }
            var last = inside
            while last + 1 < frames.count, frames[last + 1].hasText { last += 1 }
            return CreditsRefinement(frame: frames[last].frame, reason: .textDisappears, isClear: false)
        }
    }

    /// Index of the roll's first frame in a refinement window.
    ///
    /// Usually the first of `motionFrames` moving frames. But a roll that
    /// CUTS in, rather than a card that starts to move, has a first frame
    /// that matches nothing before it — its motion could not be measured, so
    /// the run of measured motion starts one frame late. That frame is still
    /// the roll's first, and it is recognised by exactly that: no match with
    /// its predecessor.
    static func rollStart(in frames: [CreditsDenseFrame], moving: (CreditsDenseFrame) -> Bool,
                          tuning: CreditsTuning) -> Int? {
        guard let onset = firstRun(of: moving, in: frames, length: tuning.motionFrames) else { return nil }
        if onset > 0, frames[onset - 1].ncc < tuning.motionMinNCC { return onset - 1 }
        return onset
    }

    /// Index of the first frame of `length` consecutive frames satisfying
    /// `test`, starting the search at `from`.
    static func firstRun(of test: (CreditsDenseFrame) -> Bool, in frames: [CreditsDenseFrame],
                         from: Int = 0, length: Int) -> Int? {
        var runStart: Int?
        var count = 0
        for i in max(0, from)..<frames.count {
            if test(frames[i]) {
                if runStart == nil { runStart = i }
                count += 1
                if count >= max(1, length) { return runStart }
            } else {
                runStart = nil
                count = 0
            }
        }
        return nil
    }

    /// The frame index `i` (in `pairs`) whose histogram jumps most from frame
    /// `i − 1`, if the jump is big enough to be a cut.
    static func strongestCut(in frames: [CreditsDenseFrame], pairs: ClosedRange<Int>,
                             tuning: CreditsTuning) -> Int? {
        var best: (index: Int, distance: Float)?
        for i in pairs where i > 0 && i < frames.count {
            let d = CreditsFeatureExtractor.histogramDistance(frames[i - 1].histogram, frames[i].histogram)
            if d > (best?.distance ?? 0) { best = (i, d) }
        }
        guard let best, best.distance >= tuning.cutMinDistance else { return nil }
        return best.index
    }

    // MARK: Proposals

    /// Settled boundaries → the proposals the operator reviews.
    ///
    /// Markers borrowed by RDD 52's note take their partner's settled frame.
    /// Order is enforced — FFMC never before FFEC, no LF before its FF — so a
    /// refinement that slid a frame the wrong way cannot produce a span that
    /// ends before it starts. Only the labels `options` asks for come back.
    public static func proposals(for boundaries: [CreditsBoundary],
                                 refinements: [DCPMarkerLabel: CreditsRefinement],
                                 options: CreditsDetectionOptions,
                                 reelDurations: [Int],
                                 thumbnails: [Int: LumaPlane] = [:]) -> [CreditsProposal] {
        var settled: [DCPMarkerLabel: (frame: Int, reason: CreditsReason, confidence: Double)] = [:]
        for b in boundaries where b.sameAs == nil {
            if let r = refinements[b.label] {
                settled[b.label] = (r.frame, r.reason, b.confidence - (r.isClear ? 0 : 0.1))
            } else {
                settled[b.label] = (b.insideFrame, b.edge == .rise ? .textAppears : .textDisappears,
                                    b.confidence - 0.15)
            }
        }
        for b in boundaries {
            guard let partner = b.sameAs, let other = settled[partner] else { continue }
            settled[b.label] = (other.frame, .sameAs(partner), b.confidence)
        }

        func order(_ later: DCPMarkerLabel, after earlier: DCPMarkerLabel) {
            if let a = settled[earlier], let b = settled[later], b.frame < a.frame {
                settled[later]?.frame = a.frame
            }
        }
        order(.ffmc, after: .ffec)
        order(.lfec, after: .ffec)
        order(.lfmc, after: .ffmc)
        order(.lftc, after: .fftc)

        return options.labels.compactMap { label in
            guard let s = settled[label],
                  let place = CreditsTimebase.locate(s.frame, reelDurations: reelDurations) else { return nil }
            return CreditsProposal(label: label, compositionFrame: s.frame,
                                   reel: place.reel, offset: place.offset,
                                   confidence: min(0.95, max(0.05, s.confidence)),
                                   reason: s.reason, thumbnail: thumbnails[s.frame])
        }
    }
}
