import XCTest
import AppKit
import AlphaSubDCPRead
import AlphaSubDCPNaming
import AlphaSubWaveform
import AlphaDCPKit
@testable import AlphaDCPApp

/// Main-thread cost of the reel timeline on a feature-length composition built
/// in memory: 6 reels × 20 min at 24 fps, 16 channels of synthetic peaks at
/// the rate the waveform store really produces for that length, ~900 cues
/// with text, and markers. Drawn at 1600 pt wide at 2x into a bitmap in the
/// main display's colour space, as a window's backing store would be.
///
/// On demand — it prints numbers, it does not judge them (timings on a shared
/// machine are not a test):
///
///     ALPHADCP_TIMELINE_BENCH=1 swift test --filter ReelTimelinePerformanceTests/testBenchmark
@MainActor
final class ReelTimelinePerformanceTests: XCTestCase {

    static let width: CGFloat = 1600
    static let scale: CGFloat = 2
    static let reelSeconds = 20.0 * 60
    static let reelCount = 6
    static let rate = 24

    // MARK: Fixture

    static func composition(reelSeconds: Double = reelSeconds) -> DCPComposition {
        let frames = Int(reelSeconds) * rate
        var reels: [DCPReel] = []
        for i in 0..<reelCount {
            var picture = DCPAssetRef(kind: .picture, editRateNum: rate, intrinsicDuration: frames,
                                      duration: frames, filePath: "/nonexistent/alphadcp-bench/picture-\(i).mxf")
            picture.aspectRaw = "1998 1080"
            let sound = DCPAssetRef(kind: .sound, editRateNum: rate, intrinsicDuration: frames, duration: frames,
                                    filePath: "/nonexistent/alphadcp-bench/sound-\(i).mxf")
            let subtitle = DCPAssetRef(kind: .subtitle, editRateNum: rate, intrinsicDuration: frames,
                                       duration: frames)
            reels.append(DCPReel(picture: picture, sound: sound, subtitle: subtitle))
        }
        return DCPComposition(standard: .smpte, title: "Bench", editRateNum: rate, reels: reels)
    }

    /// 16 channels at the waveform store's budgeted rate for this length.
    static func peaks(duration: Double, channels: Int = 16) -> MultiChannelPeaks {
        let requested = Int((duration * MultiChannelWaveformAnalyzer.defaultBucketsPerSecond).rounded())
        let buckets = max(1, min(requested, MultiChannelWaveformAnalyzer.bucketBudget / channels))
        var peaks: [[Float]] = []
        var rms: [[Float]] = []
        var seed: UInt32 = 0x9E37_79B9
        for c in 0..<channels {
            var p = [Float](repeating: 0, count: buckets)
            var r = [Float](repeating: 0, count: buckets)
            let level: Float = c == 3 ? 0.05 : (c < 3 ? 0.6 : 0.3)
            for b in 0..<buckets {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                let noise = Float(seed >> 8) / Float(1 << 24)
                let env = 0.5 + 0.5 * sin(Float(b) * 0.0007 + Float(c))
                p[b] = level * env * (0.6 + 0.4 * noise)
                r[b] = p[b] * 0.45
            }
            peaks.append(p)
            rms.append(r)
        }
        return MultiChannelPeaks(channelCount: channels, sampleRate: 48_000, duration: duration,
                                 bucketsPerSecond: Double(buckets) / duration, peaks: peaks, rms: rms)
    }

    static func cues(duration: Double) -> (spans: [(start: Double, end: Double)], texts: [String]) {
        var spans: [(start: Double, end: Double)] = []
        var texts: [String] = []
        var t = 4.0
        var i = 0
        while t + 3 < duration {
            spans.append((t, t + 2.6 + Double(i % 3) * 0.7))
            texts.append("Line \(i + 1): the dialogue runs on a little\nand takes a second line")
            t += 8
            i += 1
        }
        return (spans, texts)
    }

    static func markers(reelSeconds: Double = reelSeconds) -> [Int: [DCPMarker]] {
        var sets: [Int: [DCPMarker]] = [:]
        sets[0] = [DCPMarker(label: .ffoc, offsetEditUnits: 1), DCPMarker(label: .fftc, offsetEditUnits: 2400)]
        sets[reelCount - 1] = [DCPMarker(label: .lfoc, offsetEditUnits: Int(reelSeconds) * rate - 1)]
        return sets
    }

    final class Clock { var time: Double = 0 }

    func makeView(expanded: Bool, clock: Clock, reelSeconds: Double = reelSeconds,
                  width: CGFloat = width) -> ReelTimelineNSView {
        let composition = Self.composition(reelSeconds: reelSeconds)
        let duration = reelSeconds * Double(Self.reelCount)
        let cues = Self.cues(duration: duration)
        let view = ReelTimelineNSView(frame: .zero)
        view.composition = composition
        view.markerSets = Self.markers(reelSeconds: reelSeconds)
        view.cuesForTimeline = cues.spans
        view.cueTextsForTimeline = cues.texts
        view.waveformPeaks = Self.peaks(duration: duration)
        view.soundExpanded = expanded
        view.timeProvider = { clock.time }
        view.frame = NSRect(x: 0, y: 0, width: width, height: view.requiredHeight)
        view.inputsDidChange()
        return view
    }

    /// What `updateNSView` does with new inputs.
    func push(_ view: ReelTimelineNSView) {
        view.inputsDidChange()
    }

    /// A destination like a window's backing store: BGRA in the screen's
    /// colour space, at 2x, unflipped.
    func makeDestination(for view: NSView) -> CGContext {
        let space = ProcessInfo.processInfo.environment["ALPHADCP_TIMELINE_BENCH_SRGB"] != nil
            ? CGColorSpace(name: CGColorSpace.sRGB)! : CGDisplayCopyColorSpace(CGMainDisplayID())
        let ctx = CGContext(data: nil, width: Int(view.bounds.width * Self.scale),
                            height: Int(view.bounds.height * Self.scale), bitsPerComponent: 8, bytesPerRow: 0,
                            space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                | CGBitmapInfo.byteOrder32Little.rawValue)!
        ctx.scaleBy(x: Self.scale, y: Self.scale)
        return ctx
    }

    /// One `draw(_:)` of `rect` into `ctx`, clipped to it as AppKit clips a
    /// partial redraw. Returns milliseconds.
    @discardableResult
    func draw(_ view: NSView, into ctx: CGContext, rect: NSRect? = nil) -> Double {
        let dirty = rect ?? view.bounds
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        ctx.saveGState()
        ctx.clip(to: dirty)
        let start = CFAbsoluteTimeGetCurrent()
        view.draw(dirty)
        let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000
        ctx.restoreGState()
        NSGraphicsContext.current = previous
        return ms
    }

    struct Stats: CustomStringConvertible {
        let samples: [Double]
        var median: Double { samples.sorted()[samples.count / 2] }
        var max: Double { samples.max() ?? 0 }
        var description: String { String(format: "median %7.2f ms   max %7.2f ms   (n=%d)", median, max, samples.count) }
    }

    // MARK: Benchmark (on demand)

    private func row(_ title: String) -> String {
        ("  " + title).padding(toLength: 40, withPad: " ", startingAt: 0)
    }

    func testBenchmark() throws {
        guard ProcessInfo.processInfo.environment["ALPHADCP_TIMELINE_BENCH"] != nil else {
            throw XCTSkip("set ALPHADCP_TIMELINE_BENCH=1")
        }
        let expandedKey = "alphadcp.timeline.soundExpanded"
        let was = UserDefaults.standard.object(forKey: expandedKey)
        defer { UserDefaults.standard.set(was, forKey: expandedKey) }

        var report: [String] = []
        for expanded in [false, true] {
            let clock = Clock()
            let view = makeView(expanded: expanded, clock: clock)
            let ctx = makeDestination(for: view)
            let label = expanded ? "expanded (16 rows)" : "collapsed (loudest)"
            report.append("— \(label), \(Int(view.bounds.width))×\(Int(view.bounds.height)) pt at \(Int(Self.scale))x")

            // (a) Full rebuild at fit-all and at a tight zoom.
            for (name, start, duration) in [("fit-all", 0.0, 0.0), ("zoom 10 s", 3600.0, 10.0)] {
                view.visibleStart = start
                view.visibleDuration = duration
                clock.time = start + duration * 0.5 + 1
                push(view)
                draw(view, into: ctx)   // warm
                var samples: [Double] = []
                for _ in 0..<7 {
                    view.invalidateLayers()
                    samples.append(draw(view, into: ctx))
                }
                report.append(row("(a) full rebuild, \(name):") + "\(Stats(samples: samples))")
            }
            // (a') One strip tile (512 device pixels), as a scroll renders it.
            do {
                view.visibleStart = 3600
                view.visibleDuration = 10
                push(view)
                draw(view, into: ctx)
                var samples: [Double] = []
                for _ in 0..<7 {
                    let start = CFAbsoluteTimeGetCurrent()
                    view.renderTileAheadForBenchmark()
                    samples.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
                }
                report.append(row("(a') one strip tile, 10 s:") + "\(Stats(samples: samples))")
            }

            // (b) Follow-scroll at 10 s: the window moves one frame a tick,
            // 30 s of it. Between ticks the run loop turns, as in the app,
            // and the tiles ahead are rendered there.
            view.visibleStart = 3600
            view.visibleDuration = 10
            push(view)
            draw(view, into: ctx)
            RunLoop.main.run(until: Date())
            var follow: [Double] = []
            var pushes: [Double] = []
            var idle: [Double] = []
            var inFrame = 0, between = 0
            for _ in 0..<720 {
                view.visibleStart += 1.0 / 24
                clock.time = view.visibleStart + 9
                var count = view.stripRenderCount
                let start = CFAbsoluteTimeGetCurrent()
                push(view)
                pushes.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
                follow.append(draw(view, into: ctx))
                inFrame += view.stripRenderCount - count
                count = view.stripRenderCount
                let turn = CFAbsoluteTimeGetCurrent()
                RunLoop.main.run(until: Date())
                if view.stripRenderCount > count { idle.append((CFAbsoluteTimeGetCurrent() - turn) * 1000) }
                between += view.stripRenderCount - count
            }
            report.append(row("(b) follow-scroll step, 10 s:") + "\(Stats(samples: follow))"
                          + "  tiles rendered in a frame: \(inFrame)")
            report.append(row("    inputsDidChange (updateNSView):") + "\(Stats(samples: pushes))")
            if !idle.isEmpty {
                report.append(row("    run-loop turns that prefetch:") + "\(Stats(samples: idle))"
                              + "  tiles: \(between)")
            }

            // (c) Per-frame, playhead only, at fit-all and at 10 s.
            for (name, start, duration) in [("fit-all", 0.0, 0.0), ("zoom 10 s", 3600.0, 10.0)] {
                view.visibleStart = start
                view.visibleDuration = duration
                clock.time = start + 1
                push(view)
                draw(view, into: ctx)
                var full: [Double] = []
                var partial: [Double] = []
                for _ in 0..<120 {
                    let before = view.playheadDirtyRect(at: clock.time)
                    clock.time += 1.0 / 24
                    full.append(draw(view, into: ctx))
                    clock.time += 1.0 / 24
                    let after = view.playheadDirtyRect(at: clock.time)
                    let dirty = [before, after].compactMap { $0 }.reduce(CGRect.null) { $0.union($1) }
                    partial.append(draw(view, into: ctx, rect: dirty.isNull ? view.bounds : dirty))
                }
                report.append(row("(c) per-frame, \(name), full:") + "\(Stats(samples: full))")
                report.append(row("(c) per-frame, \(name), repaint:") + "\(Stats(samples: partial))")
            }
        }
        let text = report.joined(separator: "\n")
        print("\nREEL TIMELINE BENCHMARK\n" + text + "\n")
        if let out = ProcessInfo.processInfo.environment["ALPHADCP_TIMELINE_BENCH_OUT"] {
            try text.write(toFile: out, atomically: true, encoding: .utf8)
        }
    }
}

// MARK: - The caches draw what a fresh render draws (always run)

@MainActor
final class ReelTimelineLayerTests: XCTestCase {
    typealias Fixture = ReelTimelinePerformanceTests

    private var expandedWas: Any?
    override func setUp() async throws {
        expandedWas = UserDefaults.standard.object(forKey: "alphadcp.timeline.soundExpanded")
    }
    override func tearDown() async throws {
        UserDefaults.standard.set(expandedWas, forKey: "alphadcp.timeline.soundExpanded")
    }

    /// Three one-minute reels, 16 channels, a view 900 pt wide at 2x.
    private func make(_ clock: Fixture.Clock, expanded: Bool = true) -> (ReelTimelineNSView, Fixture) {
        let fixture = Fixture()
        let view = fixture.makeView(expanded: expanded, clock: clock, reelSeconds: 60, width: 900)
        return (view, fixture)
    }

    private func pixels(_ ctx: CGContext) -> [UInt8] {
        let count = ctx.bytesPerRow * ctx.height
        return Array(UnsafeBufferPointer(start: ctx.data!.assumingMemoryBound(to: UInt8.self), count: count))
    }

    /// Bytes that differ, outside the columns `excluding` (view points).
    private func differences(_ a: [UInt8], _ b: [UInt8], bytesPerRow: Int, excluding: ClosedRange<CGFloat>? = nil,
                             scale: CGFloat = 2) -> Int {
        let same = a.count == b.count && a.withUnsafeBytes { pa in
            b.withUnsafeBytes { pb in memcmp(pa.baseAddress!, pb.baseAddress!, pa.count) == 0 }
        }
        if same { return 0 }
        var count = 0
        for i in 0..<min(a.count, b.count) where a[i] != b[i] {
            let x = CGFloat((i % bytesPerRow) / 4) / scale
            if let excluding, excluding.contains(x) { continue }
            count += 1
        }
        return count
    }

    func testAFollowScrollTranslatesTheStripAndDrawsWhatAFreshRenderDraws() {
        let clock = Fixture.Clock()
        let (view, fixture) = make(clock)
        let ctx = fixture.makeDestination(for: view)
        view.visibleDuration = 10
        view.visibleStart = 60
        clock.time = 20   // playhead out of view: only the lanes are compared
        fixture.push(view)
        fixture.draw(view, into: ctx)
        let pixel = 10.0 / (Double(view.bounds.width - 90) * 2)
        view.visibleStart += 80 * pixel
        fixture.push(view)
        fixture.draw(view, into: ctx)
        let renders = view.stripRenderCount
        // Steps of whole device pixels only translate the tiles.
        for _ in 0..<40 {
            view.visibleStart += 8 * pixel
            fixture.push(view)
            fixture.draw(view, into: ctx)
        }
        // 280 device pixels of travel: at most the one or two tiles that came
        // into view, never the view's dozen again.
        XCTAssertLessThanOrEqual(view.stripRenderCount - renders, 2, "a scroll renders only the tiles it reveals")

        let fresh = ReelTimelineNSView(frame: view.frame)
        fresh.composition = view.composition
        fresh.markerSets = view.markerSets
        fresh.cuesForTimeline = view.cuesForTimeline
        fresh.cueTextsForTimeline = view.cueTextsForTimeline
        fresh.waveformPeaks = view.waveformPeaks
        fresh.timeProvider = { clock.time }
        fresh.visibleDuration = 10
        fresh.visibleStart = view.visibleStart
        fresh.inputsDidChange()
        let freshCtx = fixture.makeDestination(for: fresh)
        fixture.draw(fresh, into: freshCtx)
        // Exact after a travel of whole points. (After an odd number of
        // device pixels a ruler label may sit half a point off its rounded
        // place: labels are put on whole points of the tile they are in.)
        XCTAssertEqual(differences(pixels(ctx), pixels(freshCtx), bytesPerRow: ctx.bytesPerRow), 0)
    }

    func testThePlayheadRepaintCoversWhatItDraws() {
        let clock = Fixture.Clock()
        let (view, fixture) = make(clock, expanded: false)
        // At fit-all the playhead crosses ruler labels as it moves.
        clock.time = 1
        let ctx = fixture.makeDestination(for: view)
        fixture.draw(view, into: ctx)
        for step in 0..<40 {
            let before = view.playheadDirtyRect(at: clock.time)
            clock.time += 2.3
            let after = view.playheadDirtyRect(at: clock.time)
            let dirty = [before, after].compactMap { $0 }.reduce(CGRect.null) { $0.union($1) }
            fixture.draw(view, into: ctx, rect: dirty.isNull ? .zero : dirty)
            // A full draw at the same time must change nothing.
            let partial = pixels(ctx)
            fixture.draw(view, into: ctx)
            XCTAssertEqual(differences(partial, pixels(ctx), bytesPerRow: ctx.bytesPerRow), 0,
                           "step \(step), repainted \(dirty)")
        }
    }

    func testAnInputThatChangesNothingDoesNotRepaint() {
        let clock = Fixture.Clock()
        let (view, fixture) = make(clock, expanded: false)
        let ctx = fixture.makeDestination(for: view)
        fixture.draw(view, into: ctx)
        let requests = view.repaintRequests
        view.cuesForTimeline = Array(view.cuesForTimeline)
        let same = view.composition
        view.composition = same
        view.inputsDidChange()
        XCTAssertEqual(view.repaintRequests, requests, "same inputs, no repaint")
        view.selection = [1]
        view.inputsDidChange()
        XCTAssertEqual(view.repaintRequests, requests + 1)
        view.visibleDuration = 30
        view.inputsDidChange()
        XCTAssertEqual(view.repaintRequests, requests + 2)
    }

    func testLoudestColumnsMatchTheScalarReading() {
        let peaks = Fixture.peaks(duration: 30, channels: 6)
        let reader = WaveformColumnReader(peaks)
        for spc in [0.0005, 0.004, 0.05, 1.3] {
            let fast = reader.columns(.loudest, firstColumn: 3, count: 200, secondsPerColumn: spc)
            // The reference: every channel, every bucket, as the lane read it.
            let perSecond = Double(peaks.bucketCount) / peaks.duration
            for i in 0..<200 {
                let a = Double(3 + i) * spc, b = a + spc
                guard b > 0, a < peaks.duration else { continue }
                var lo = min(max(Int((a * perSecond - 0.5).rounded(.up)), 0), peaks.bucketCount)
                var hi = min(max(Int((b * perSecond - 0.5).rounded(.up)), 0), peaks.bucketCount)
                if hi <= lo {
                    lo = min(max(Int(((a + b) / 2 * perSecond).rounded(.down)), 0), peaks.bucketCount - 1)
                    hi = lo + 1
                }
                var peak: Float = 0, meanSquare: Float = 0
                for c in 0..<peaks.channelCount {
                    peak = max(peak, peaks.peaks[c][lo..<hi].max() ?? 0)
                    let squares = peaks.rms[c][lo..<hi].reduce(Float(0)) { $0 + $1 * $1 }
                    meanSquare = max(meanSquare, squares / Float(hi - lo))
                }
                XCTAssertEqual(fast.peak[i], peak, "spc \(spc) column \(i)")
                XCTAssertEqual(fast.rms[i], meanSquare.squareRoot(), accuracy: 1e-5, "spc \(spc) column \(i)")
            }
        }
    }

    func testTheBucketsAreSpreadOverTheTimelineNotTheAnalysisDeclaredLength() {
        // 100 buckets, the last one loud; the analysis says it lasts 10 s, the
        // composition lasts 40 s. A wrong declared length must not stop the
        // waveform at a quarter of the timeline.
        var peaks = [Float](repeating: 0.1, count: 100)
        peaks[99] = 0.9
        let data = MultiChannelPeaks(channelCount: 2, sampleRate: 48000, duration: 10, bucketsPerSecond: 10,
                                     peaks: [peaks, peaks], rms: [peaks, peaks])
        let reader = WaveformColumnReader(data)
        for lane in [WaveformLane.channel(1), .loudest] {
            // 40 columns of a second: the last covers 39–40 s.
            let columns = reader.columns(lane, firstColumn: 0, count: 40, secondsPerColumn: 1, timelineDuration: 40)
            XCTAssertEqual(columns.covered, 0..<40, "\(lane)")
            XCTAssertEqual(columns.peak[39], 0.9, "\(lane): the last column reads the last bucket")
            XCTAssertEqual(columns.peak[38], 0.1, "\(lane)")
            // Without a timeline length the analysis's own is the fallback.
            let own = reader.columns(lane, firstColumn: 0, count: 40, secondsPerColumn: 1)
            XCTAssertEqual(own.covered, 0..<10, "\(lane)")
            XCTAssertEqual(own.peak[9], 0.9, "\(lane)")
        }
    }

    func testTheSoundLaneSaysWhatTheAnalysisIsDoing() {
        let clock = Fixture.Clock()
        let (view, fixture) = make(clock, expanded: true)
        let peaks = view.waveformPeaks
        view.waveformPeaks = nil
        XCTAssertNil(view.expandedSoundChannelCount, "no channels known yet")
        view.soundAnalysis = TimelineSoundAnalysis(isAnalysing: true, progress: 0.42, channelCount: 6)
        // The channel rows are laid out before the peaks arrive.
        XCTAssertEqual(view.expandedSoundChannelCount, 6)
        XCTAssertTrue(view.soundStatusText?.contains("42") == true, view.soundStatusText ?? "nil")
        view.frame.size.height = view.requiredHeight
        view.inputsDidChange()
        let ctx = fixture.makeDestination(for: view)
        fixture.draw(view, into: ctx)
        // A look at it, on demand, with the timeline's other renders.
        if let dir = ProcessInfo.processInfo.environment["ALPHADCP_TIMELINE_RENDER_DIR"], let image = ctx.makeImage(),
           let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("timeline-analysing.png"))
        }
        view.soundAnalysis = TimelineSoundAnalysis(failure: "The pipe broke.")
        XCTAssertTrue(view.soundStatusText?.contains("The pipe broke.") == true)
        view.waveformPeaks = peaks
        XCTAssertNil(view.soundStatusText, "the waveform says it all")
        XCTAssertEqual(view.expandedSoundChannelCount, peaks?.channelCount)
    }

    // MARK: Thumbnail loader

    private func image() -> CGImage {
        TimelineDrawing.image(size: CGSize(width: 2, height: 2), scale: 1) { _ in }!
    }

    func testNearestImageIsTheClosestDecodedFrameInRange() {
        let loader = TimelineThumbnailLoader(decoderAvailable: { false })
        for frame in [10, 40, 100, 400] { loader.store(image(), for: .init(path: "/a", frame: frame)) }
        loader.store(image(), for: .init(path: "/b", frame: 52))
        let key = TimelineThumbnailKey(path: "/a", frame: 50)
        XCTAssertTrue(loader.nearestImage(to: key, in: 0...1000, maxDistance: 20) != nil)
        XCTAssertNil(loader.nearestImage(to: key, in: 0...1000, maxDistance: 5))
        XCTAssertNil(loader.nearestImage(to: key, in: 45...1000, maxDistance: 20), "40 is out of range")
        XCTAssertTrue(loader.nearestImage(to: .init(path: "/a", frame: 99), in: 0...1000, maxDistance: 1) != nil)
    }

    func testTheCacheEvictsTheLeastRecentlyUsed() {
        let loader = TimelineThumbnailLoader(decoderAvailable: { false })
        loader.cacheLimit = 3
        let keys = (0..<3).map { TimelineThumbnailKey(path: "/a", frame: $0 * 100) }
        for key in keys { loader.store(image(), for: key) }
        _ = loader.image(for: keys[0])   // used: the oldest is now 100
        loader.store(image(), for: .init(path: "/a", frame: 999))
        XCTAssertNotNil(loader.images[keys[0]])
        XCTAssertNil(loader.images[keys[1]])
        XCTAssertNil(loader.nearestImage(to: keys[1], in: 0...2000, maxDistance: 10))
        XCTAssertEqual(loader.images.count, 3)
    }

    func testAFileThatFailsOnceIsNotAskedAgain() {
        let loader = TimelineThumbnailLoader(decoderAvailable: { true })
        loader.failureLimit = 10
        loader.recordFailure(.init(path: "/tmp", frame: 3))
        XCTAssertFalse(loader.canDecode(path: "/tmp"))
        XCTAssertTrue(loader.failedFiles.contains("/tmp"))
        for i in 0..<50 { loader.recordFailure(.init(path: "/f\(i)", frame: i)) }
        XCTAssertLessThanOrEqual(loader.failedCount, 10)
    }
}
