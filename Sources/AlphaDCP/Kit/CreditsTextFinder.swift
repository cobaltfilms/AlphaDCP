import Foundation
import CoreGraphics
import Vision

// MARK: - Finding text in a sampled frame
//
// A protocol so the detector's tests can hand it the rectangles they drew,
// and the app hands it Vision. Only rectangles are needed for credits: where
// the text is and how much of it there is. Reading it — OCR — is reserved for
// the opening titles, where "Directed by" is the difference between a title
// credit and a shop sign.

public protocol CreditsTextFinder: Sendable {
    /// Text regions, normalised to the plane, origin at the TOP left.
    func textBoxes(in plane: LumaPlane) -> [CGRect]
    /// The words, for the vocabulary check on title-credit candidates.
    func recognizedText(in plane: LumaPlane) -> [String]
}

/// Vision, on device. `VNDetectTextRectanglesRequest` finds text without
/// reading it, which is what makes one call per sample affordable over a
/// fifteen-minute window.
public struct VisionCreditsTextFinder: CreditsTextFinder {

    public init() {}

    public func textBoxes(in plane: LumaPlane) -> [CGRect] {
        guard let image = plane.grayImage() else { return [] }
        let request = VNDetectTextRectanglesRequest()
        request.reportCharacterBoxes = false
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        guard (try? handler.perform([request])) != nil else { return [] }
        return (request.results ?? []).map { observation in
            let b = observation.boundingBox   // Vision: origin bottom-left
            return CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)
        }
    }

    /// The confident lines only. Run once per candidate stretch of the head,
    /// not per sample, so `.accurate` is affordable — and it is what reads
    /// small caps on black and reads nothing into a lamp.
    public func recognizedText(in plane: LumaPlane) -> [String] {
        guard let image = plane.grayImage() else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        guard (try? handler.perform([request])) != nil else { return [] }
        return (request.results ?? []).compactMap { observation in
            guard let best = observation.topCandidates(1).first, best.confidence >= 0.5 else { return nil }
            return best.string
        }
    }
}

/// What OCR read on one frame, reduced to what the title rules need.
public struct CreditsTextReading: Sendable, Equatable {
    public var letters: Int
    public var words: Int
    /// Words ending a sentence. Initials and short abbreviations ("J.",
    /// "Dr.", "Jr.") do not count: credits are full of them.
    public var sentences: Int
    /// The words read as a film credit (`CreditsVocabulary`).
    public var vocabulary: Bool
    /// "X présente(nt)" / "X presents": the card title credits open on, after
    /// any logos.
    public var presents: Bool

    /// Every form of "presents" in the app's languages, matched as a whole
    /// word so "presentation" does not count.
    static let presentsWords: Set<String> = [
        "présente", "présentent", "presente", "presentent", "presents", "present",
        "presenta", "presentano", "presentan", "präsentiert", "präsentieren",
        "presenteert", "presenteren", "apresenta", "apresentam",
    ]

    public init(lines: [String]) {
        let text = lines.joined(separator: " ")
        letters = text.filter(\.isLetter).count
        let tokens = text.split(whereSeparator: \.isWhitespace)
        words = tokens.filter { $0.contains(where: \.isLetter) }.count
        sentences = tokens.filter { token in
            guard let end = token.last, ".!?".contains(end) else { return false }
            return token.filter(\.isLetter).count >= 3
        }.count
        vocabulary = CreditsVocabulary.matches(text)
        presents = tokens.contains { Self.presentsWords.contains(String($0.filter(\.isLetter)).lowercased()) }
    }

    /// Real words, not a lamp read as "I".
    public var isText: Bool { letters >= 4 }
    /// A paragraph: several sentences, or more words than a credit card holds.
    public var isProse: Bool { sentences >= 2 || words >= 40 }
}

/// Text on a flat background — how nearly every credit is set — found from
/// the pixels rather than by a recogniser.
///
/// Measured on two real packages (a short film and ASC StEM-2, 2026-09-13),
/// `VNDetectTextRectanglesRequest` found no text at all on most credit
/// frames at analysis resolution: small serif caps on black, dim grey
/// director cards, a copyright line. Rows full of sharp light/dark edges on an
/// otherwise flat picture are what text on black or flat colour is, at any
/// size and any brightness, so that is what this looks for. Vision is kept
/// for text over photographed picture, which this deliberately never reports.
public struct StrokeTextFinder: CreditsTextFinder {
    /// A step between neighbouring pixels at least this big (linear light) is
    /// an edge. Low enough for dim grey cards; well above grain in black.
    public var strokeContrast: Float = 0.01
    /// A row is a text row when this share of it is edges.
    public var minRowStrokeShare: Float = 0.006
    /// A text line narrower than this share of the frame is noise.
    public var minLineWidthShare: Float = 0.02
    /// Bands taller than this share of the frame are a picture, not a line.
    public var maxLineHeightShare: Float = 0.2
    /// Edges per pixel of a band, across its width. Letters make several
    /// edges every few pixels; a row of lights in a night scene makes two per
    /// light across hundreds of dark pixels, and without this they read as
    /// a card and chained FFEC back into the film on ASC StEM-2.
    public var minStrokeDensity: Float = 0.04
    public var tuning: CreditsTuning = .default

    public init() {}

    /// A card's background — see `CreditsTuning.isCardBackground`, which the
    /// classifier uses too, so the two can never disagree about what a card is.
    public func isUniform(_ plane: LumaPlane) -> Bool {
        guard !plane.pixels.isEmpty else { return false }
        var lit = 0
        var histogram = [Int](repeating: 0, count: CreditsFeatureExtractor.histogramBins)
        for v in plane.pixels {
            if v > tuning.litLevel { lit += 1 }
            histogram[CreditsFeatureExtractor.bin(v)] += 1
        }
        let n = Float(plane.pixels.count)
        let top2 = Float(histogram.sorted(by: >).prefix(2).reduce(0, +))
        return tuning.isCardBackground(dominantShare: top2 / n, litFraction: Float(lit) / n)
    }

    public func textBoxes(in plane: LumaPlane) -> [CGRect] {
        isUniform(plane) ? lines(in: plane) : []
    }

    /// Bands of rows full of horizontal edges, each boxed from its first to
    /// its last edge.
    public func lines(in plane: LumaPlane) -> [CGRect] {
        let w = plane.width, h = plane.height
        guard w > 8, h > 8 else { return [] }
        var counts = [Int](repeating: 0, count: h)
        var minX = [Int](repeating: .max, count: h)
        var maxX = [Int](repeating: -1, count: h)
        plane.pixels.withUnsafeBufferPointer { px in
            for y in 0..<h {
                let row = y * w
                var c = 0, lo = Int.max, hi = -1
                for x in 1..<w where abs(px[row + x] - px[row + x - 1]) > strokeContrast {
                    c += 1
                    lo = min(lo, x)
                    hi = x
                }
                counts[y] = c
                minX[y] = lo
                maxX[y] = hi
            }
        }
        let minCount = max(2, Int(Float(w) * minRowStrokeShare))
        var boxes: [CGRect] = []
        var y = 0
        while y < h {
            guard counts[y] >= minCount else { y += 1; continue }
            var end = y, lo = minX[y], hi = maxX[y]
            var edges = counts[y]
            // One quiet row inside a line (the gap between caps and a
            // descender) does not split it.
            while end + 1 < h, counts[end + 1] >= minCount || (end + 2 < h && counts[end + 2] >= minCount) {
                end += 1
                edges += counts[end]
                if counts[end] >= minCount { lo = min(lo, minX[end]); hi = max(hi, maxX[end]) }
            }
            let height = end - y + 1
            let density = Float(edges) / Float(height * max(1, hi - lo + 1))
            if Float(hi - lo) >= minLineWidthShare * Float(w), Float(height) <= maxLineHeightShare * Float(h),
               density >= minStrokeDensity {
                boxes.append(CGRect(x: CGFloat(lo) / CGFloat(w), y: CGFloat(y) / CGFloat(h),
                                    width: CGFloat(hi - lo + 1) / CGFloat(w), height: CGFloat(height) / CGFloat(h)))
            }
            y = end + 1
        }
        return boxes
    }

    public func recognizedText(in plane: LumaPlane) -> [String] { [] }
}

/// What the analyzer uses: the stroke finder on flat backgrounds, Vision on
/// everything else. Vision therefore only runs where it is needed — text over
/// photographed picture — which is also most of what it costs.
public struct LayeredCreditsTextFinder: CreditsTextFinder {
    public var strokes = StrokeTextFinder()
    public var vision = VisionCreditsTextFinder()

    public init() {}

    public func textBoxes(in plane: LumaPlane) -> [CGRect] {
        strokes.isUniform(plane) ? strokes.lines(in: plane) : vision.textBoxes(in: plane)
    }

    public func recognizedText(in plane: LumaPlane) -> [String] {
        vision.recognizedText(in: plane)
    }
}

/// Words that make a line of text read as a film credit, in the languages
/// the app ships in. A hint for title credits, never a requirement: plenty of
/// title credits are only a name.
public enum CreditsVocabulary {

    static let phrases: [String] = [
        // en
        "directed by", "a film by", "produced by", "written by", "screenplay", "music by",
        "executive producer", "director of photography", "edited by", "casting", "starring",
        "presents", "in association with",
        // fr
        "réalisé par", "un film de", "produit par", "scénario", "musique originale",
        "image", "montage", "présente", "avec la participation",
        // de
        "regie", "ein film von", "drehbuch", "produziert von", "kamera", "schnitt",
        // nl
        "geregisseerd door", "een film van", "scenario", "muziek",
        // es / pt / it
        "dirigida por", "una película de", "guion", "producida por", "realização",
        "um filme de", "regia", "un film di", "sceneggiatura",
        // anywhere
        "©", "copyright",
    ]

    public static func matches(_ text: String) -> Bool {
        let folded = text.lowercased()
        return phrases.contains { folded.contains($0) }
    }
}
