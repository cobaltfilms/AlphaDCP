import Foundation
import CoreGraphics

// MARK: - Credits detection: what is measured on one picture
//
// Detecting credits comes down to a handful of measurements on a small
// greyscale picture: how much of it is black, how uniform the rest is, where
// the text is, and whether the whole thing is sliding upwards. Everything in
// this file is plain arithmetic on a `LumaPlane`, so the detector can be
// tested with pictures drawn in a test, without a decoder, Vision or a movie.
//
// Two sources feed it — a JPEG 2000 track file (DCDM X'Y'Z', decoded by
// Grok) and a linked video (Rec.709-ish RGB, decoded by AVFoundation) — and
// their code values mean different things. A 12-bit DCDM Y' of 0.5 is about
// 8 cd/m²; an 8-bit video Y' of 0.5 is about 9% of peak. Every threshold is
// therefore stated in LINEAR LIGHT relative to peak white, and both sources
// are brought there through their own transfer function first. A threshold
// tuned on one would otherwise be wrong on the other, silently.

/// A small single-channel picture in linear light, relative to peak white:
/// 0 is black, 1 is reference white (48 cd/m² for DCDM, 100% for video).
public struct LumaPlane: Sendable, Equatable {
    public let width: Int
    public let height: Int
    /// Row-major, top row first.
    public var pixels: [Float]

    public init(width: Int, height: Int, pixels: [Float]) {
        precondition(width >= 0 && height >= 0 && pixels.count == width * height,
                     "LumaPlane: \(pixels.count) pixels for \(width)×\(height)")
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    public init(width: Int, height: Int, value: Float = 0) {
        self.init(width: width, height: height,
                  pixels: [Float](repeating: value, count: max(0, width * height)))
    }

    public subscript(x: Int, y: Int) -> Float {
        get { pixels[y * width + x] }
        set { pixels[y * width + x] = newValue }
    }

    /// Box-filtered down by a whole factor. Credits are measured at about
    /// 500 pixels across; the text finder wants twice that, so both come from
    /// one decode.
    public func downsampled(by factor: Int) -> LumaPlane {
        guard factor > 1, width >= factor, height >= factor else { return self }
        let w = width / factor, h = height / factor
        let scale = 1 / Float(factor * factor)
        var out = [Float](repeating: 0, count: w * h)
        pixels.withUnsafeBufferPointer { src in
            for y in 0..<h {
                for x in 0..<w {
                    var sum: Float = 0
                    for dy in 0..<factor {
                        let row = (y * factor + dy) * width + x * factor
                        for dx in 0..<factor { sum += src[row + dx] }
                    }
                    out[y * w + x] = sum * scale
                }
            }
        }
        return LumaPlane(width: w, height: h, pixels: out)
    }

    /// The pixel ranges a normalised (top-left origin) rectangle covers.
    /// Never empty for a non-empty plane: a rectangle thinner than a pixel
    /// still covers the pixel it falls in.
    public func pixelRanges(of rect: CGRect) -> (x: Range<Int>, y: Range<Int>) {
        func range(_ lo: CGFloat, _ hi: CGFloat, _ size: Int) -> Range<Int> {
            guard size > 0 else { return 0..<0 }
            let a = min(max(0, Int((lo * CGFloat(size)).rounded(.down))), size - 1)
            let b = min(max(a + 1, Int((hi * CGFloat(size)).rounded(.up))), size)
            return a..<b
        }
        return (range(rect.minX, rect.maxX, width), range(rect.minY, rect.maxY, height))
    }
}

/// How a decoded code value becomes light.
public enum LumaTransfer: Sendable, Equatable {
    /// DCDM Y' (SMPTE ST 428-1): Y = 52.37 · (Y')^2.6 cd/m², made relative to
    /// the 48 cd/m² reference white.
    case dcdm
    /// Display-referred video: BT.1886, γ 2.4, over full-range code values.
    case video

    /// Code value → linear light, for `levels` code values (4096 for a 12-bit
    /// track file, 256 for 8-bit video).
    public func table(levels: Int) -> [Float] {
        let top = Float(max(1, levels - 1))
        return (0..<max(1, levels)).map { code in
            let v = Float(code) / top
            switch self {
            case .dcdm:  return powf(v, 2.6) * 52.37 / 48
            case .video: return powf(v, 2.4)
            }
        }
    }
}

extension LumaPlane {
    /// One component of a planar, little-endian 16-bit frame (Grok `rawl`).
    /// For DCDM the luminance is component 1 (Y') of X'Y'Z', which is why no
    /// colour conversion is needed to measure a track file.
    public static func fromPlanar16(_ data: Data, width: Int, height: Int,
                                    component: Int, precision: Int,
                                    transfer: LumaTransfer) -> LumaPlane? {
        let count = width * height
        guard count > 0, data.count >= (component + 1) * count * 2 else { return nil }
        let table = transfer.table(levels: 1 << min(16, max(1, precision)))
        let maxCode = table.count - 1
        var pixels = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: UInt16.self)
            let base = component * count
            for i in 0..<count {
                pixels[i] = table[min(maxCode, Int(UInt16(littleEndian: samples[base + i])))]
            }
        }
        return LumaPlane(width: width, height: height, pixels: pixels)
    }

    /// Luma of an 8-bit BGRA picture (what AVFoundation hands back), by the
    /// Rec.709 weights on the encoded values, then through `transfer`.
    /// `region` is the part of the picture to keep, in its pixels.
    public static func fromBGRA(_ base: UnsafeRawPointer, width: Int, height: Int,
                                bytesPerRow: Int, region: CGRect? = nil,
                                transfer: LumaTransfer = .video) -> LumaPlane {
        let full = CGRect(x: 0, y: 0, width: width, height: height)
        let r = (region ?? full).intersection(full).integral
        let x0 = Int(r.minX), y0 = Int(r.minY)
        let w = max(0, Int(r.width)), h = max(0, Int(r.height))
        let table = transfer.table(levels: 256)
        var pixels = [Float](repeating: 0, count: w * h)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        for y in 0..<h {
            let row = bytes + (y0 + y) * bytesPerRow + x0 * 4
            for x in 0..<w {
                let b = Float(row[x * 4]), g = Float(row[x * 4 + 1]), rr = Float(row[x * 4 + 2])
                let code = Int((0.2126 * rr + 0.7152 * g + 0.0722 * b).rounded())
                pixels[y * w + x] = table[min(255, max(0, code))]
            }
        }
        return LumaPlane(width: w, height: h, pixels: pixels)
    }

    /// An 8-bit greyscale image for Vision and for thumbnails, gamma-encoded
    /// (γ 1/2.4) so dark text on black stays visible.
    public func grayImage() -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height)
        for i in 0..<pixels.count {
            let v = powf(min(1, max(0, pixels[i])), 1 / 2.4)
            bytes[i] = UInt8((v * 255).rounded())
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                       bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true,
                       intent: .defaultIntent)
    }
}

// MARK: - Per-frame measurements

/// What one sampled frame looks like, reduced to the numbers the detector
/// reasons about.
public struct CreditsFrameFeatures: Sendable, Equatable {
    public var meanLuma: Float
    /// Share of the active picture darker than `CreditsTuning.darkLevel`.
    public var darkFraction: Float
    /// Share brighter than `CreditsTuning.litLevel` — "any intensity" in
    /// ST 2067-3's sense. A fade from black is lit from its first frame on.
    public var litFraction: Float
    /// Share of pixels in the two fullest histogram bins: near 1 for a card
    /// on a flat background, low for photographed picture. The low-entropy
    /// idea, for credits on colour rather than on black.
    public var dominantBinShare: Float
    /// `CreditsFeatureExtractor.histogramBins` bins over gamma-encoded luma.
    public var histogram: [Float]
    /// Text found in the frame, normalised to the whole frame, origin at the
    /// top left. Already stripped of what looks like a burned-in subtitle.
    public var textBoxes: [CGRect]
    /// Area of `textBoxes` over the area of the active picture.
    public var textCoverage: Float
    /// Brightest value in the active picture (on the box-filtered analysis
    /// plane, so one hot pixel does not count). The last trace of a fade.
    public var peak: Float

    public init(meanLuma: Float = 0, darkFraction: Float = 1, litFraction: Float = 0,
                dominantBinShare: Float = 1, histogram: [Float] = [],
                textBoxes: [CGRect] = [], textCoverage: Float = 0, peak: Float = 0) {
        self.meanLuma = meanLuma
        self.darkFraction = darkFraction
        self.litFraction = litFraction
        self.dominantBinShare = dominantBinShare
        self.histogram = histogram
        self.textBoxes = textBoxes
        self.textCoverage = textCoverage
        self.peak = peak
    }

    public var hasText: Bool { !textBoxes.isEmpty }
}

public enum CreditsFeatureExtractor {

    public static let histogramBins = 16

    /// Measure `plane` inside `active` (normalised, top-left origin).
    /// `textBoxes` come from the text finder, normalised to the whole frame.
    /// `keepLowText` keeps text the subtitle rule would drop — for a picture
    /// the caller has seen rising, see `withoutSubtitles`.
    public static func features(of plane: LumaPlane, active: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
                                textBoxes: [CGRect], tuning: CreditsTuning = .default,
                                keepLowText: Bool = false) -> CreditsFrameFeatures {
        let (xs, ys) = plane.pixelRanges(of: active)
        let count = xs.count * ys.count
        guard count > 0 else { return CreditsFrameFeatures() }

        var sum: Float = 0
        var peak: Float = 0
        var dark = 0, lit = 0
        var histogram = [Float](repeating: 0, count: histogramBins)
        plane.pixels.withUnsafeBufferPointer { px in
            for y in ys {
                let row = y * plane.width
                for x in xs {
                    let v = px[row + x]
                    sum += v
                    peak = max(peak, v)
                    if v < tuning.darkLevel { dark += 1 }
                    if v > tuning.litLevel { lit += 1 }
                    histogram[bin(v)] += 1
                }
            }
        }
        let n = Float(count)
        for i in histogram.indices { histogram[i] /= n }
        let top2 = histogram.sorted(by: >).prefix(2).reduce(0, +)

        let boxes = keepLowText ? textBoxes : withoutSubtitles(textBoxes, tuning: tuning)
        return CreditsFrameFeatures(
            meanLuma: sum / n,
            darkFraction: Float(dark) / n,
            litFraction: Float(lit) / n,
            dominantBinShare: top2,
            histogram: histogram,
            textBoxes: boxes,
            textCoverage: coverage(of: boxes, in: active),
            peak: peak)
    }

    /// Histogram bin of a linear value, on the gamma-encoded scale so dark
    /// tones — where most of a film lives — are not all one bin.
    static func bin(_ linear: Float) -> Int {
        let encoded = powf(min(1, max(0, linear)), 1 / 2.4)
        return min(histogramBins - 1, Int(encoded * Float(histogramBins)))
    }

    /// Burned-in subtitles look exactly like credits to a text finder. Text
    /// that sits only in the bottom of the frame, in a line or two, is taken
    /// to be a subtitle and dropped; a credit card or roll has more lines, or
    /// text higher up.
    ///
    /// Except for one second of every film: a roll entering from the bottom
    /// is also a line or two in the bottom fifth, and dropping it put FFMC
    /// that second late. The difference is that subtitles do not move, so a
    /// caller that has measured the picture rising keeps the text.
    static func withoutSubtitles(_ boxes: [CGRect], tuning: CreditsTuning) -> [CGRect] {
        let floor = 1 - tuning.subtitleRegionFraction
        let low = boxes.filter { $0.midY >= floor }
        guard !low.isEmpty, low.count == boxes.count, low.count < tuning.subtitleMaxLines else {
            return boxes
        }
        return []
    }

    static func coverage(of boxes: [CGRect], in active: CGRect) -> Float {
        let area = active.width * active.height
        guard area > 0 else { return 0 }
        let covered = boxes.reduce(CGFloat(0)) { total, box in
            let clipped = box.intersection(active)
            return clipped.isNull ? total : total + clipped.width * clipped.height
        }
        return Float(min(1, covered / area))
    }

    // MARK: Active picture

    /// The part of the frame that is picture rather than matte: rows and
    /// columns at the edges that stay black in EVERY plane given are taken
    /// off, at most `maxMatteFraction` from each side.
    ///
    /// Measured over the whole scan window, not one frame: on a credit roll
    /// most of any single frame is black, and a per-frame matte would crop
    /// the roll to whatever text happened to be on screen.
    public static func activeArea(of planes: [LumaPlane], tuning: CreditsTuning = .default) -> CGRect {
        guard let first = planes.first, first.width > 0, first.height > 0,
              planes.allSatisfy({ $0.width == first.width && $0.height == first.height })
        else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        let w = first.width, h = first.height
        var rowMax = [Float](repeating: 0, count: h)
        var colMax = [Float](repeating: 0, count: w)
        for plane in planes {
            plane.pixels.withUnsafeBufferPointer { px in
                for y in 0..<h {
                    var rowSum: Float = 0
                    for x in 0..<w {
                        let v = px[y * w + x]
                        rowSum += v
                        colMax[x] = max(colMax[x], v)
                    }
                    rowMax[y] = max(rowMax[y], rowSum / Float(w))
                }
            }
        }
        func inset(_ values: [Float], fromStart: Bool) -> Int {
            let limit = Int(Float(values.count) * tuning.maxMatteFraction)
            var n = 0
            while n < limit {
                let v = fromStart ? values[n] : values[values.count - 1 - n]
                if v > tuning.matteLevel { break }
                n += 1
            }
            return n
        }
        let top = inset(rowMax, fromStart: true), bottom = inset(rowMax, fromStart: false)
        let left = inset(colMax, fromStart: true), right = inset(colMax, fromStart: false)
        return CGRect(x: CGFloat(left) / CGFloat(w), y: CGFloat(top) / CGFloat(h),
                      width: CGFloat(w - left - right) / CGFloat(w),
                      height: CGFloat(h - top - bottom) / CGFloat(h))
    }

    // MARK: Motion

    /// Mean luma of every row of the active picture, top to bottom.
    public static func rowProfile(_ plane: LumaPlane, active: CGRect) -> [Float] {
        let (xs, ys) = plane.pixelRanges(of: active)
        guard !xs.isEmpty else { return [] }
        return plane.pixels.withUnsafeBufferPointer { px in
            ys.map { y in
                var s: Float = 0
                for x in xs { s += px[y * plane.width + x] }
                return s / Float(xs.count)
            }
        }
    }

    /// Mean luma of every column of the active picture, left to right.
    public static func columnProfile(_ plane: LumaPlane, active: CGRect) -> [Float] {
        let (xs, ys) = plane.pixelRanges(of: active)
        guard !ys.isEmpty else { return [] }
        return plane.pixels.withUnsafeBufferPointer { px in
            xs.map { x in
                var s: Float = 0
                for y in ys { s += px[y * plane.width + x] }
                return s / Float(ys.count)
            }
        }
    }

    /// How far the content of profile `a` moved to become profile `b`, and
    /// how well the two match once aligned.
    ///
    /// A positive shift means the content moved towards index 0 — UP, for a
    /// row profile: row `i` of `b` shows what row `i + shift` of `a` showed.
    /// That is what a credit roll does, so a roll reads as a steady positive
    /// shift with a high correlation.
    ///
    /// Zero-mean normalised cross-correlation over the overlap, best whole
    /// shift refined to a fraction of a pixel with a parabola through its
    /// neighbours. A flat profile (a black frame) matches nothing: its
    /// correlation is 0, not 1, so black can never pass for a roll.
    public static func shift(from a: [Float], to b: [Float], maxShift: Int) -> (shift: Float, ncc: Float) {
        let n = min(a.count, b.count)
        guard n >= 8 else { return (0, 0) }
        let limit = min(maxShift, n / 2)
        var scores = [Float](repeating: -2, count: 2 * limit + 1)
        a.withUnsafeBufferPointer { pa in
            b.withUnsafeBufferPointer { pb in
                for s in -limit...limit {
                    let lo = max(0, -s), hi = min(n, n - s)
                    let m = hi - lo
                    guard m >= n / 2 else { continue }
                    var ma: Float = 0, mb: Float = 0
                    for i in lo..<hi { ma += pa[i + s]; mb += pb[i] }
                    ma /= Float(m); mb /= Float(m)
                    var cov: Float = 0, va: Float = 0, vb: Float = 0
                    for i in lo..<hi {
                        let da = pa[i + s] - ma, db = pb[i] - mb
                        cov += da * db; va += da * da; vb += db * db
                    }
                    let denom = (va * vb).squareRoot()
                    scores[s + limit] = denom > 1e-9 ? cov / denom : 0
                }
            }
        }
        guard let best = scores.indices.max(by: { scores[$0] < scores[$1] }),
              scores[best] > -2 else { return (0, 0) }
        var fraction: Float = 0
        if best > 0, best < scores.count - 1, scores[best - 1] > -2, scores[best + 1] > -2 {
            let l = scores[best - 1], c = scores[best], r = scores[best + 1]
            let curvature = l - 2 * c + r
            if curvature < 0 { fraction = min(0.5, max(-0.5, 0.5 * (l - r) / curvature)) }
        }
        return (Float(best - limit) + fraction, max(0, scores[best]))
    }

    /// Brightest value in the active picture. Refinement measures it on the
    /// FULL plane: halved, the thin strokes of a dim copyright line average
    /// away into the black around them, and the fade seems to end early.
    public static func peak(of plane: LumaPlane, active: CGRect) -> Float {
        let (xs, ys) = plane.pixelRanges(of: active)
        var peak: Float = 0
        plane.pixels.withUnsafeBufferPointer { px in
            for y in ys {
                let row = y * plane.width
                for x in xs { peak = max(peak, px[row + x]) }
            }
        }
        return peak
    }

    /// L1 distance between two normalised histograms, 0…1. A hard cut is a
    /// spike in this between two neighbouring frames.
    public static func histogramDistance(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var d: Float = 0
        for i in a.indices { d += abs(a[i] - b[i]) }
        return d / 2
    }

    /// Mean absolute difference of two same-sized planes inside `active`.
    public static func meanAbsoluteDifference(_ a: LumaPlane, _ b: LumaPlane, active: CGRect) -> Float {
        guard a.width == b.width, a.height == b.height else { return 1 }
        let (xs, ys) = a.pixelRanges(of: active)
        let count = xs.count * ys.count
        guard count > 0 else { return 0 }
        var sum: Float = 0
        for y in ys {
            for x in xs { sum += abs(a[x, y] - b[x, y]) }
        }
        return sum / Float(count)
    }
}
