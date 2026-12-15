import SwiftUI
import Combine
import AppKit
import AlphaSubAudio
import AlphaSubCore
import AlphaSubVideo
import AlphaSubWaveform
import AlphaSubDCPRead
import AlphaDCPKit

// MARK: - Audio meters: the source and the output (1.1.0, #24, #27)
//
// Two banks, labelled so they cannot be mistaken for one another:
//
//   * SOURCE — the package's channels as decoded, before any routing, in
//     D-Cinema order (L R C LFE Ls Rs HI VI-N, then numbers), named as the
//     Audio Routing window names them. A solo does not move them: they say
//     what is in the package.
//   * OUTPUT — what the routed output hands the interface, after the routing
//     matrix, the solo and the monitor trim, under the interface's own output
//     numbers. Only the outputs the routing feeds are shown.
//
// They sit beside the viewer (vertical, as they always have) or at the bottom
// of the inspector (horizontal), the operator's choice, remembered per Mac
// (`AudioMeterPlacement`). Their panel opens the Audio Routing window and
// carries the solo buttons, and lights up while any solo is on.
//
// The levels move thirty times a second and live on their own object
// (`AudioMeterLevels`), observed only by the bars and their labels: the
// panel's menu, buttons and tooltips are re-evaluated on a click, never at
// meter rate. And the meters are only read while one is on screen.

// MARK: Bridge
//
// THE THREADING RULE THIS TYPE EXISTS TO ENFORCE
//
// The engine's meter sink fires on the AUDIO RENDER THREAD, hundreds of times
// a second. It may not touch @Published, may not allocate, and may not take a
// lock the main thread holds for long. So the audio side does the smallest
// possible thing — merge peaks into a fixed array under a very short lock —
// and a timer on the main thread turns that into published state at a rate a
// screen can actually show. The output meters are kept by the routed output
// itself, on its render thread, and taken here by the same timer
// (`MultichannelMonitorOutput.takeOutputPeaks`).
//
// The merge is a MAX, not an overwrite. Several buffers arrive between two UI
// ticks, and keeping only the last would drop exactly the transient the meter
// is there to catch.
@MainActor
final class AudioMeterBridge: ObservableObject {

    /// The bars' levels: the only state here that changes at meter rate.
    let levels = AudioMeterLevels()
    /// The display timer is running: a meter is on screen.
    @Published private(set) var isRunning = false

    /// Source channel labels, as the Audio Routing window names the rows.
    @Published private(set) var channelLabels: [String] = []

    /// The routed output, as the model last applied it; nil while nothing is
    /// routed (no media, or the interface could not be opened).
    @Published private(set) var routing: Routing?
    /// The Mac's output is muted — the sound leaves by the SDI card.
    @Published private(set) var outputMuted = false

    /// How many bars of each kind are drawn: what a host lays out by. Only
    /// published when it changes, never at meter rate.
    @Published private(set) var shape = Shape(sources: 0, outputs: 0)

    struct Routing: Equatable {
        /// Zero-based outputs the routing feeds, in order.
        var activeOutputs: [Int]
        /// Zero-based source channels that reach an output.
        var heardSources: Set<Int>
        /// The interface's name, for the output bank's caption.
        var deviceName: String?
        /// How the package's channels are read, for their labels.
        var sourceLayout: DCPChannelLayout?
    }

    struct Shape: Equatable {
        var sources: Int
        var outputs: Int
    }

    /// 30 Hz. Faster buys nothing an eye can read and costs a redraw of every
    /// bar; slower starts to miss the top of short transients even with the
    /// max-merge below.
    private static let refreshHz = 30.0

    private let lock = NSLock()
    private var pendingPeaks: [Float] = []     // guarded by `lock`
    private var sawAudio = false               // guarded by `lock`
    /// Where the routed output's peaks are copied, on the main thread.
    private var outputScratch: [Float] = []

    private var timer: Timer?
    private var lastTick = Date()
    private weak var engine: PlaybackEngine?
    private var channelObservation: AnyCancellable?
    /// The meter views on screen (`AudioMeterPanel` registers itself).
    private var viewers: Set<UUID> = []

    private var bank: MeterBank { levels.bank }

    // MARK: The package, not the monitor fold
    //
    // WHY A LIVE TAP IS NOT ENOUGH FOR A DCP
    //
    // The sound played is decoded with only as many of the package's channels
    // as the routing listens to, so a tap on the engine can have fewer
    // channels than the package — a stereo fold of an 8-channel package does
    // not decode HI or VI-N. When the per-channel analysis is available it
    // drives the source meters instead, read at the playhead. That is also the
    // more useful reading for QC: it reports what is IN the package rather
    // than what the monitor happens to be decoding. The live tap stays as the
    // fallback for anything with no analysis.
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
    /// engine's decoded stream cannot show.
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
    ///
    /// The tap's sink stays attached for as long as the engine is: setting
    /// and clearing it is not something to do on every fold of a pane, and it
    /// costs a per-buffer max over samples the tap already has. The display
    /// timer — and with it the pull of the output's peaks — runs only while a
    /// meter is on screen (`addViewer`).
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
        updateTimer()
    }

    func detach() {
        stopTimer()
        channelObservation = nil
        engine?.audioMeterSink = nil
        engine = nil
    }

    /// A meter view came on screen. Starts the display timer if it is the
    /// first.
    func addViewer(_ id: UUID) {
        viewers.insert(id)
        updateTimer()
    }

    /// A meter view left the screen. The last one stops the timer.
    func removeViewer(_ id: UUID) {
        viewers.remove(id)
        updateTimer()
    }

    /// A meter is on screen to be fed.
    var hasViewers: Bool { !viewers.isEmpty }

    private func updateTimer() {
        let wanted = engine != nil && !viewers.isEmpty
        if wanted, timer == nil { startTimer() }
        if !wanted, timer != nil { stopTimer() }
    }

    private func startTimer() {
        // What piled up while nobody looked is not a level: the tap's max
        // since the meters were hidden, the output's since its peaks were
        // last taken. Dropped, and the bars start from the floor (clips
        // stay: they are sticky by design).
        lock.lock()
        for index in pendingPeaks.indices { pendingPeaks[index] = 0 }
        sawAudio = false
        lock.unlock()
        engine?.monitorOutput?.takeOutputPeaks(into: &outputScratch)
        levels.settle()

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

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
        if isRunning { isRunning = false }
    }

    /// The routed output as the model has just applied it.
    func setRouting(_ new: Routing?) {
        if new != routing { routing = new }
        relabel()
        updateShape()
    }

    /// Resize to `count`, keeping the state of channels that carry over.
    private func setChannelCount(_ count: Int) {
        let count = max(0, count)
        guard count != bank.channelCount else { return }
        levels.setSourceCount(count)
        relabel()
        updateShape()
        lock.lock()
        pendingPeaks = [Float](repeating: 0, count: count)
        lock.unlock()
    }

    private func relabel() {
        let count = bank.channelCount
        let layout = routing?.sourceLayout
            ?? DCPAudioRoutingSettings.shared.packageLayout(channelCount: max(1, count))
        let labels = Self.sourceLabels(channelCount: count, layout: layout)
        if labels != channelLabels { channelLabels = labels }
    }

    private func updateShape() {
        let new = Shape(sources: bank.channelCount, outputs: routing?.activeOutputs.count ?? 0)
        if new != shape { shape = new }
    }

    deinit { timer?.invalidate() }

    // MARK: Main-thread tick

    private func tick() {
        let now = Date()
        let delta = min(0.5, max(0, now.timeIntervalSince(lastTick)))
        lastTick = now
        tickSources(delta)
        tickOutputs(delta)
    }

    private func tickSources(_ delta: Double) {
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
        var bank = levels.bank
        defer { levels.publish(source: bank) }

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

    /// The routed output's own peaks: what the interface was handed. Nothing
    /// played since the last tick (paused, shuttle, muted) lets them fall.
    private func tickOutputs(_ delta: Double) {
        let muted = engine?.localOutputMuted ?? false
        if muted != outputMuted { outputMuted = muted }
        guard let output = engine?.monitorOutput else {
            levels.publish(output: MeterBank(channelCount: 0))
            return
        }
        var outputs = levels.outputBank
        outputs.setChannelCount(output.outputChannels)
        if output.takeOutputPeaks(into: &outputScratch) {
            outputs.update(peaks: outputScratch, deltaTime: delta)
        } else {
            outputs.idle(deltaTime: delta)
        }
        levels.publish(output: outputs)
    }

    func resetClips() {
        levels.resetClips()
    }

    // MARK: Labels

    /// The source channels' names: the role the package layout gives each
    /// channel — the layout the Audio Routing window shows, so the two never
    /// disagree — or its number where the layout names none. An 8-channel
    /// package reads L R C LFE Ls Rs HI VI-N unless the operator has said it
    /// is a 7.1.
    static func sourceLabels(channelCount: Int, layout: DCPChannelLayout) -> [String] {
        (0..<max(0, channelCount)).map { index in
            let role = layout.role(ofChannel: index + 1)
            return role == .unused ? "\(index + 1)" : role.label
        }
    }
}

// MARK: - Levels

/// The bars' state, apart from everything else the meters show: observed by
/// the bars and their labels only (`LevelBar`, `LevelLabel`), so a tick
/// re-evaluates those small views and nothing around them.
@MainActor
final class AudioMeterLevels: ObservableObject {
    /// SOURCE: one meter per channel of the package, before routing.
    @Published private(set) var bank = MeterBank(channelCount: 0)
    /// OUTPUT: one meter per output of the interface the routed output was
    /// opened on, after routing, solo and trim.
    @Published private(set) var outputBank = MeterBank(channelCount: 0)

    enum Kind { case source, output }

    func meter(_ kind: Kind, _ index: Int) -> ChannelMeter {
        let bank = kind == .source ? bank : outputBank
        return index >= 0 && index < bank.channelCount ? bank.channels[index] : ChannelMeter()
    }

    /// Only a change is published (see `tickSources`).
    func publish(source new: MeterBank) { if new != bank { bank = new } }
    func publish(output new: MeterBank) { if new != outputBank { outputBank = new } }

    func setSourceCount(_ count: Int) {
        var new = bank
        new.setChannelCount(count)
        publish(source: new)
    }

    /// Every bar and held peak down to the floor; clips kept.
    func settle() {
        var source = bank, output = outputBank
        source.idle(deltaTime: 60)
        output.idle(deltaTime: 60)
        publish(source: source)
        publish(output: output)
    }

    func resetClips() {
        var source = bank, output = outputBank
        source.resetClips()
        output.resetClips()
        publish(source: source)
        publish(output: output)
    }
}

/// One bar, observing the levels so its host does not.
private struct LevelBar: View {
    @ObservedObject var levels: AudioMeterLevels
    let kind: AudioMeterLevels.Kind
    let index: Int
    let axis: Axis
    let thickness: CGFloat
    var dimmed = false

    var body: some View {
        MeterStrip(meter: levels.meter(kind, index), axis: axis, thickness: thickness, dimmed: dimmed)
    }
}

/// A bar's name, red while that channel holds a clip.
private struct LevelLabel: View {
    @ObservedObject var levels: AudioMeterLevels
    let kind: AudioMeterLevels.Kind
    let index: Int
    let text: String
    let size: CGFloat

    var body: some View {
        Text(verbatim: text)
            .font(.system(size: size, design: .monospaced))
            .foregroundStyle(levels.meter(kind, index).isClipped ? Color.red : .secondary)
    }
}

// MARK: - The panel

struct AudioMeterPanel: View {
    @ObservedObject var bridge: AudioMeterBridge
    @ObservedObject var solo: MonitorSolo
    let axis: Axis
    /// Opens the Audio Routing window (#27).
    let openRouting: () -> Void
    /// Tears the meters off into their own window; nil hides the button (the
    /// torn-off window itself).
    var onDetach: (() -> Void)? = nil
    /// Offers the choice of where the meters sit; off in a torn-off window,
    /// where the choice moves nothing that can be seen.
    var showsPlacement = true
    /// Horizontal only: the most height the host gives the panel. The rows
    /// narrow down to `minimumRow`, then scroll within it.
    var maxHeight: CGFloat = .infinity
    /// Read All Channels: the re-read a routing needing more channels uses,
    /// offered when some channels were not read. Nil hides it.
    var readAllChannels: (() -> Void)? = nil
    /// Registers itself as a meter on screen while it appears. Off in a
    /// torn-off window, whose registration follows the window's close
    /// (`detachAction`): a closed window's view is not sure to disappear.
    var registersAsViewer = true

    @AppStorage(PanelVisibilityKey.audioMetersPlacement) private var placement: AudioMeterPlacement = .default
    /// Vertical: the width the host gave, measured — the columns fit it.
    @State private var width: CGFloat = 0
    /// This view's registration as a meter on screen (`addViewer`).
    @State private var viewerID = UUID()

    /// dBFS marks. Linear in decibels, like the bars, with the two that
    /// matter for a mix — full scale and the start of the amber — named.
    static let ticks: [Double] = [0, -6, -20, -40, -60]

    // MARK: Geometry
    //
    // Sixteen sources and sixteen outputs at full size are about 540 pt wide
    // beside the viewer, or 400 pt tall in the inspector. Neither host may be
    // pushed off screen for it: the bars narrow to a minimum and then scroll,
    // inside the panel.

    /// Vertical: a column per channel, 14 pt at best, 9 at least.
    static let idealColumn: CGFloat = 14
    static let minimumColumn: CGFloat = 9
    static let columnSpacing: CGFloat = 1
    static let scaleWidth: CGFloat = 20
    /// The narrowest the vertical panel is ever laid out: its header's
    /// buttons and two columns.
    static let minimumVerticalWidth: CGFloat = 118
    /// Horizontal: a row per channel, 10 pt at best, 8 at least.
    static let idealRow: CGFloat = 10
    static let minimumRow: CGFloat = 8
    /// The least height the inspector gives the horizontal panel, whatever
    /// its share of the pane.
    static let minimumHorizontalHeight: CGFloat = 150

    private static let captionHeight: CGFloat = 10
    private static let labelHeight: CGFloat = 10
    private static let soloHeight: CGFloat = 12
    /// What is not columns: the padding, the scale, and the gaps around
    /// the divider between the banks.
    private static let verticalChrome: CGFloat = 16 + scaleWidth + 6 + 6 + 1 + 6
    /// What is not rows: the padding, header, scale, captions and gaps.
    private static let horizontalChrome: CGFloat = 16 + 18 + 3 + 10 + 3 + 10 + 3 + 12 + 3

    /// How a bank is laid out in the room it has.
    struct BankLayout: Equatable {
        /// Column width (vertical) or row pitch (horizontal).
        var band: CGFloat
        /// Even at the minimum the channels do not fit: they scroll.
        var scrolls: Bool
        /// The panel's width (vertical) or height (horizontal).
        var extent: CGFloat
    }

    /// The vertical panel for `shape` in at most `maxWidth`.
    static func verticalLayout(for shape: AudioMeterBridge.Shape, maxWidth: CGFloat) -> BankLayout {
        let columns = CGFloat(max(1, shape.sources) + max(1, shape.outputs))
        let gaps = CGFloat(max(0, shape.sources - 1) + max(0, shape.outputs - 1)) * columnSpacing
        func width(_ column: CGFloat) -> CGFloat { verticalChrome + columns * column + gaps }
        let room = max(minimumVerticalWidth, maxWidth)
        if width(idealColumn) <= room {
            return BankLayout(band: idealColumn, scrolls: false,
                              extent: max(minimumVerticalWidth, width(idealColumn)))
        }
        let column = ((room - verticalChrome - gaps) / columns).rounded(.down)
        if column >= minimumColumn {
            return BankLayout(band: column, scrolls: false, extent: max(minimumVerticalWidth, width(column)))
        }
        return BankLayout(band: minimumColumn, scrolls: true, extent: room)
    }

    /// The horizontal panel for `shape` in at most `maxHeight`.
    static func horizontalLayout(for shape: AudioMeterBridge.Shape, maxHeight: CGFloat) -> BankLayout {
        let rows = CGFloat(max(1, shape.sources) + max(1, shape.outputs))
        func height(_ row: CGFloat) -> CGFloat { horizontalChrome + rows * row }
        let room = max(minimumHorizontalHeight, maxHeight)
        if height(idealRow) <= room {
            return BankLayout(band: idealRow, scrolls: false, extent: height(idealRow))
        }
        let row = ((room - horizontalChrome) / rows).rounded(.down)
        if row >= minimumRow {
            return BankLayout(band: row, scrolls: false, extent: height(row))
        }
        return BankLayout(band: minimumRow, scrolls: true, extent: room)
    }

    /// The vertical panel's width for `shape` beside a viewer `playerWidth`
    /// wide: what it needs, up to 40 % of the player.
    static func verticalWidth(for shape: AudioMeterBridge.Shape, playerWidth: CGFloat) -> CGFloat {
        verticalLayout(for: shape, maxWidth: playerWidth > 0
                       ? max(minimumVerticalWidth, playerWidth * 0.4) : .infinity).extent
    }

    /// The horizontal panel's height limit in an inspector `paneHeight`
    /// tall: 45 % of it, never under `minimumHorizontalHeight`.
    static func horizontalLimit(paneHeight: CGFloat) -> CGFloat {
        max(minimumHorizontalHeight, paneHeight * 0.45)
    }

    var body: some View {
        Group {
            if axis == .vertical { vertical } else { horizontal }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.35)))
        // Lit while any solo is on: the one state on this panel that changes
        // what is heard, so it is the one that must never be missed. Amber
        // while heard; the neutral outline when it is not applied.
        .overlay(RoundedRectangle(cornerRadius: 6)
            .strokeBorder(soloColour, lineWidth: solo.isActive ? 1.5 : 0))
        .contentShape(Rectangle())
        .onTapGesture { bridge.resetClips() }
        .help(Text("Source: the package's channels, before routing. Output: what the interface is sent. Click to clear the clip indicators."))
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .onAppear { if registersAsViewer { bridge.addViewer(viewerID) } }
        .onDisappear { if registersAsViewer { bridge.removeViewer(viewerID) } }
    }

    private var listening: MonitorSolo.Listening { solo.listening }

    /// Amber while the solo is heard; the panel's own text colour when it
    /// is not — a different colour, never a dimmer amber.
    private var soloColour: Color { listening.isApplied ? Theme.warning : Theme.text2 }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 6) {
            Text("Audio")
                .font(Theme.label(9))
                .tracking(Theme.labelTracking(9))
                .textCase(.uppercase)
                .foregroundStyle(Theme.text3)
                .lineLimit(1)
            Spacer(minLength: 2)
            Button(action: openRouting) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
            }
            .buttonStyle(.borderless)
            .help(String(localized: "Audio Routing… — which channel is heard on which output"))
            .accessibilityLabel(Text("Audio Routing"))
            if showsPlacement { placementMenu }
            if let onDetach {
                DetachButton(isDetached: false, action: onDetach)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(Theme.text2)
    }

    /// While a solo is on: the pill that clears it, then what is heard of
    /// it in words — on the panel, not in a tooltip.
    @ViewBuilder
    private var soloStatus: some View {
        if solo.isActive || !unread.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                if solo.isActive { SoloPill(listening: listening, clear: solo.clear) }
                ForEach(soloNotes, id: \.self) { note in
                    Text(verbatim: note)
                        .font(.system(size: 9))
                        .foregroundStyle(Theme.text2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !unread.isEmpty, let readAllChannels {
                    readAllButton(readAllChannels)
                }
            }
        }
    }

    /// Source channels the sound being played does not carry: the decode
    /// for this routing left them out, so they cannot be soloed. From the
    /// package's own count — not from the bars, which show them only when
    /// an analysis of the package is there.
    private var unread: [Int] { Array(solo.unreadChannels) }

    /// Read All Channels: busy while a re-read runs, and waiting during
    /// shuttle and reverse, which a re-read would turn back into forward
    /// play — each with its reason in sight.
    @ViewBuilder
    private func readAllButton(_ action: @escaping () -> Void) -> some View {
        HStack(spacing: 4) {
            Button(solo.isReadingChannels ? String(localized: "Reading All Channels…")
                                          : String(localized: "Read All Channels"), action: action)
                .buttonStyle(.borderless)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(readAllEnabled ? Theme.accentDcp : Theme.text3)
                .disabled(!readAllEnabled)
                .help(String(localized: "Read the sound again with every channel of the package, as a routing that uses them would, so any channel can be soloed. Playback keeps its position."))
            if solo.isReadingChannels {
                ProgressView().controlSize(.mini)
            } else if solo.isShuttling {
                Text(verbatim: String(localized: "after shuttle or reverse"))
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.text3)
            }
        }
    }

    private var readAllEnabled: Bool { !solo.isReadingChannels && !solo.isShuttling }

    /// One short line per thing the operator must know about the solo.
    private var soloNotes: [String] {
        var notes: [String] = []
        if !listening.isApplied {
            notes.append(listening.path == .player
                ? String(localized: "Nothing is routed to an interface: the player's own mix is heard.")
                : String(localized: "Shuttle and reverse play the full mix; the solo returns at normal speed."))
        }
        if !listening.auditioned.isEmpty {
            notes.append(String(localized: "\(names(listening.auditioned)): not in this routing, heard on outputs 1–2."))
        }
        if listening.auditionMuted {
            notes.append(String(localized: "Outputs 1–2 are muted: the auditioned channels are silent."))
        }
        if !listening.silentOnCard.isEmpty {
            notes.append(String(localized: "\(names(listening.silentOnCard)): not sent to SDI, silent on the card."))
        }
        if !unread.isEmpty {
            notes.append(String(localized: "\(names(Set(unread))): not read with this routing."))
        }
        return notes
    }

    private func names(_ channels: Set<Int>) -> String {
        channels.sorted().map(sourceLabel).joined(separator: ", ")
    }

    private var placementMenu: some View {
        Menu {
            Picker("Audio Meters", selection: $placement) {
                Text("Beside the Viewer").tag(AudioMeterPlacement.viewer)
                Text("Bottom of the Inspector").tag(AudioMeterPlacement.inspector)
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: placement == .viewer ? "rectangle.righthalf.inset.filled"
                                                   : "rectangle.bottomhalf.inset.filled")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "Where the meters sit: beside the viewer, vertical, or at the bottom of the inspector, horizontal"))
    }

    // MARK: Vertical (beside the viewer)

    private var verticalBank: BankLayout {
        Self.verticalLayout(for: bridge.shape, maxWidth: width > 0 ? width : .infinity)
    }

    private var vertical: some View {
        let layout = verticalBank
        return VStack(alignment: .leading, spacing: 4) {
            header
            soloStatus
            HStack(alignment: .top, spacing: 6) {
                verticalScale
                if layout.scrolls {
                    ScrollView(.horizontal) { verticalBanks(layout.band) }
                } else {
                    verticalBanks(layout.band)
                }
            }
        }
    }

    private func verticalBanks(_ column: CGFloat) -> some View {
        HStack(alignment: .top, spacing: 6) {
            verticalGroup(caption: String(localized: "Source"), shortCaption: Self.sourceShortCaption, kind: .source,
                          indices: Array(0..<bridge.shape.sources), column: column,
                          label: sourceLabel)
            Theme.divider.frame(width: 1)
            switch Self.outputBank(activeOutputs: bridge.routing?.activeOutputs, isShuttling: solo.isShuttling) {
            case .bars(let outputs):
                verticalGroup(caption: outputCaption, shortCaption: Self.outputShortCaption, kind: .output,
                              indices: outputs, column: column,
                              label: { "\($0 + 1)" })
            case .notMetered(let outputs):
                VStack(alignment: .leading, spacing: 2) {
                    groupCaption(outputCaption, short: Self.outputShortCaption)
                        .frame(height: Self.captionHeight)
                    notMetered
                        .frame(width: CGFloat(outputs.count) * column
                                   + CGFloat(max(0, outputs.count - 1)) * Self.columnSpacing)
                }
            case .none:
                noOutput.frame(width: column)
            }
        }
    }

    private var verticalScale: some View {
        VStack(spacing: 2) {
            Color.clear.frame(height: Self.captionHeight)
            GeometryReader { geo in
                ForEach(Self.ticks, id: \.self) { db in
                    // verbatim: a scale number is not a localizable string, and
                    // interpolating an Int into a Text makes "%lld" a catalog key.
                    Text(verbatim: "\(Int(db))")
                        .font(.system(size: 8, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .position(x: Self.scaleWidth / 2,
                                  y: (1 - ChannelMeter.normalize(db)) * (geo.size.height - 8) + 4)
                }
            }
            Color.clear.frame(height: Self.labelHeight + 2 + Self.soloHeight)
        }
        .frame(width: Self.scaleWidth)
    }

    private func verticalGroup(caption: String, shortCaption: String, kind: AudioMeterLevels.Kind, indices: [Int],
                               column: CGFloat, label: @escaping (Int) -> String) -> some View {
        let isSource = kind == .source
        return VStack(alignment: .leading, spacing: 2) {
            groupCaption(caption, short: shortCaption)
                .frame(height: Self.captionHeight)
            HStack(alignment: .top, spacing: Self.columnSpacing) {
                ForEach(indices, id: \.self) { index in
                    VStack(spacing: 2) {
                        LevelBar(levels: bridge.levels, kind: kind, index: index, axis: .vertical,
                                 thickness: max(5, column - 5),
                                 dimmed: isSource && isSilencedBySolo(index))
                        LevelLabel(levels: bridge.levels, kind: kind, index: index,
                                   text: label(index), size: 7.5)
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                            .frame(height: Self.labelHeight)
                        if isSource {
                            soloButton(index, label: label(index))
                                .frame(height: Self.soloHeight)
                        } else {
                            Color.clear.frame(height: Self.soloHeight)
                        }
                    }
                    .frame(width: column)
                }
            }
        }
    }

    // MARK: Horizontal (bottom of the inspector)

    private static let rowLabelWidth: CGFloat = 30
    private static let rowSoloWidth: CGFloat = 14

    private var horizontal: some View {
        let layout = Self.horizontalLayout(for: bridge.shape, maxHeight: maxHeight)
        return VStack(alignment: .leading, spacing: 3) {
            header
            soloStatus
            horizontalScale
            if layout.scrolls {
                ScrollView(.vertical) { horizontalBanks(layout.band) }
                    .frame(height: max(0, layout.extent - Self.horizontalChrome))
            } else {
                horizontalBanks(layout.band)
            }
        }
    }

    private func horizontalBanks(_ row: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            groupCaption(String(localized: "Source"), short: Self.sourceShortCaption)
                .frame(height: 10)
            ForEach(0..<bridge.shape.sources, id: \.self) { index in
                horizontalRow(kind: .source, index: index, label: sourceLabel(index), row: row,
                              dimmed: isSilencedBySolo(index)) {
                    soloButton(index, label: sourceLabel(index))
                }
            }
            groupCaption(outputCaption, short: Self.outputShortCaption)
                .frame(height: 10)
                .padding(.top, 3)
            switch Self.outputBank(activeOutputs: bridge.routing?.activeOutputs, isShuttling: solo.isShuttling) {
            case .bars(let outputs):
                ForEach(outputs, id: \.self) { output in
                    horizontalRow(kind: .output, index: output, label: "\(output + 1)", row: row,
                                  dimmed: false) {
                        Color.clear
                    }
                }
            case .notMetered(let outputs):
                notMetered.frame(height: CGFloat(outputs.count) * row, alignment: .topLeading)
            case .none:
                noOutput.frame(height: row)
            }
        }
    }

    private var horizontalScale: some View {
        HStack(spacing: 4) {
            Color.clear.frame(width: Self.rowLabelWidth, height: 1)
            GeometryReader { geo in
                ForEach(Self.ticks, id: \.self) { db in
                    Text(verbatim: "\(Int(db))")
                        .font(.system(size: 8, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .position(x: ChannelMeter.normalize(db) * geo.size.width, y: 5)
                }
            }
            .frame(height: 10)
            Color.clear.frame(width: Self.rowSoloWidth, height: 1)
        }
    }

    private func horizontalRow<Trailing: View>(kind: AudioMeterLevels.Kind, index: Int, label: String,
                                               row: CGFloat, dimmed: Bool,
                                               @ViewBuilder trailing: () -> Trailing) -> some View {
        // 10 pt rows: a 7 pt bar and 3 of gap, as before; narrower rows
        // give up the gap first.
        let gap: CGFloat = row >= Self.idealRow ? 3 : 2
        return HStack(spacing: 4) {
            LevelLabel(levels: bridge.levels, kind: kind, index: index, text: label,
                       size: row >= Self.idealRow ? 8 : 7)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(width: Self.rowLabelWidth, alignment: .trailing)
            LevelBar(levels: bridge.levels, kind: kind, index: index, axis: .horizontal,
                     thickness: row - gap, dimmed: dimmed)
            trailing()
                .frame(width: Self.rowSoloWidth, height: min(Self.soloHeight - 1, row))
        }
        .frame(height: row)
    }

    // MARK: Shared parts

    private func sourceLabel(_ index: Int) -> String {
        if index < bridge.channelLabels.count { return bridge.channelLabels[index] }
        // A channel the bars do not show (not read, no analysis): its name
        // from the package's layout all the same.
        if let layout = bridge.routing?.sourceLayout {
            let role = layout.role(ofChannel: index + 1)
            if role != .unused { return role.label }
        }
        return "\(index + 1)"
    }

    /// A source the solo takes out of what is heard — when it is heard.
    private func isSilencedBySolo(_ index: Int) -> Bool {
        solo.isActive && listening.isApplied && !solo.isSoloed(index)
    }

    private var outputCaption: String {
        if bridge.outputMuted { return String(localized: "Output · muted") }
        guard let name = bridge.routing?.deviceName, !name.isEmpty else { return String(localized: "Output") }
        return String(localized: "Output · \(name)")
    }

    /// A bank's header in full where it fits, else its short form: in a
    /// bank of a few narrow columns the full one was cut to "SOUR…" or
    /// "SO…" (in French). The full one stays in the tooltip.
    private func groupCaption(_ text: String, short: String) -> some View {
        ViewThatFits(in: .horizontal) {
            captionText(text)
            captionText(short)
        }
        .help(Text(verbatim: text))
    }

    private func captionText(_ text: String) -> some View {
        Text(verbatim: text)
            .font(Theme.label(8))
            .tracking(Theme.labelTracking(8))
            .textCase(.uppercase)
            .foregroundStyle(Theme.text3)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    /// Three or four letters, to fit a bank of two of the narrowest columns.
    static var sourceShortCaption: String {
        String(localized: "Src", comment: "Short header of the audio meters' Source bank: three or four letters.")
    }
    static var outputShortCaption: String {
        String(localized: "Out", comment: "Short header of the audio meters' Output bank: three or four letters.")
    }

    /// What the Output bank shows.
    enum OutputBank: Equatable {
        /// A bar per active output.
        case bars([Int])
        /// Routed, but shuttle and reverse are played by the player's own
        /// output, which is not metered: empty bars there read as silence
        /// while the full mix is heard.
        case notMetered([Int])
        /// Nothing routed to an interface.
        case none
    }

    static func outputBank(activeOutputs: [Int]?, isShuttling: Bool) -> OutputBank {
        guard let activeOutputs, !activeOutputs.isEmpty else { return .none }
        return isShuttling ? .notMetered(activeOutputs) : .bars(activeOutputs)
    }

    private var notMetered: some View {
        Text(verbatim: String(localized: "Not metered"))
            .font(.system(size: 8))
            .foregroundStyle(Theme.text3)
            .multilineTextAlignment(.center)
            .lineLimit(3)
            .minimumScaleFactor(0.7)
            .help(String(localized: "Shuttle and reverse are played by the player's own output, which is not metered: the full mix is heard. The outputs are metered again at normal speed."))
    }

    private var noOutput: some View {
        Text(verbatim: "—")
            .font(.system(size: 9, design: .monospaced))
            .foregroundStyle(Theme.text3)
            .help(String(localized: "Nothing is routed to an interface: the player's own output is heard, and there is no output to meter."))
    }

    private func soloButton(_ index: Int, label: String) -> some View {
        SoloButton(mode: SoloButton.Mode(channel: index, solo: solo.channels, listening: listening,
                                           routed: bridge.routing?.heardSources.contains(index) ?? true,
                                           readable: solo.canSolo(index)),
                   label: label) { exclusive in
            solo.toggle(index, exclusive: exclusive)
        }
    }
}

/// The solo's pill: lit amber while the solo is heard, neutral and saying so
/// when it is not; a click clears every solo. Its marks repeat what the
/// notes under it say: an ear for a channel auditioned on 1–2, a crossed
/// speaker for one the card does not carry.
private struct SoloPill: View {
    let listening: MonitorSolo.Listening
    let clear: () -> Void

    var body: some View {
        Button(action: clear) {
            HStack(spacing: 3) {
                Text(listening.isApplied ? String(localized: "Solo") : String(localized: "Solo · not applied"))
                    .font(Theme.label(9).weight(.bold))
                    .tracking(Theme.labelTracking(9))
                    .textCase(.uppercase)
                    .lineLimit(1)
                if !listening.auditioned.isEmpty {
                    Image(systemName: "ear")
                        .font(.system(size: 8, weight: .bold))
                }
                if !listening.silentOnCard.isEmpty {
                    Image(systemName: "speaker.slash.fill")
                        .font(.system(size: 8, weight: .bold))
                }
                Image(systemName: "xmark")
                    .font(.system(size: 7, weight: .bold))
            }
            .foregroundStyle(listening.isApplied ? Theme.accentSubInk : Theme.text1)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Capsule().fill(listening.isApplied ? Theme.warning : Theme.control))
            .overlay(Capsule().strokeBorder(listening.isApplied ? Color.clear : Theme.text2, lineWidth: 1))
            .fixedSize()
        }
        .buttonStyle(.plain)
        .help(listening.isApplied
              ? String(localized: "A solo is on: only the soloed channels are heard. Click to clear every solo. Monitoring only — nothing is written into the package.")
              : String(localized: "A solo is set but not heard now: the full mix is. Click to clear every solo."))
        .accessibilityLabel(Text("Clear Solo"))
    }
}

/// One channel's solo key: dark when off, lit amber when on — the colour a
/// desk's solo has, and the panel's outline while any is on. Two more
/// states are drawn, not only explained: a soloed channel heard on 1–2
/// because the routing sends it nowhere (an ear), and one the card does not
/// carry (a crossed speaker, in the error colour).
private struct SoloButton: View {
    enum Mode: Equatable {
        case off(routed: Bool)
        case heard
        case auditioned
        case silentOnCard
        case notApplied
        /// Not read with this routing: cannot be soloed.
        case unread

        init(channel: Int, solo: Set<Int>, listening: MonitorSolo.Listening, routed: Bool,
             readable: Bool = true) {
            guard readable else { self = .unread; return }
            guard solo.contains(channel) else { self = .off(routed: routed); return }
            if !listening.isApplied { self = .notApplied }
            else if listening.silentOnCard.contains(channel) { self = .silentOnCard }
            else if listening.auditioned.contains(channel) { self = .auditioned }
            else { self = .heard }
        }
    }

    let mode: Mode
    let label: String
    let action: (_ exclusive: Bool) -> Void

    var body: some View {
        Button {
            action(NSEvent.modifierFlags.contains(.option))
        } label: {
            glyph
                .frame(width: 12, height: 11)
                .background(RoundedRectangle(cornerRadius: 2).fill(fill))
                .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(outline, lineWidth: outlineWidth))
        }
        .buttonStyle(.plain)
        .disabled(mode == .unread)
        .help(help)
        .accessibilityLabel(Text("Solo \(label)"))
        .accessibilityValue(Text(accessibilityValue))
    }

    @ViewBuilder
    private var glyph: some View {
        switch mode {
        case .auditioned:
            Image(systemName: "ear")
                .font(.system(size: 7, weight: .bold))
                .foregroundStyle(Theme.accentSubInk)
        case .silentOnCard:
            Image(systemName: "speaker.slash.fill")
                .font(.system(size: 6.5, weight: .bold))
                .foregroundStyle(Theme.error)
        case .unread:
            Image(systemName: "speaker.slash")
                .font(.system(size: 6.5, weight: .bold))
                .foregroundStyle(Theme.text3)
        default:
            Text(verbatim: "S")
                .font(.system(size: 8, weight: .heavy, design: .rounded))
                .foregroundStyle(ink)
        }
    }

    private var ink: Color {
        switch mode {
        case .off(let routed): return routed ? Theme.text2 : Theme.text3
        case .heard, .auditioned: return Theme.accentSubInk
        case .silentOnCard: return Theme.error
        case .notApplied: return Theme.text1
        case .unread: return Theme.text3
        }
    }

    private var fill: Color {
        switch mode {
        case .heard, .auditioned: return Theme.warning
        case .off, .silentOnCard, .notApplied, .unread: return Theme.control
        }
    }

    private var outline: Color {
        switch mode {
        case .silentOnCard: return Theme.error
        case .notApplied: return Theme.text2
        default: return Theme.controlOutline
        }
    }

    private var outlineWidth: CGFloat {
        switch mode {
        case .silentOnCard, .notApplied: return 1
        default: return 0.5
        }
    }

    private var help: String {
        switch mode {
        case .auditioned:
            return String(localized: "\(label) is not in this routing: while soloed it is heard on outputs 1–2. Click to take the solo off.")
        case .silentOnCard:
            return String(localized: "\(label) is not sent to SDI: its solo is silent on the card. Open Audio Routing to send it there.")
        case .notApplied:
            return String(localized: "Solo \(label) is set but not heard now: the full mix is.")
        case .unread:
            return String(localized: "\(label) was not read with this routing, so it cannot be soloed. Read All Channels reads every channel.")
        case .off, .heard:
            return String(localized: "Solo \(label): hear it alone. Option-click to solo only this channel. For listening only — nothing is written into the package.")
        }
    }

    private var accessibilityValue: String {
        switch mode {
        case .off: return String(localized: "Off")
        case .heard: return String(localized: "On")
        case .auditioned: return String(localized: "On, heard on outputs 1–2")
        case .silentOnCard: return String(localized: "On, not sent to SDI")
        case .notApplied: return String(localized: "On, not applied")
        case .unread: return String(localized: "Not read with this routing")
        }
    }
}

/// One channel's bar: a segmented column (or row), a held-peak line, and a
/// clip cap at the full-scale end. Drawn in one Canvas: thirty times a
/// second, a view per segment is a lot of views.
struct MeterStrip: View {
    let meter: ChannelMeter
    let axis: Axis
    /// Across the bar: its width standing, its height lying down. Nil keeps
    /// the 9 pt column, and leaves a row's height to its host.
    var thickness: CGFloat? = nil
    /// A source channel a solo has taken out of what is heard.
    var dimmed = false

    /// Segment length in points, and the gap after it. Small enough to read
    /// as a continuous column at a glance, coarse enough that the eye sees a
    /// level rather than noise.
    private static let segment: CGFloat = 3
    private static let step: CGFloat = 4

    var body: some View {
        Canvas { context, size in
            let vertical = axis == .vertical
            let length = vertical ? size.height : size.width
            let thickness = vertical ? size.width : size.height
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black.opacity(0.55)))

            let total = max(1, Int(length / Self.step))
            let lit = max(0, min(total, Int(CGFloat(meter.normalizedLevel) * length / Self.step)))
            for index in 0..<lit {
                let along = CGFloat(index) * Self.step
                let rect = vertical
                    ? CGRect(x: 0, y: length - along - Self.segment, width: thickness, height: Self.segment)
                    : CGRect(x: along, y: 0, width: Self.segment, height: thickness)
                context.fill(Path(rect), with: .color(Self.colour(forSegment: index, of: total)))
            }

            // Held peak.
            if meter.normalizedPeak > 0.001 {
                let at = CGFloat(meter.normalizedPeak) * length
                let rect = vertical
                    ? CGRect(x: 0, y: max(0, length - at), width: thickness, height: 1.5)
                    : CGRect(x: min(length - 1.5, at - 1.5), y: 0, width: 1.5, height: thickness)
                context.fill(Path(rect), with: .color(Self.peakColour(meter.peakDB)))
            }

            // Clip cap — sticky, and the one thing here that must not be
            // missable.
            if meter.isClipped {
                let rect = vertical
                    ? CGRect(x: 0, y: 0, width: thickness, height: 3)
                    : CGRect(x: length - 3, y: 0, width: 3, height: thickness)
                context.fill(Path(rect), with: .color(.red))
            }
        }
        .frame(width: axis == .vertical ? (thickness ?? 9) : nil,
               height: axis == .horizontal ? thickness : nil)
        .clipShape(RoundedRectangle(cornerRadius: 1))
        .opacity(dimmed ? 0.4 : 1)
    }

    /// Colour carries meaning, as everywhere else in this window: green is
    /// headroom, amber is the last 6 dB of it, red is out of it.
    static func colour(forSegment index: Int, of total: Int) -> Color {
        let db = ChannelMeter.floorDB * (1 - Double(index) / Double(max(1, total)))
        if db >= -1 { return .red }
        if db >= -6 { return .orange }
        return DCPPalette.conformant
    }

    static func peakColour(_ peakDB: Double) -> Color {
        if peakDB >= -1 { return .red }
        if peakDB >= -6 { return .orange }
        return .white.opacity(0.8)
    }
}

// MARK: - The meters' commands

/// What the meters' routing control does, apart from any view: the same
/// window the Window menu's Audio Routing opens — there is one routing
/// window, reached from wherever the operator is listening.
enum AudioMeterCommands {
    static let routingWindowID = AlphaDCPApp.audioRoutingWindowID

    static func openRouting(_ openWindow: (String) -> Void) {
        openWindow(routingWindowID)
    }
}

// MARK: - Tearing the meters off

extension AudioMeterPanel {
    /// The tear-off action shared by both placements: the torn-off window
    /// shows the SAME bridge and solo, vertical, never a copy — two meter
    /// banks fed separately would drift, and two instruments disagreeing is
    /// worse than one.
    @MainActor
    static func detachAction(panels: DetachedPanelController?, model: AlphaDCPModel,
                             openRouting: @escaping () -> Void) -> (() -> Void)? {
        guard let panels else { return nil }
        let bridge = model.audioMeters, solo = model.monitorSolo
        return { [weak model] in
            if panels.isDetached(PlayerArea.metersPanelID) {
                panels.reattach(id: PlayerArea.metersPanelID)
            } else {
                // The window, not its view, holds the registration: it ends
                // with the window's close, whatever the view tree does.
                let viewer = UUID()
                bridge.addViewer(viewer)
                panels.detach(id: PlayerArea.metersPanelID,
                              title: String(localized: "Audio Meters"),
                              defaultSize: CGSize(width: 620, height: 260),
                              onClose: { bridge.removeViewer(viewer) }) {
                    AudioMeterPanel(bridge: bridge, solo: solo, axis: .vertical,
                                    openRouting: openRouting, showsPlacement: false,
                                    readAllChannels: { model?.readAllChannels() },
                                    registersAsViewer: false)
                        .padding(8)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Theme.panel)
                }
            }
        }
    }
}
