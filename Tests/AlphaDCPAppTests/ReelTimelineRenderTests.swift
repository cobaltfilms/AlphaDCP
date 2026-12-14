import XCTest
import AppKit
import SwiftUI
import AlphaSubDCPRead
import AlphaSubDCPNaming
import AlphaSubWaveform
import AlphaDCPKit
@testable import AlphaDCPApp

/// The console reel timeline, drawn and checked without a window on screen.
///
/// The render is on demand (it needs the demo DCP and takes a while: the
/// waveform analysis and the thumbnails run for real):
///
///     ALPHADCP_TIMELINE_RENDER_DIR=/path/to/folder [ALPHADCP_RENDER_DCP=/path/to/DCP] \
///     swift test --filter ReelTimelineRenderTests/testRenderTheReelTimeline
///
/// It writes the timeline at fit-all and zoomed in, collapsed and expanded,
/// and a 1:1 crop of the sound lane in device pixels with a nearest-neighbour
/// enlargement, to judge the waveform's crispness.
@MainActor
final class ReelTimelineRenderTests: XCTestCase {

    // MARK: Waveform columns (always run)

    func testColumnsReadEveryBucketOfTheirSpan() {
        // 1 s of sound at 10 buckets/s, one loud bucket at 0.45–0.55 s.
        var peaks = [Float](repeating: 0.1, count: 10)
        peaks[5] = 0.9
        let rms = [Float](repeating: 0.05, count: 10)
        let data = MultiChannelPeaks(channelCount: 1, sampleRate: 48000, duration: 1, bucketsPerSecond: 10,
                                     peaks: [peaks], rms: [rms])
        // Two columns of half a second: the transient lands in the second.
        let two = data.columns(.channel(0), firstColumn: 0, count: 2, secondsPerColumn: 0.5)
        XCTAssertEqual(two.peak, [0.1, 0.9])
        XCTAssertEqual(two.rms[0], 0.05, accuracy: 1e-6)
        XCTAssertEqual(two.covered, 0..<2)
        // Narrower than a bucket: each column holds its own bucket's value.
        let fine = data.columns(.channel(0), firstColumn: 100, count: 20, secondsPerColumn: 0.005)
        XCTAssertTrue(fine.peak.allSatisfy { $0 == 0.9 })
        // Past the end of the sound nothing is covered.
        let past = data.columns(.channel(0), firstColumn: 4, count: 4, secondsPerColumn: 0.5)
        XCTAssertEqual(past.covered, 0..<0)
    }

    func testLoudestTakesTheLoudestChannelPerColumn() {
        let data = MultiChannelPeaks(channelCount: 2, sampleRate: 48000, duration: 1, bucketsPerSecond: 2,
                                     peaks: [[0.2, 0.8], [0.6, 0.1]], rms: [[0.1, 0.4], [0.3, 0.05]])
        let columns = data.columns(.loudest, firstColumn: 0, count: 2, secondsPerColumn: 0.5)
        XCTAssertEqual(columns.peak, [0.6, 0.8])
        XCTAssertEqual(columns.rms[0], 0.3, accuracy: 1e-6)
        XCTAssertEqual(columns.rms[1], 0.4, accuracy: 1e-6)
    }

    func testRasterIsOneColumnPerPixelWithAHardEdge() throws {
        let columns = WaveformColumns(peak: [0, 0.5, 1, 2], rms: [0, 0.25, 0.5, 0.5])
        let image = try XCTUnwrap(TimelineWaveform.raster(columns: columns, rows: 21, appearance: .sound))
        XCTAssertEqual(image.width, 4)
        XCTAssertEqual(image.height, 21)
        // Every pixel is either transparent, the envelope, the core or the tip:
        // no in-between alpha that anti-aliasing would leave.
        let data = try XCTUnwrap(image.dataProvider?.data as Data?)
        let alphas = Set(stride(from: 3, to: data.count, by: 4).map { data[$0] })
        XCTAssertTrue(alphas.isSubset(of: [0, 128, 255]), "alphas: \(alphas.sorted())")
    }

    func testRulerLabelsNeverMeet() {
        let style = TimelineStyle.console()
        let rect = CGRect(x: 90, y: 0, width: 700, height: 22)
        for duration in [2.0, 20, 150, 3600, 7200] {
            let interval = TimelineRuler.interval(secondsPerPoint: duration / 700, framesPerSecond: 24)
            let ticks = TimelineRuler.ticks(visibleStart: 0, visibleEnd: duration, in: rect, interval: interval) {
                reelTimelineTimecode($0, editRate: 24)
            }
            let labels = TimelineRuler.visibleLabels(ticks, in: rect, hiding: nil, style: style)
            XCTAssertFalse(labels.isEmpty, "\(duration) s")
            for (a, b) in zip(labels, labels.dropFirst()) {
                XCTAssertGreaterThanOrEqual(b.1.minX, a.1.maxX + TimelineRuler.labelGap, "\(duration) s")
            }
        }
    }

    // MARK: Render (on demand)

    /// The "A Quiet Sea" demo package, under ALPHADCP_SAMPLES (demo-dcp/film/).
    static let demoDCP = (ProcessInfo.processInfo.environment["ALPHADCP_SAMPLES"] ?? NSTemporaryDirectory())
        + "/demo-dcp/film/AQuietSea_SHR_S-239_EN-EN_BE_51_2K_NUL_20261115_CBT_SMPTE_OV"

    func testRenderTheReelTimeline() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["ALPHADCP_TIMELINE_RENDER_DIR"] else { throw XCTSkip("set ALPHADCP_TIMELINE_RENDER_DIR") }
        let package = URL(fileURLWithPath: env["ALPHADCP_RENDER_DCP"] ?? Self.demoDCP)
        guard FileManager.default.fileExists(atPath: package.appendingPathComponent("ASSETMAP.xml").path)
        else { throw XCTSkip("no package at \(package.path)") }
        let folder = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let model = AlphaDCPModel()
        XCTAssertTrue(model.importDCP(at: package))
        let store = try XCTUnwrap(model.store)
        let composition = try XCTUnwrap(store.project.compositions.first)
        var markers: [Int: [DCPMarker]] = [:]
        for set in store.project.markers where set.compositionID == composition.uuid {
            markers[set.reelIndex, default: []].append(contentsOf: set.markers)
        }
        let spans = SubtitleTimebase.spans(for: composition, store: store)
        let texts = SubtitleTimebase.timelineTexts(for: composition, store: store)
        XCTAssertEqual(spans.count, texts.count)

        let waveforms = TimelineWaveformStore()
        waveforms.load(composition: composition, contentKeys: model.contentKeys, project: store.project)
        // A feature takes minutes to analyse: ALPHADCP_RENDER_WAIT (tenths of a second).
        let wait = Int(env["ALPHADCP_RENDER_WAIT"] ?? "1200") ?? 1200
        for _ in 0..<wait where waveforms.peaks == nil && waveforms.failure == nil {
            try await Task.sleep(for: .milliseconds(100))
        }
        let peaks = try XCTUnwrap(waveforms.peaks, waveforms.failure ?? "no peaks")

        let expandedKey = "alphadcp.timeline.soundExpanded"
        let wasExpanded = UserDefaults.standard.object(forKey: expandedKey)
        defer { UserDefaults.standard.set(wasExpanded, forKey: expandedKey) }

        struct Shot { let name: String; let start: Double; let duration: Double; let expanded: Bool }
        let shots = [
            Shot(name: "timeline-fit", start: 0, duration: 0, expanded: false),
            Shot(name: "timeline-fit-expanded", start: 0, duration: 0, expanded: true),
            Shot(name: "timeline-zoom-expanded", start: 2, duration: 16, expanded: true),
            Shot(name: "timeline-zoom", start: 2, duration: 16, expanded: false),
        ]
        let width: CGFloat = 1100
        for shot in shots {
            UserDefaults.standard.set(shot.expanded, forKey: expandedKey)
            let height: CGFloat = env["ALPHADCP_RENDER_HEIGHT"].flatMap { Double($0) }.map { CGFloat($0) }
                ?? (shot.expanded ? 330 : 240)
            let view = ReelTimelineView(
                composition: composition, markerSets: markers, cuesForTimeline: spans,
                cueTextsForTimeline: texts, waveformPeaks: peaks,
                selection: .constant([1]), visibleStart: .constant(shot.start),
                visibleDuration: .constant(shot.duration), timeProvider: { 6.0 },
                allowsMarkers: store.project.profile.allowsMarkers)
                .frame(width: width, height: height)
                .background(Theme.panel)
                .environment(\.colorScheme, .dark)
            let size = CGSize(width: width, height: height)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.colorSpace = .sRGB
            window.appearance = NSAppearance(named: .aqua)   // the timeline must stay dark anyway
            let hosting = NSHostingView(rootView: view)
            hosting.frame = NSRect(origin: .zero, size: size)
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            // First draw asks for the thumbnails; let them land, then draw again.
            _ = try snapshot(hosting, size: size)
            for _ in 0..<60 {
                try await Task.sleep(for: .milliseconds(100))
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            hosting.layoutSubtreeIfNeeded()
            let rep = try snapshot(hosting, size: size)
            let png: Data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: folder.appendingPathComponent("\(shot.name).png"))
            if let canvas = Self.find(ReelTimelineNSView.self, in: hosting), let cg = rep.cgImage {
                try writeSoundCrop(cg, canvas: canvas, hosting: hosting, name: shot.name, folder: folder)
            }
            window.contentView = nil
        }
    }

    private func snapshot(_ view: NSView, size: CGSize) throws -> NSBitmapImageRep {
        let scale: CGFloat = 2
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale),
                                                 pixelsHigh: Int(size.height * scale), bitsPerSample: 8,
                                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = size
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    /// The sound lane at device pixels (1:1) and enlarged 4x without
    /// smoothing.
    private func writeSoundCrop(_ image: CGImage, canvas: ReelTimelineNSView, hosting: NSView, name: String,
                                folder: URL) throws {
        // The lane in window coordinates (y-up, the window is the hosting
        // view's size), then image pixels (top-left origin).
        let lane = canvas.convert(canvas.soundLaneRectForTests, to: nil)
        let scale = CGFloat(image.width) / hosting.bounds.width
        let crop = CGRect(x: (lane.minX + 90) * scale, y: (hosting.bounds.height - lane.maxY) * scale,
                          width: 300 * scale, height: lane.height * scale)
        guard let cut = image.cropping(to: crop.integral) else { return }
        try write(cut, to: folder.appendingPathComponent("\(name)-sound-1to1.png"))
        let big = CGSize(width: cut.width * 4, height: cut.height * 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: Int(big.width), height: Int(big.height), bitsPerComponent: 8,
                                  bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.interpolationQuality = .none
        ctx.draw(cut, in: CGRect(origin: .zero, size: big))
        if let enlarged = ctx.makeImage() {
            try write(enlarged, to: folder.appendingPathComponent("\(name)-sound-4x.png"))
        }
    }

    private func write(_ image: CGImage, to url: URL) throws {
        let rep = NSBitmapImageRep(cgImage: image)
        let png: Data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: url)
    }

    private static func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for sub in view.subviews { if let match = find(type, in: sub) { return match } }
        return nil
    }
}
