import AppKit
import Accelerate
import AlphaSubWaveform

// Ported from the Alpha Console prototype (ConsoleUI/TimelineWaveform.swift)
// by way of AlphaSUB (App/UI/Timeline/TimelineWaveform.swift).
//
// The waveform as a professional editor draws it (Pro Tools, Fairlight,
// Media Composer, Nuendo):
//
// - one column per DEVICE pixel, on the pixel grid, so no edge is blurred by
//   anti-aliasing at 1x or at 2x;
// - per column, the peak (max |sample|) and the RMS of the span of time that
//   column covers, mirrored about a centre line: the peak envelope in the
//   sound colour at half opacity, the RMS core in the full colour;
// - a LINEAR amplitude scale, the row's half-height being 0 dBFS; a column
//   past full scale is held at the edge and marked by a 1 pt warm tip;
// - a 1 px zero line; digital silence leaves the zero line alone; no
//   outline, stroke, rounded cap, gradient or glow, on a neutral background.
//
// The column data comes from the timeline's own analysis
// (`TimelineWaveformStore`, a `MultiChannelPeaks` of peak and RMS at up to
// 120 buckets a second). Columns sit on an ABSOLUTE grid: column k covers
// [k, k + 1) times the seconds per column, whatever the window, so a window
// that scrolls shows the same columns moved by whole pixels.

// MARK: - Column data

/// What one waveform row draws: per device-pixel column, the peak and the
/// RMS (1 = full scale) of the span of time that column covers.
struct WaveformColumns: Equatable {
    var peak: [Float]
    var rms: [Float]
    /// The columns that lie on the media; outside them only the zero line.
    var covered: Range<Int>

    init(peak: [Float], rms: [Float], covered: Range<Int>? = nil) {
        self.peak = peak
        self.rms = rms.count == peak.count ? rms : Array(rms.prefix(peak.count))
            + [Float](repeating: 0, count: max(0, peak.count - rms.count))
        let all = 0..<peak.count
        self.covered = covered.map { $0.clamped(to: all) } ?? all
    }

    var count: Int { peak.count }
}

/// Which channels a row shows.
enum WaveformLane: Hashable {
    /// One channel, 0-based.
    case channel(Int)
    /// Every channel as one row: per column, the loudest channel's peak and
    /// the loudest channel's RMS (an overview, not an electrical mix).
    case loudest
}

extension MultiChannelPeaks {
    /// Columns on the absolute grid: column `firstColumn + i` covers
    /// `[(firstColumn + i), (firstColumn + i + 1)) * secondsPerColumn`.
    ///
    /// A column reads every bucket whose middle lies in its span: the peak is
    /// their max, the RMS the root of their mean square. A column narrower
    /// than a bucket (zoomed in past the analysis) reads the bucket its own
    /// middle falls in, so the shape holds rather than being invented.
    ///
    /// The buckets are spread over `timelineDuration` — the composition's
    /// length — when it is given, and over the analysis's own `duration`
    /// only when it is not. The analysis's duration is what the audio
    /// stream declared, and a package can declare a wrong one: on a 2 h 36
    /// feature it said 42 minutes, and a lane mapped over it stopped at a
    /// quarter of the timeline. The buckets cover the composition, so the
    /// composition's length is the one to map them over.
    ///
    /// For repeated reads of one analysis use a `WaveformColumnReader`, which
    /// keeps what can be worked out once.
    func columns(_ lane: WaveformLane, firstColumn: Int, count: Int, secondsPerColumn: Double,
                 timelineDuration: Double? = nil) -> WaveformColumns {
        WaveformColumnReader.columns(of: self, loudestPeak: nil, lane: lane, firstColumn: firstColumn,
                                     count: count, secondsPerColumn: secondsPerColumn,
                                     timelineDuration: timelineDuration)
    }
}

/// Reads waveform columns out of one analysis, for as long as the timeline
/// shows that analysis.
///
/// The collapsed sound lane draws the LOUDEST channel per column. Read naively
/// that is every channel's every bucket in every column on every redraw —
/// sixteen channels of a feature at fit-all. The per-bucket loudest peak is
/// worked out once here instead (the max of maxes is the same max), and every
/// span is read with vDSP rather than a scalar loop. The RMS stays per channel
/// — the loudest channel's mean square over the column, which a per-bucket
/// maximum would overstate — but is summed with vDSP too.
final class WaveformColumnReader {
    let peaks: MultiChannelPeaks
    private var loudestStore: [Float]?

    init(_ peaks: MultiChannelPeaks) {
        self.peaks = peaks
    }

    /// Per bucket, the largest peak of any channel.
    var loudestPeak: [Float] {
        if let loudestStore { return loudestStore }
        let made = Self.loudestPeak(of: peaks)
        loudestStore = made
        return made
    }

    static func loudestPeak(of data: MultiChannelPeaks) -> [Float] {
        let buckets = data.bucketCount
        guard data.channelCount > 0, buckets > 0 else { return [] }
        var result = Array(data.peaks[0].prefix(buckets))
        if result.count < buckets { result += [Float](repeating: 0, count: buckets - result.count) }
        for channel in 1..<data.channelCount {
            let p = data.peaks[channel]
            let n = min(buckets, p.count)
            guard n > 0 else { continue }
            p.withUnsafeBufferPointer { source in
                result.withUnsafeMutableBufferPointer { acc in
                    vDSP_vmax(acc.baseAddress!, 1, source.baseAddress!, 1, acc.baseAddress!, 1, vDSP_Length(n))
                }
            }
        }
        return result
    }

    /// See `MultiChannelPeaks.columns(_:firstColumn:count:secondsPerColumn:timelineDuration:)`.
    func columns(_ lane: WaveformLane, firstColumn: Int, count: Int, secondsPerColumn: Double,
                 timelineDuration: Double? = nil) -> WaveformColumns {
        let loudest: [Float]? = {
            if case .loudest = lane, peaks.channelCount > 1 { return loudestPeak }
            return nil
        }()
        return Self.columns(of: peaks, loudestPeak: loudest, lane: lane, firstColumn: firstColumn, count: count,
                            secondsPerColumn: secondsPerColumn, timelineDuration: timelineDuration)
    }

    static func columns(of data: MultiChannelPeaks, loudestPeak: [Float]?, lane: WaveformLane, firstColumn: Int,
                        count: Int, secondsPerColumn: Double, timelineDuration: Double? = nil) -> WaveformColumns {
        let n = max(0, count)
        var peak = [Float](repeating: 0, count: n)
        var meanSquare = [Float](repeating: 0, count: n)
        let buckets = data.bucketCount
        // The time the buckets are spread over: the timeline's when known.
        let duration = timelineDuration.flatMap { $0 > 0 && $0.isFinite ? $0 : nil } ?? data.duration
        guard n > 0, buckets > 0, duration > 0, secondsPerColumn > 0, secondsPerColumn.isFinite else {
            return WaveformColumns(peak: peak, rms: meanSquare, covered: 0..<0)
        }
        let channels: [Int]
        switch lane {
        case .channel(let c): channels = c >= 0 && c < data.channelCount ? [c] : []
        case .loudest: channels = Array(0..<data.channelCount)
        }
        // The same time-to-bucket map as `envelope(channel:count:…)`.
        let perSecond = Double(buckets) / duration
        var low = Int.max, high = Int.min
        var spans: [(column: Int, lo: Int, length: Int)] = []
        spans.reserveCapacity(n)
        for i in 0..<n {
            let a = Double(firstColumn + i) * secondsPerColumn
            let b = a + secondsPerColumn
            guard b > 0, a < duration else { continue }
            low = min(low, i)
            high = max(high, i + 1)
            var lo = Int((a * perSecond - 0.5).rounded(.up))
            var hi = Int((b * perSecond - 0.5).rounded(.up))
            lo = min(max(lo, 0), buckets)
            hi = min(max(hi, 0), buckets)
            if hi <= lo {
                lo = min(max(Int(((a + b) / 2 * perSecond).rounded(.down)), 0), buckets - 1)
                hi = lo + 1
            }
            spans.append((i, lo, hi - lo))
        }

        /// The largest value over each span, into `peak` (never below 0).
        func readPeaks(_ values: [Float]) {
            guard values.count >= buckets else { return }
            values.withUnsafeBufferPointer { source in
                let base = source.baseAddress!
                for span in spans {
                    var m: Float = 0
                    vDSP_maxv(base + span.lo, 1, &m, vDSP_Length(span.length))
                    if m > peak[span.column] { peak[span.column] = m }
                }
            }
        }

        if let loudestPeak {
            readPeaks(loudestPeak)
        } else {
            for c in channels { readPeaks(data.peaks[c]) }
        }
        for c in channels {
            let r = data.rms[c]
            guard r.count >= buckets else { continue }
            r.withUnsafeBufferPointer { source in
                let base = source.baseAddress!
                for span in spans {
                    var squares: Float = 0
                    vDSP_svesq(base + span.lo, 1, &squares, vDSP_Length(span.length))
                    let m = squares / Float(span.length)
                    if m > meanSquare[span.column] { meanSquare[span.column] = m }
                }
            }
        }
        var rms = meanSquare
        for i in 0..<n { rms[i] = meanSquare[i].squareRoot() }
        return WaveformColumns(peak: peak, rms: rms, covered: low < high ? low..<high : 0..<0)
    }
}

// MARK: - Look

struct WaveformAppearance: Hashable {
    /// The RMS core; the peak envelope is this colour at `peakOpacity`.
    var color: ThemeColor
    var peakOpacity: Double = 0.5
    /// The 1 pt tip of a column held at the row's edge.
    var clipTip: ThemeColor = Theme.Tokens.warning.darkOnly
    /// The 1 px zero line along the row's centre.
    var zeroLine: ThemeColor = ThemeColor(hex: 0xFFFFFF, alpha: 0.09)

    /// AlphaDCP's sound lane: the sound colour.
    static let sound = WaveformAppearance(color: Theme.Tokens.sound)
}

// MARK: - Pixel grid

/// A rectangle moved onto the device pixel grid, and its size in pixels.
struct WaveformGrid: Equatable {
    let rect: CGRect
    let scale: CGFloat
    let columns: Int
    let rows: Int

    init(rect: CGRect, scale: CGFloat, columns: Int, rows: Int) {
        self.rect = rect
        self.scale = scale
        self.columns = max(0, columns)
        self.rows = max(0, rows)
    }

    /// `rect` snapped to the device pixels of `context`.
    static func make(for rect: CGRect, in context: CGContext) -> WaveformGrid {
        let scale = TimelineDrawing.backingScale(of: context)
        let device = context.convertToDeviceSpace(rect).standardized
        let minX = device.minX.rounded(), minY = device.minY.rounded()
        let pixels = CGRect(x: minX, y: minY, width: max(0, device.maxX.rounded() - minX),
                            height: max(0, device.maxY.rounded() - minY))
        let user = context.convertToUserSpace(pixels).standardized
        guard user.minX.isFinite, user.minY.isFinite else {
            return WaveformGrid(rect: rect, scale: scale, columns: Int(rect.width * scale),
                                rows: Int(rect.height * scale))
        }
        return WaveformGrid(rect: user, scale: scale, columns: Int(pixels.width), rows: Int(pixels.height))
    }

    /// Device pixels of a 1 pt mark: 1 at 1x, 2 at 2x.
    var pointPixels: Int { max(1, Int(scale.rounded())) }
}

// MARK: - Drawing

enum TimelineWaveform {

    /// Under this peak (-60 dBFS) a column is silence: the zero line alone.
    static let silenceLevel: Float = 0.001

    static func verticalMetrics(rows: Int) -> (centre: Int, half: Int) {
        guard rows > 0 else { return (0, 0) }
        let centre = (rows - 1) / 2
        return (centre, min(centre, rows - 1 - centre))
    }

    /// The reach of `value` (1 = full scale) in pixel rows from the centre,
    /// held at `half`; `clipped` when it went past the edge.
    static func extent(_ value: Float, half: Int) -> (pixels: Int, clipped: Bool) {
        let level = value.isFinite ? max(0, value) : 0
        let clipped = level > 1.0001
        let pixels = Int(min(level, 1) * Float(half) + 0.5)
        return (min(max(pixels, 0), half), clipped && half > 0)
    }

    /// The pixels of one row: one column per waveform column, `rows` high,
    /// transparent where nothing is drawn. Per covered column, from the
    /// centre out: the RMS core in the full colour, the peak envelope at
    /// `peakOpacity` beyond it, and a clip tip at the edge of a column held
    /// there. Written straight into memory, one vertical span at a time: no
    /// path, no anti-aliasing.
    static func raster(columns: WaveformColumns, rows: Int, appearance: WaveformAppearance,
                       tipPixels: Int = 1) -> CGImage? {
        let width = columns.count
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard width > 0, rows > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: rows, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: space, bitmapInfo: info),
              let data = context.data else { return nil }
        let (centre, half) = verticalMetrics(rows: rows)
        let tipRows = max(1, tipPixels)
        // Transposed: buffer row `width - 1 - x` holds column x, top pixel
        // first; a 90° clockwise turn puts it at column x, top down.
        guard let zeroed = calloc(rows * width, 4) else { return nil }
        defer { free(zeroed) }
        let transposed = zeroed.bindMemory(to: Int32.self, capacity: rows * width)
        func pixel(_ colour: ThemeColor, opacity: Double) -> Int32 {
            let alpha = min(max(colour.alpha * opacity, 0), 1)
            func byte(_ value: Double) -> UInt32 { UInt32((min(max(value, 0), 1) * 255).rounded()) }
            let value = byte(alpha) << 24 | byte(colour.red * alpha) << 16
                | byte(colour.green * alpha) << 8 | byte(colour.blue * alpha)
            return Int32(bitPattern: value)
        }
        var envelope = pixel(appearance.color, opacity: appearance.peakOpacity)
        var core = pixel(appearance.color, opacity: 1)
        var tip = pixel(appearance.clipTip, opacity: 1)
        func fill(_ value: inout Int32, _ x: Int, _ top: Int, _ bottom: Int) {
            let low = max(0, top), high = min(rows - 1, bottom)
            guard low <= high else { return }
            vDSP_vfilli(&value, transposed + (width - 1 - x) * rows + low, 1, vDSP_Length(high - low + 1))
        }
        for x in columns.covered {
            let peak = columns.peak[x]
            let (peakReach, clipped) = extent(peak, half: half)
            var coreReach = min(extent(columns.rms[x], half: half).pixels, peakReach)
            let tipFrom = clipped ? max(1, peakReach - tipRows + 1) : peakReach + 1
            if clipped { coreReach = min(coreReach, tipFrom - 2) }
            if peakReach >= 1 || peak >= silenceLevel {
                fill(&envelope, x, centre - peakReach, centre + peakReach)
            }
            if coreReach >= 1 { fill(&core, x, centre - coreReach, centre + coreReach) }
            if clipped {
                fill(&tip, x, centre - peakReach, centre - tipFrom)
                fill(&tip, x, centre + tipFrom, centre + peakReach)
            }
        }
        var source = vImage_Buffer(data: UnsafeMutableRawPointer(transposed), height: vImagePixelCount(width),
                                   width: vImagePixelCount(rows), rowBytes: rows * 4)
        var destination = vImage_Buffer(data: data, height: vImagePixelCount(rows), width: vImagePixelCount(width),
                                        rowBytes: context.bytesPerRow)
        var clear: [UInt8] = [0, 0, 0, 0]
        guard vImageRotate90_ARGB8888(&source, &destination, UInt8(kRotate90DegreesClockwise), &clear,
                                      vImage_Flags(kvImageNoFlags)) == kvImageNoError else { return nil }
        return context.makeImage()
    }

    static func drawZeroLine(in context: CGContext, grid: WaveformGrid, appearance: WaveformAppearance) {
        guard grid.columns > 0, grid.rows > 0 else { return }
        let (centre, _) = verticalMetrics(rows: grid.rows)
        context.saveGState()
        context.setShouldAntialias(false)
        context.setFillColor(appearance.zeroLine.cgColor)
        context.fill(CGRect(x: grid.rect.minX, y: grid.rect.minY + CGFloat(centre) / grid.scale,
                            width: grid.rect.width, height: 1 / grid.scale))
        context.restoreGState()
    }

    /// Draws a row image pixel for pixel onto `grid` (flipped context).
    static func blit(_ image: CGImage, in context: CGContext, grid: WaveformGrid) {
        context.saveGState()
        context.clip(to: grid.rect)
        context.setShouldAntialias(false)
        context.interpolationQuality = .none
        context.translateBy(x: grid.rect.minX, y: grid.rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(image.width) / grid.scale,
                                       height: CGFloat(image.height) / grid.scale))
        context.restoreGState()
    }

    /// The first absolute column at the grid's first pixel column for a
    /// window starting at `windowStart`: the nearest whole column, so the
    /// waveform sits within half a pixel of the ruler.
    static func firstColumn(windowStart: Double, secondsPerColumn: Double) -> Int {
        guard secondsPerColumn > 0, windowStart.isFinite else { return 0 }
        let value = (windowStart / secondsPerColumn).rounded()
        return Int(max(min(value, Double(Int.max / 4)), Double(Int.min / 4)))
    }

    /// One row: the zero line, then the columns of `lane` across `grid` for
    /// a window whose time at the grid's left edge is `windowStart`.
    /// - Parameter gain: the vertical gain (×1, ×2, ×4, ×8): the scale stays
    ///   linear, and a column past full scale is held at the edge with its tip.
    static func drawRow(in context: CGContext, grid: WaveformGrid, windowStart: Double, secondsPerColumn: Double,
                        peaks: MultiChannelPeaks?, lane: WaveformLane, appearance: WaveformAppearance,
                        gain: Float = 1) {
        drawRow(in: context, grid: grid, windowStart: windowStart, secondsPerColumn: secondsPerColumn,
                reader: peaks.map(WaveformColumnReader.init), lane: lane, appearance: appearance, gain: gain)
    }

    /// The same, reading through a reader kept for the analysis.
    /// `timelineDuration`: the composition's length, which the buckets are
    /// spread over (see `MultiChannelPeaks.columns`).
    static func drawRow(in context: CGContext, grid: WaveformGrid, windowStart: Double, secondsPerColumn: Double,
                        reader: WaveformColumnReader?, lane: WaveformLane, appearance: WaveformAppearance,
                        gain: Float = 1, timelineDuration: Double? = nil) {
        guard grid.columns > 0, grid.rows > 0 else { return }
        drawZeroLine(in: context, grid: grid, appearance: appearance)
        guard let reader, secondsPerColumn > 0, secondsPerColumn.isFinite, windowStart.isFinite else { return }
        let first = firstColumn(windowStart: windowStart, secondsPerColumn: secondsPerColumn)
        var columns = reader.columns(lane, firstColumn: first, count: grid.columns,
                                     secondsPerColumn: secondsPerColumn, timelineDuration: timelineDuration)
        if gain != 1 {
            columns = WaveformColumns(peak: columns.peak.map { $0 * gain }, rms: columns.rms.map { $0 * gain },
                                      covered: columns.covered)
        }
        guard !columns.covered.isEmpty,
              let image = raster(columns: columns, rows: grid.rows, appearance: appearance,
                                 tipPixels: grid.pointPixels) else { return }
        blit(image, in: context, grid: grid)
    }
}
