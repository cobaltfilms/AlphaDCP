import SwiftUI
import Combine
import AlphaSubAudio
import AlphaSubVideo
import AlphaSubWaveform
import AlphaSubDCPRead

// MARK: - Per-channel audio meters (1.1.0)
//
// The bars an operator watches while a package plays: one per channel of the
// sound track file, pre-fold, so a 5.1 mix reads as six channels rather than
// as a stereo downmix of itself.

// MARK: Bridge
//
// THE THREADING RULE THIS TYPE EXISTS TO ENFORCE
//
// The engine's meter sink fires on the AUDIO RENDER THREAD, hundreds of times
// a second. It may not touch @Published, may not allocate, and may not take a
// lock the main thread holds for long. So the audio side does the smallest
// possible thing — merge peaks into a fixed array under a very short lock —
// and a timer on the main thread turns that into published state at a rate a
// screen can actually show.
//
// The merge is a MAX, not an overwrite. Several buffers arrive between two UI
// ticks, and keeping only the last would drop exactly the transient the meter
// is there to catch.
@MainActor
final class AudioMeterBridge: ObservableObject {

    @Published private(set) var bank = MeterBank(channelCount: 0)
    @Published private(set) var isRunning = false

    /// Channel labels, when the sound configuration is known.
    @Published private(set) var channelLabels: [String] = []

    /// 30 Hz. Faster buys nothing an eye can read and costs a redraw of every
    /// bar; slower starts to miss the top of short transients even with the
    /// max-merge below.
    private static let refreshHz = 30.0

    private let lock = NSLock()
    private var pendingPeaks: [Float] = []     // guarded by `lock`
    private var sawAudio = false               // guarded by `lock`

    private var timer: Timer?
    private var lastTick = Date()
    private weak var engine: PlaybackEngine?
    private var channelObservation: AnyCancellable?

    // MARK: The package, not the monitor fold
    //
    // WHY A LIVE TAP IS NOT ENOUGH FOR A DCP
    //
    // Playback feeds on the MONITORING wav, and every DCPAudioMonitor mode
    // yields exactly two channels — it exists to fold a package down to
    // something a desk can play. So a tap on the engine, pre-fold or not, has
    // only ever two channels to see, and a 5.1 package metered that way shows
    // two bars. That is not a meter of the package; it is a meter of the
    // downmix.
    //
    // When the per-channel analysis is available it drives the meters instead,
    // read at the playhead. That is also the more useful reading for QC: it
    // reports what is IN the package rather than what the monitor happens to
    // be folding it to. The live tap stays as the fallback for anything with
    // no analysis.
    var packagePeaks: MultiChannelPeaks? {
        didSet {
            guard packagePeaks?.channelCount != oldValue?.channelCount else { return }
            applyPreferredChannelCount()
        }
    }
    /// Playhead fraction at the previous tick, so a tick reads the MAX across
    /// the ground the transport covered rather than a single sample of it.
    private var lastFraction: Double = 0

    /// True while the analysis is the better source: it has channels the
    /// engine's folded stream cannot show.
    private var usingPackageAnalysis: Bool {
        guard let peaks = packagePeaks, peaks.channelCount > 0 else { return false }
        return peaks.channelCount > (engine?.audioChannelCount ?? 0)
    }

    private func applyPreferredChannelCount() {
        setChannelCount(usingPackageAnalysis
                        ? (packagePeaks?.channelCount ?? 0)
                        : (engine?.audioChannelCount ?? 0))
    }

    // MARK: Attach / detach

    /// Follows `engine.audioChannelCount` rather than being told a count.
    ///
    /// The engine discovers the channel count when it loads an item, which is
    /// after any caller could have passed it in. Taking a number here instead
    /// would give a meter that is right only until the operator opens a package
    /// with a different sound configuration — the same "owns the engine but
    /// does not observe it" mistake that has produced three separate
    /// "feature broken" reports in this app.
    func attach(to engine: PlaybackEngine) {
        detach()
        self.engine = engine

        channelObservation = engine.$audioChannelCount
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.applyPreferredChannelCount() }

        applyPreferredChannelCount()

        // Audio render thread. Everything here is O(channels) and lock-brief.
        engine.audioMeterSink = { [weak self] peaks, channels, _ in
            guard let self else { return }
            self.lock.lock()
            let lanes = min(channels, self.pendingPeaks.count)
            for c in 0..<lanes where peaks[c] > self.pendingPeaks[c] {
                self.pendingPeaks[c] = peaks[c]
            }
            self.sawAudio = true
            self.lock.unlock()
        }

        lastTick = Date()
        let timer = Timer(timeInterval: 1.0 / Self.refreshHz, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        // .common so the meters keep moving while a menu or a scrub is tracking
        // — a meter that freezes when you touch the transport is worse than no
        // meter, because it reads as silence.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        isRunning = true
    }

    func detach() {
        timer?.invalidate()
        timer = nil
        channelObservation = nil
        engine?.audioMeterSink = nil
        engine = nil
        isRunning = false
    }

    /// Resize to `count`, keeping the state of channels that carry over.
    private func setChannelCount(_ count: Int) {
        let count = max(0, count)
        guard count != bank.channelCount else { return }
        bank.setChannelCount(count)
        channelLabels = Self.labels(channelCount: count, configuration: nil)
        lock.lock()
        pendingPeaks = [Float](repeating: 0, count: count)
        lock.unlock()
    }

    deinit { timer?.invalidate() }

    // MARK: Main-thread tick

    private func tick() {
        let now = Date()
        let delta = min(0.5, max(0, now.timeIntervalSince(lastTick)))
        lastTick = now

        lock.lock()
        let peaks = pendingPeaks
        for index in pendingPeaks.indices { pendingPeaks[index] = 0 }
        let heard = sawAudio
        sawAudio = false
        lock.unlock()

        // Work on a copy and publish only a change. Assigning `bank` fires
        // objectWillChange even when nothing moved, so a silent, paused
        // transport — bars long since at the floor — still redrew every view
        // observing this thirty times a second (2026-11-13).
        var bank = self.bank
        defer { if bank != self.bank { self.bank = bank } }

        if usingPackageAnalysis, let analysis = packagePeaks {
            // Follow the transport through the analysis. Paused, the bars fall
            // instead of holding the level under a stationary playhead —
            // frozen bars read as "still playing".
            let moving = (engine?.direction ?? .paused) != .paused
            let now = engine?.playerView?.currentTime().seconds ?? engine?.currentTime ?? 0
            let fraction = analysis.duration > 0
                ? min(1, max(0, now / analysis.duration))
                : 0
            if moving {
                bank.update(peaks: analysis.peakValues(from: lastFraction, to: fraction),
                            deltaTime: delta)
            } else {
                bank.idle(deltaTime: delta)
            }
            lastFraction = fraction
            return
        }

        // No buffers since the last tick means the transport is paused or
        // stalled. Decay the bars rather than leaving them frozen at whatever
        // was playing, which reads as "still playing".
        if heard {
            bank.update(peaks: peaks, deltaTime: delta)
        } else {
            bank.idle(deltaTime: delta)
        }
    }

    func resetClips() { bank.resetClips() }

    // MARK: Labels

    /// Slot names for a channel count, from the DCP soundfield groups. Falls
    /// back to numbers, which is the honest answer for a count with no
    /// conventional layout.
    static func labels(channelCount: Int, configuration: String?) -> [String] {
        let group: String?
        switch channelCount {
        case 1: group = "10"
        case 2: group = "20"
        case 6: group = "51"
        case 7: group = "61"
        case 8: group = "71"
        default: group = nil
        }
        var names = group.flatMap { DCPSoundConfiguration.canonicalSlots[$0] } ?? []
        // Beyond the soundfield group a DCP carries HI, VI-N and sync. Numbers
        // are better than a wrong name, so anything unnamed stays numbered.
        while names.count < channelCount { names.append("\(names.count + 1)") }
        return Array(names.prefix(channelCount))
    }
}

// MARK: - The meter itself

struct AudioMeterView: View {
    @ObservedObject var bridge: AudioMeterBridge

    /// dBFS marks down the side. The ladder is even because the scale is
    /// linear in decibels.
    private let ticks: [Double] = [0, -10, -20, -30, -40, -50, -60]

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            scale
            bars
        }
        .padding(8)
        .background(Color.black.opacity(0.35))
        .cornerRadius(6)
        .onTapGesture { bridge.resetClips() }
        .help(Text("Per-channel levels. Click to clear the clip indicators."))
    }

    private var scale: some View {
        GeometryReader { geo in
            ForEach(ticks, id: \.self) { db in
                // verbatim: a scale number is not a localizable string, and
                // interpolating an Int into a Text makes "%lld" a catalog key.
                Text(verbatim: "\(Int(db))")
                    .font(.system(size: 8, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .position(x: 10,
                              y: (1 - ChannelMeter.normalize(db)) * (geo.size.height - 12) + 6)
            }
        }
        .frame(width: 20)
    }

    private var bars: some View {
        HStack(alignment: .bottom, spacing: 3) {
            ForEach(Array(bridge.bank.channels.enumerated()), id: \.offset) { index, meter in
                VStack(spacing: 2) {
                    MeterBar(meter: meter)
                    Text(label(index))
                        .font(.system(size: 8, design: .monospaced))
                        .foregroundStyle(meter.isClipped ? Color.red : .secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
        }
    }

    private func label(_ index: Int) -> String {
        index < bridge.channelLabels.count ? bridge.channelLabels[index] : "\(index + 1)"
    }
}

/// One channel's bar: a segmented column, a held-peak line, and a clip cap.
private struct MeterBar: View {
    let meter: ChannelMeter

    /// Segment height in points. Small enough to read as a continuous column
    /// at a glance, coarse enough that the eye sees a level rather than noise.
    private let segment: CGFloat = 3

    var body: some View {
        GeometryReader { geo in
            let height = geo.size.height
            let level = CGFloat(meter.normalizedLevel)
            let peak = CGFloat(meter.normalizedPeak)

            ZStack(alignment: .bottom) {
                Rectangle().fill(Color.black.opacity(0.55))

                // The column, drawn as segments so it reads as a meter rather
                // than a progress bar.
                VStack(spacing: 1) {
                    Spacer(minLength: 0)
                    ForEach(0..<segmentCount(in: height, fraction: level), id: \.self) { i in
                        Rectangle()
                            .fill(colour(forSegment: i, in: height))
                            .frame(height: segment)
                    }
                }

                // Held peak.
                if meter.normalizedPeak > 0.001 {
                    Rectangle()
                        .fill(peakColour)
                        .frame(height: 1.5)
                        .offset(y: -(peak * height) + 1.5)
                }

                // Clip cap — sticky, and the one thing here that must not be
                // missable.
                if meter.isClipped {
                    VStack {
                        Rectangle().fill(Color.red).frame(height: 3)
                        Spacer()
                    }
                }
            }
        }
        .frame(width: 9)
        .clipShape(RoundedRectangle(cornerRadius: 1))
    }

    private func segmentCount(in height: CGFloat, fraction: CGFloat) -> Int {
        let total = max(1, Int(height / (segment + 1)))
        return max(0, min(total, Int((fraction * height) / (segment + 1))))
    }

    /// Colour carries meaning, as everywhere else in this window: green is
    /// headroom, amber is the last 6 dB of it, red is out of it.
    private func colour(forSegment index: Int, in height: CGFloat) -> Color {
        let total = max(1, Int(height / (segment + 1)))
        let db = ChannelMeter.floorDB * (1 - Double(index) / Double(total))
        if db >= -1 { return .red }
        if db >= -6 { return .orange }
        return DCPPalette.conformant
    }

    private var peakColour: Color {
        if meter.peakDB >= -1 { return .red }
        if meter.peakDB >= -6 { return .orange }
        return .white.opacity(0.8)
    }
}
