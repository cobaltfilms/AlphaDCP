import Foundation
import CoreVideo
import CoreMedia
import CoreGraphics
import Combine
import SwiftUI
import AlphaSubCore
import AlphaSubFormats
import AlphaSubUI
import AlphaSubVideo
import AlphaSubDCPPlayback
import AlphaSubDCPRead
import AlphaDCPKit

// MARK: - DeckLink SDI/HDMI output for AlphaDCP
//
// Drives a Blackmagic DeckLink device from DCPPlayer's frame hook. The DCP
// picture is already X'Y'Z'→Rec.709 converted by the Metal path and delivered
// as 32BGRA buffers at display resolution, so the frames handed to the bridge
// are display-referred — exactly what `enqueueVideoFrame` expects.
//
// Degradation: when the Desktop Video SDK is not vendored, DeckLinkBridge
// compiles as a stub — `isRuntimeAvailable` is false, `availableDevices()` is
// empty, and every device call is a no-op. This controller therefore simply
// shows "no devices found" and never crashes or blocks app launch.
//
// Scope notes:
//  - Picture AND sound go out of the card. Sending video alone looked simpler
//    and is why the output appeared laggy: the SDI picture is paced by the
//    hardware clock, several frames behind the moment it was decoded, while
//    the Mac plays the DCP's audio immediately. Nothing is late — the two are
//    just on different clocks, and a picture that trails its sound reads as
//    lag no matter how few frames are buffered. Embedding the audio puts both
//    on the card's clock, where they cannot drift. AlphaSUB reached the same
//    conclusion; this is the half of its DeckLink path that was never ported.
//  - Subtitles are burned in at OUTPUT resolution by DCPOverlayRenderer
//    (AlphaSubUI), from the same pure geometry the on-screen overlay uses, so
//    the two cannot drift. Clean feed suppresses it — what a grading suite or a
//    QC monitor wants, and what you send when the client must see the image
//    alone.
//  - DCPPlayer has a single frame hook; starting output claims it and stopping
//    releases it. Anything else needing the hook must chain through here.

/// What the SDI overlay needs in order to draw, snapshotted.
///
/// Held as a value and swapped whole under a lock, so the compose queue never
/// reads @Published state or copies a cue array per frame. `revision` is bumped
/// by the host on any change that alters the picture — it is half the overlay
/// cache key, the other half being which cues are on screen.
struct DeckLinkSubtitleContext {
    struct Layer {
        var cues: [Subtitle] = []
        var track: Track?
        var style = DCPOverlayStyle()
        /// Added to a cue's times before comparing with the playhead: a
        /// reel-local source sits at its reel's start on the composition
        /// timeline.
        var timeOffset: Double = 0
    }

    var layers: [Layer] = []
    /// The CPL's MainPictureStoredArea and MainPictureActiveArea. Subtitle
    /// percentages are measured against the active area — the rectangle a
    /// projector maps — not against the raster.
    var storedPictureSize: CGSize?
    var activePictureSize: CGSize?
    var revision = 0
}

/// Resolves and caches the burned-in overlay for the frame being composed.
///
/// Lives outside the @MainActor controller because it runs on the compose
/// queue at frame rate. Core Text on a cache miss is far too expensive to do
/// per frame, and a cue is on screen for seconds — so the cache key is the
/// cues currently visible plus the host's revision counter, and a hit is a
/// dictionary-free string compare.
private final class DeckLinkOverlayResolver: @unchecked Sendable {
    private let lock = NSLock()
    private var context = DeckLinkSubtitleContext()
    private var cachedKey: String?
    private var cachedImage: CGImage?
    private var canvasSize: CGSize = .zero
    /// The output fills its raster (Fill Frame): the picture rect overhangs it
    /// the way the composed picture does, so lines stay on the picture.
    private var fillsFrame = false

    func update(_ newContext: DeckLinkSubtitleContext) {
        lock.lock()
        context = newContext
        cachedKey = nil
        cachedImage = nil
        lock.unlock()
    }

    func setCanvasSize(_ size: CGSize) {
        lock.lock()
        if size != canvasSize {
            canvasSize = size
            cachedKey = nil
            cachedImage = nil
        }
        lock.unlock()
    }

    func setFillsFrame(_ fills: Bool) {
        lock.lock()
        if fills != fillsFrame {
            fillsFrame = fills
            cachedKey = nil
            cachedImage = nil
        }
        lock.unlock()
    }

    func invalidate() {
        lock.lock()
        cachedKey = nil
        cachedImage = nil
        lock.unlock()
    }

    /// The overlay for composition time `time`, or nil when no cue is up.
    func overlay(at time: Double) -> CGImage? {
        lock.lock()
        let ctx = context
        let size = canvasSize
        let fills = fillsFrame
        lock.unlock()
        guard size.width >= 1, size.height >= 1 else { return nil }

        var lines: [DCPLinePosition] = []
        var key = "\(ctx.revision)|\(Int(size.width))x\(Int(size.height))|\(fills)"
        var style = DCPOverlayStyle()
        for layer in ctx.layers {
            // The same test the viewer's overlay makes (`PlayerMath.isCueOn`):
            // the reference monitor must not drop a cue the viewer draws.
            for cue in layer.cues where PlayerMath.isCueOn(start: cue.startTime.seconds + layer.timeOffset,
                                                           end: cue.endTime.seconds + layer.timeOffset, at: time)
                && !cue.plainText.isEmpty {
                let position: DCPResolvedPosition
                if let track = layer.track {
                    let p = track.effectivePosition(for: cue)
                    position = DCPResolvedPosition(vertical: p.vertical,
                                                   horizontal: p.horizontal,
                                                   alignment: p.alignment)
                } else {
                    position = DCPResolvedPosition(vertical: cue.verticalPosition,
                                                   horizontal: cue.horizontalPosition,
                                                   alignment: cue.alignment)
                }
                lines.append(contentsOf: DCPLineResolver.lines(for: cue, cuePosition: position))
                // The style of the last layer contributing a cue wins, which is
                // the same thing the on-screen overlay does by drawing layers in
                // order. Bilingual reels carry one style anyway.
                style = layer.style
                key += "|\(cue.id.uuidString)"
            }
        }
        guard !lines.isEmpty else { return nil }

        lock.lock()
        if key == cachedKey, let hit = cachedImage { lock.unlock(); return hit }
        lock.unlock()

        let rect = DCPOverlayGeometry.pictureRect(in: size,
                                                  storedPictureSize: ctx.storedPictureSize,
                                                  activePictureSize: ctx.activePictureSize,
                                                  videoAspect: nil,
                                                  fills: fills)
        let image = DCPOverlayRenderer.render(lines: lines, style: style,
                                              canvasSize: size, pictureRect: rect)
        lock.lock()
        cachedKey = key
        cachedImage = image
        lock.unlock()
        return image
    }
}

/// Off-main frame feed. The DCP display loop calls the hook on its display
/// queue; a slow DeckLink compose must never stall that queue (it also feeds
/// the on-screen layers), so frames are composed on a private serial queue and
/// dropped while one is still in flight. The bridge's pooled frame scheduler is
/// the second drop layer. Same proven pattern as AlphaSub's controller.
private final class DeckLinkFramePipeline: @unchecked Sendable {
    let output: any DeckLinkOutputting

    /// Serial compose/enqueue queue. `.userInteractive` because while output is
    /// active the genlocked monitor is a primary display path.
    private let queue = DispatchQueue(label: "com.alphadcp.decklink.output",
                                      qos: .userInteractive)

    private let lock = NSLock()
    private var running = false
    private var frameInFlight = false
    private var deliveredCount = 0
    private var droppedCount = 0

    /// Draws the subtitles that go out of the card. Nil while clean feed is on,
    /// which is the whole implementation of clean feed.
    private var overlaySource: DeckLinkOverlayResolver?
    /// Composition time, read on the compose queue. AVPlayer's clock is
    /// thread-safe; the @Published mirror on the model is not, and is a frame
    /// or two stale anyway.
    private var clock: (@Sendable () -> Double)?

    init(output: any DeckLinkOutputting) { self.output = output }

    func setOverlay(_ resolver: DeckLinkOverlayResolver?, clock: (@Sendable () -> Double)?) {
        lock.lock()
        overlaySource = resolver
        self.clock = clock
        lock.unlock()
    }

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    /// Frames the card accepted, and frames it never saw — either skipped
    /// because a compose was still in flight, or refused because the card was
    /// behind. Both were silent until the statistics panel existed, which is
    /// how a steady drip of drops passed for "it just feels laggy".
    var totals: (delivered: Int, dropped: Int) {
        lock.lock(); defer { lock.unlock() }
        return (deliveredCount, droppedCount)
    }

    func start() {
        lock.lock()
        running = true
        frameInFlight = false
        deliveredCount = 0
        droppedCount = 0
        lock.unlock()
    }

    /// Runs `body` with the feed held and the compose queue idle, then resumes.
    ///
    /// Used to re-zero the card's timelines: the reset touches the same frame
    /// pool a compose in flight is drawing from, and unlike `stop()` this keeps
    /// the delivered/dropped totals, because a composition reload is not a new
    /// output session as far as the statistics panel is concerned.
    func drain(_ body: () -> Void) {
        lock.lock()
        let wasRunning = running
        running = false
        lock.unlock()
        queue.sync { }
        body()
        lock.lock()
        frameInFlight = false
        running = wasRunning
        lock.unlock()
    }

    /// Stops accepting frames and waits for any in-flight enqueue to finish, so
    /// the caller can safely tear down the bridge right after. Main-thread only.
    func stop() {
        lock.lock()
        running = false
        frameInFlight = false
        lock.unlock()
        queue.sync { }
    }

    /// Called from the DCP display queue via the player's frame hook.
    func feed(_ pixelBuffer: CVPixelBuffer) {
        lock.lock()
        guard running else { lock.unlock(); return }
        guard !frameInFlight else { droppedCount += 1; lock.unlock(); return }
        frameInFlight = true
        let resolver = overlaySource
        let now = clock?() ?? 0
        lock.unlock()

        queue.async { [self] in
            // Resolved and drawn HERE, off main: a cache miss runs Core Text on
            // the compose queue rather than blocking the UI, and the picture the
            // operator is watching is never delayed by the card's copy of it.
            let overlay = resolver?.overlay(at: now)
            // The bridge scales, colour-manages and converts into a pooled frame
            // and schedules it on the hardware clock; playback auto-starts after
            // a short preroll. Returns false when the card is behind — the frame
            // is simply dropped, which is the desired backpressure behaviour.
            let accepted = output.enqueueVideoFrame(pixelBuffer, overlay: overlay)
            lock.lock()
            if accepted { deliveredCount += 1 } else { droppedCount += 1 }
            frameInFlight = false
            lock.unlock()
        }
    }
}

/// Schedules the transport's PCM onto the card's own 48 kHz timeline.
///
/// Separate from the controller because the audio tap fires on a real-time
/// thread and the controller is @MainActor. Holds only what that thread needs:
/// a sample counter, the manual trim, and the output. No allocation, one small
/// lock — an audio callback that blocks is a dropout.
private final class DeckLinkAudioScheduler: @unchecked Sendable {
    private let output: any DeckLinkOutputting
    private let lock = NSLock()
    private var offsetMs: Int = 0
    private var trim = DeckLinkAudioTrim()
    /// Interleaved zeros, grown once and reused: the tap runs on a
    /// real-time audio thread, where allocating is how you get a dropout.
    private var silence: [Float] = []
    /// Remapped output frames. Sized from the main actor when the output comes
    /// up, for the same reason.
    private var remapped: [Float] = []

    /// How many channels the CARD is open for. Two when the stereo fold is
    /// what leaves; the patch's own width, rounded to what Blackmagic accepts,
    /// when the discrete channels do.
    private var channels = 2
    /// What each of the card's channels carries — the SDI destination's
    /// routing. Nil is straight through.
    private var matrix: AudioRoutingMatrix?

    init(output: any DeckLinkOutputting) { self.output = output }

    /// Set from the main actor before the output starts, never while it runs.
    /// `maximumFrames` sizes the remap buffer once: growing it inside the
    /// render callback would be an allocation on the audio thread, and that
    /// is a dropout.
    func configure(channels: Int, matrix: AudioRoutingMatrix?, maximumFrames: Int = 8192) {
        lock.lock()
        self.channels = max(1, channels)
        self.matrix = matrix.map { m in
            var fitted = m
            fitted.resize(outputs: max(1, channels), sources: m.sources)
            return fitted
        }
        remapped = [Float](repeating: 0, count: max(1, channels) * max(1, maximumFrames))
        silence = []
        lock.unlock()
    }

    /// Positive delays the audio. Written from the main actor, read on the
    /// audio thread.
    var offsetMilliseconds: Int {
        get { lock.lock(); defer { lock.unlock() }; return offsetMs }
        set { lock.lock(); offsetMs = newValue; lock.unlock() }
    }

    func reset() {
        lock.lock(); trim.reset(); lock.unlock()
    }

    /// A routing change while the card runs: same width, new crosspoints.
    func setMatrix(_ new: AudioRoutingMatrix) {
        lock.lock()
        var fitted = new
        fitted.resize(outputs: channels, sources: new.sources)
        matrix = fitted
        lock.unlock()
    }

    /// Hands the chunk to the card, moved in time by whatever trim the operator
    /// asked for. The card is running a CONTINUOUS audio stream, in which the
    /// stream time argument is ignored and arrival order is the schedule — so
    /// the offset is applied by putting silence in front of the sound, or by
    /// discarding samples from it, and not by asking politely with a timestamp.
    ///
    /// `sourceChannels` is the width of what arrived. When a map is set the
    /// samples are re-patched into the card's width on the way through;
    /// without one they go as they are, which is the stereo path unchanged.
    func schedule(_ samples: UnsafePointer<Float>, frameCount: Int, sourceChannels: Int) {
        guard frameCount > 0 else { return }
        lock.lock()
        let outputs = channels
        let plan = trim.plan(chunkFrames: frameCount, offsetMilliseconds: offsetMs)
        if plan.silenceFrames > 0 {
            let needed = plan.silenceFrames * outputs
            if silence.count < needed { silence = [Float](repeating: 0, count: needed) }
        }
        let patch = matrix
        // Slices, not a resize: a chunk longer than the buffer we were given
        // is rare, and answering it with an allocation on the audio thread is
        // how a rare event becomes an audible one.
        let capacity = outputs > 0 ? remapped.count / outputs : 0
        lock.unlock()

        if plan.silenceFrames > 0 {
            silence.withUnsafeBufferPointer { buffer in
                if let base = buffer.baseAddress {
                    output.scheduleAudio(base, frameCount: plan.silenceFrames, at: .zero)
                }
            }
        }
        guard plan.passFrames > 0 else { return }
        let start = samples + plan.dropFrames * sourceChannels

        guard let patch, capacity > 0 else {
            output.scheduleAudio(start, frameCount: plan.passFrames, at: .zero)
            return
        }

        var sent = 0
        remapped.withUnsafeMutableBufferPointer { destination in
            guard let base = destination.baseAddress else { return }
            while sent < plan.passFrames {
                let slice = min(capacity, plan.passFrames - sent)
                patch.apply(source: start + sent * sourceChannels,
                            sourceChannels: sourceChannels,
                            frameCount: slice,
                            into: base)
                output.scheduleAudio(base, frameCount: slice, at: .zero)
                sent += slice
            }
        }
    }
}

/// User-facing DeckLink output controller for AlphaDCP: enumerates devices and
/// output modes, holds the user's device/mode/pixel-format choice (persisted in
/// UserDefaults), and streams frames from the attached DCPPlayer while enabled.
@MainActor
final class DeckLinkOutputController: ObservableObject {

    // MARK: Published state (UI)

    /// Devices currently attached. Empty when the SDK/runtime is absent.
    @Published private(set) var devices: [DeckLinkDeviceInfo] = []
    /// Output modes of the selected device. Empty until a device is selected.
    @Published private(set) var modes: [DeckLinkOutputMode] = []
    /// Whether the DeckLink runtime (Desktop Video driver + vendored SDK) exists.
    @Published private(set) var runtimeAvailable = false

    @Published var selectedDeviceID: String? {
        didSet {
            guard selectedDeviceID != oldValue else { return }
            defaults.set(selectedDeviceID, forKey: Key.deviceID)
            // Reloading the modes can replace `selectedModeID` too, and that
            // must not re-open the card on its own — coalesce the pair into
            // one re-open on the settled selection.
            withCoalescedReopen { reloadModes() }
        }
    }
    @Published var selectedModeID: Int64? {
        didSet {
            guard selectedModeID != oldValue else { return }
            defaults.set(selectedModeID.map { NSNumber(value: $0) }, forKey: Key.modeID)
            updateRateMismatch()
            reopenIfStreaming()
        }
    }
    /// Set when the selected output mode runs at a different cadence than the
    /// composition. Non-nil is a fault the operator must see: nothing resamples,
    /// so the hardware queue drains or backs up until the picture visibly trails
    /// its sound. This is what a day of "DeckLink lag" turned out to be.
    @Published private(set) var rateMismatch: DeckLinkRateMatch.Mismatch?
    @Published var pixelFormat: DeckLinkPixelFormat = .yuv8 {
        didSet {
            guard pixelFormat != oldValue else { return }
            defaults.set(pixelFormat.rawValue, forKey: Key.pixelFormat)
            reopenIfStreaming()
        }
    }
    @Published var colorSpace: DeckLinkColorSpace = .p3d65 {
        didSet {
            guard colorSpace != oldValue else { return }
            defaults.set(colorSpace.rawValue, forKey: Key.colorSpace)
            reopenIfStreaming()
        }
    }

    // MARK: SDI Output
    //
    // The same four controls Blackmagic's Desktop Video Setup has, because
    // they are DEVICE settings and an operator who has to leave the app to
    // change how its own output is wired has been handed half a feature.
    // Every one of them is baked in at `enableOutput`, so they re-open a
    // running card exactly as the mode and pixel format do.

    /// What the card converts the output to on the wire. NOT derived from the
    /// pixel format — see `DeckLinkSDIColorSpace`.
    @Published var sdiColorSpace: DeckLinkSDIColorSpace = .ycbcr422 {
        didSet {
            guard sdiColorSpace != oldValue else { return }
            defaults.set(sdiColorSpace.rawValue, forKey: Key.sdiColorSpace)
            reopenIfStreaming()
        }
    }
    @Published var sdiLink: DeckLinkSDILink = .single {
        didSet {
            guard sdiLink != oldValue else { return }
            defaults.set(sdiLink.rawValue, forKey: Key.sdiLink)
            reopenIfStreaming()
        }
    }
    @Published var sdi3GFormat: DeckLinkSDI3GFormat = .levelB {
        didSet {
            guard sdi3GFormat != oldValue else { return }
            defaults.set(sdi3GFormat.rawValue, forKey: Key.sdi3G)
            reopenIfStreaming()
        }
    }

    /// The link options this device has. Single is universal; the other two are
    /// offered only where the hardware reports them, so the menu never lists a
    /// connector arrangement the card cannot make.
    var availableSDILinks: [DeckLinkSDILink] {
        var links: [DeckLinkSDILink] = [.single]
        if output.supportsDualLinkSDI { links.append(.dual) }
        if output.supportsQuadLinkSDI { links.append(.quad) }
        return links
    }
    /// Whether the 3G level is worth showing at all.
    var supportsSMPTELevelA: Bool { output.supportsSMPTELevelA }

    /// True while frames are being pushed to the card.
    @Published private(set) var isStreaming = false
    /// Last failure, human-readable. Cleared by the next successful start.
    @Published private(set) var lastError: String?

    // MARK: Host-provided inputs

    /// The composition's edit rate (e.g. 24.0). Pre-picks a matching output mode
    /// when the user has no stored choice, and is the rate every mode is judged
    /// against afterwards. Set by the host when a composition loads.
    var preferredFPS: Double? {
        didSet {
            guard preferredFPS != oldValue else { return }
            // A composition at a new rate invalidates a stored mode chosen for
            // the previous one, so re-pick when nothing runs at the new rate's
            // cadence but something else does.
            if let fps = preferredFPS,
               let current = modes.first(where: { $0.id == selectedModeID }),
               !DeckLinkRateMatch.matches(modeFPS: current.fps, sourceFPS: fps),
               !DeckLinkRateMatch.exactMatches(in: modes, sourceFPS: fps).isEmpty {
                selectedModeID = DeckLinkRateMatch.preferredMode(from: modes,
                                                                 sourceFPS: fps,
                                                                 sourceSize: sourceDisplaySize)?.id
            }
            updateRateMismatch()
        }
    }

    /// The source's true display size (container/active-area corrected), e.g.
    /// 2048×1080 or 1998×1080. Forwarded to the bridge so the picture fills the
    /// raster at its real aspect. `.zero` falls back to the coded buffer size.
    /// Safe to set live while streaming.
    var sourceDisplaySize: CGSize = .zero {
        didSet {
            guard isStreaming, sourceDisplaySize != oldValue else { return }
            output.setSourceDisplaySize(sourceDisplaySize)
        }
    }

    // MARK: Internals

    private enum Key {
        static let deviceID = "alphadcp.decklink.deviceID"
        static let modeID = "alphadcp.decklink.modeID"
        static let pixelFormat = "alphadcp.decklink.pixelFormat"
        static let colorSpace = "alphadcp.decklink.colorSpace"
        static let embedAudio = "alphadcp.decklink.embedAudio"
        static let audioOffsetMs = "alphadcp.decklink.audioOffsetMs"
        static let cleanFeed = "alphadcp.decklink.cleanFeed"
        static let fillsFrame = "alphadcp.decklink.fillsFrame"
        static let sdiColorSpace = "alphadcp.decklink.sdiColorSpace"
        static let sdiLink = "alphadcp.decklink.sdiLink"
        static let sdi3G = "alphadcp.decklink.sdi3G"
    }

    private let output: any DeckLinkOutputting
    /// The transport whose audio is mastered to SDI. Weak: the model owns it,
    /// and a controller must never keep a dead engine alive.
    weak var engine: PlaybackEngine? {
        didSet { observeTransport() }
    }
    private var transportObserver: AnyCancellable?

    /// Re-prime the card each time the transport starts moving again.
    ///
    /// Everything that happens while the transport is stopped — a seek, a
    /// scrub, a composition reloaded under the player — leaves the card's two
    /// queues describing a position that is no longer the current one. Clearing
    /// them at the moment playback resumes costs one preroll (four frames) and
    /// means SDI can never inherit an offset from whatever the operator did
    /// while paused.
    private func observeTransport() {
        transportObserver = engine?.$direction
            .removeDuplicates()
            .sink { [weak self] direction in
                guard let self, direction != .paused else { return }
                MainActor.assumeIsolated { self.reprime() }
            }
    }
    /// Embed the DCP's sound in the SDI stream. Off means video only, which is
    /// what a genlocked picture-only monitor wants — and reintroduces the
    /// apparent lag, since the Mac's own output is then the only sound.
    @Published var embedAudio = true {
        didSet {
            defaults.set(embedAudio, forKey: Key.embedAudio)
            // Out of the negative half, which only the card's stream can
            // honour: otherwise a −200 left from an embedded session would hold
            // the Mac back by nothing while the menu went on saying −200.
            let fitted = DeckLinkAudioOffset.clamped(audioOffsetMs, embedded: embedAudio)
            if fitted != audioOffsetMs { audioOffsetMs = fitted }
            // The trim belongs to a different path now.
            applyAudioOffset()
            // The channel count is fixed when the output is enabled, so this
            // only takes effect on the next start — reopen if already running.
            if isStreaming { start() }
        }
    }
    /// Send the picture with no subtitles burned in — what a grading suite or
    /// a QC monitor wants, and what you send when the client must judge the
    /// image alone. Applies from the next composed frame.
    @Published var cleanFeed = false {
        didSet {
            defaults.set(cleanFeed, forKey: Key.cleanFeed)
            applyOverlaySource()
        }
    }
    /// Fill the SDI raster instead of fitting the whole picture: no black bars,
    /// and what overhangs is cropped, centred. A Flat (1.85) on 1080p (1.78)
    /// fits as 1920×1038 with 21 px above and below; filled, it is its middle
    /// 1920 columns at 1:1. Subtitles are laid out on the picture as composed,
    /// so they move with it. Applies from the next composed frame.
    @Published var fillsFrame = false {
        didSet {
            defaults.set(fillsFrame, forKey: Key.fillsFrame)
            output.setFillsFrame(fillsFrame)
            overlays.setFillsFrame(fillsFrame)
        }
    }
    /// Manual A/V trim in milliseconds: positive delays the sound relative to
    /// the SDI picture. Which sound depends on where it is coming out.
    ///
    /// Embedding, the trim is spent on the card's own audio stream. NOT
    /// embedding — a room whose sound leaves by a USB interface while only
    /// picture goes through the card — the trim has to hold back the Mac's own
    /// output instead, because the card's audio is not what anyone is hearing.
    /// Same control, same sign, the only difference being which path is late.
    @Published var audioOffsetMs: Int = 0 {
        didSet {
            // @Published: assigning here calls didSet again, so the clamped
            // value is stored and applied by that second call.
            let fitted = DeckLinkAudioOffset.clamped(audioOffsetMs, embedded: embedAudio)
            if fitted != audioOffsetMs {
                audioOffsetMs = fitted
                return
            }
            defaults.set(audioOffsetMs, forKey: Key.audioOffsetMs)
            applyAudioOffset()
        }
    }

    /// How many channels the playing composition's sound has. Set by the
    /// model with each load; the routing is worked out against it.
    var packageChannels: Int?

    /// The channels soloed while listening (`MonitorSolo`), set by the model
    /// with each routing change. Applied to what the card is handed, never
    /// to the routing the SDI destination keeps.
    var soloedSources: Set<Int> = []

    /// The SDI destination's routing, at the width the card is opened for,
    /// as stored: no solo.
    var sdiRouting: AudioRoutingMatrix {
        let routing = DCPAudioRoutingSettings.shared
        return routing.matrix(for: .sdi, outputs: routing.sdiChannels,
                              sourceChannels: packageChannels ?? max(2, engine?.audioChannelCount ?? 2))
    }

    /// What the card is handed: its routing with any solo applied. Never
    /// auditioned — a channel the SDI routing sends nowhere stays silent on
    /// the card, which feeds a projection chain (`MonitorSolo.Listening`).
    var sdiMatrix: AudioRoutingMatrix {
        sdiRouting.soloing(soloedSources)
    }

    /// The card is sending sound now (not merely set up to).
    var carriesSound: Bool { isStreaming && embedAudio }

    /// The card's width as it was opened, to tell a crosspoint change (applied
    /// at once) from a width change (re-opens the output).
    private var openedAudioChannels = 0

    /// A routing changed: heard at once, or the card re-opened when the
    /// number of channels it carries changed.
    func applyRouting() {
        guard isStreaming, embedAudio else { return }
        if DCPAudioRoutingSettings.shared.sdiChannels != openedAudioChannels {
            reopenIfStreaming()
        } else {
            audio.setMatrix(sdiMatrix)
        }
    }

    private func applyAudioOffset() {
        if embedAudio {
            audio.offsetMilliseconds = audioOffsetMs
            engine?.localAudioDelayMilliseconds = 0
        } else {
            audio.offsetMilliseconds = 0
            // The Mac's output can be held back but not brought forward: the
            // picture is the late one, so this is the direction that helps.
            engine?.localAudioDelayMilliseconds = max(0, audioOffsetMs)
        }
    }
    /// Off-main audio scheduling state. The tap fires on a real-time audio
    /// thread and the controller is @MainActor, so the counter and the trim it
    /// reads cannot live on the controller.
    private let audio: DeckLinkAudioScheduler
    private let defaults: UserDefaults
    private let pipeline: DeckLinkFramePipeline
    /// Draws and caches the burned-in subtitles. Always fed; whether the
    /// pipeline is pointed at it is what clean feed decides.
    private let overlays = DeckLinkOverlayResolver()

    /// The player whose frame hook feeds output. Weak: the host rebuilds the
    /// DCPPlayer every time composition playback (re)starts, and the controller
    /// must not keep a dead one alive.
    private weak var player: DCPPlayer?

    init(output: any DeckLinkOutputting = DeckLinkOutput(),
         defaults: UserDefaults = .standard) {
        self.output = output
        self.defaults = defaults
        self.pipeline = DeckLinkFramePipeline(output: output)
        self.audio = DeckLinkAudioScheduler(output: output)

        // Restore the persisted selection; validated against real hardware on
        // the first refreshDevices().
        selectedDeviceID = defaults.string(forKey: Key.deviceID)
        selectedModeID = (defaults.object(forKey: Key.modeID) as? NSNumber)?.int64Value
        if let raw = defaults.object(forKey: Key.pixelFormat) as? Int,
           // `migrating`, not `init(rawValue:)`: the withdrawn 8-bit RGB option
           // is carried up to 10-bit RGB rather than silently falling back to
           // the 4:2:2 default, which would look like the app forgetting.
           let fmt = DeckLinkPixelFormat.migrating(storedRawValue: raw) {
            pixelFormat = fmt
        }
        if let raw = defaults.object(forKey: Key.sdiColorSpace) as? Int,
           let cs = DeckLinkSDIColorSpace(rawValue: raw) {
            sdiColorSpace = cs
        }
        if let raw = defaults.object(forKey: Key.sdiLink) as? Int,
           let link = DeckLinkSDILink(rawValue: raw) {
            sdiLink = link
        }
        if let raw = defaults.object(forKey: Key.sdi3G) as? Int,
           let g = DeckLinkSDI3GFormat(rawValue: raw) {
            sdi3GFormat = g
        }
        if let raw = defaults.object(forKey: Key.colorSpace) as? Int,
           let cs = DeckLinkColorSpace(rawValue: raw) {
            colorSpace = cs
        }
        if defaults.object(forKey: Key.embedAudio) != nil {
            embedAudio = defaults.bool(forKey: Key.embedAudio)
        }
        audioOffsetMs = DeckLinkAudioOffset.clamped(defaults.integer(forKey: Key.audioOffsetMs),
                                                 embedded: embedAudio)
        audio.offsetMilliseconds = embedAudio ? audioOffsetMs : 0
        cleanFeed = defaults.bool(forKey: Key.cleanFeed)
        fillsFrame = defaults.bool(forKey: Key.fillsFrame)
        overlays.setFillsFrame(fillsFrame)

        // Enumerate now, so the device is there the first time the Video Output
        // menu is opened. This used to happen in the settings sheet's onAppear;
        // when the sheet went away nothing called it, and the card only
        // appeared after the operator pressed Refresh Devices — which reads as
        // "the app cannot see my hardware".
        refreshDevices()

        // And again whenever the app comes forward. A Thunderbolt card gets
        // plugged in, or its driver restarted, while the app sits in the
        // background; coming back to it is exactly when the list must be right.
        // Cheaper and less surprising than a polling timer.
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshDevices() }
            }
    }

    deinit {
        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
        }
    }

    private var activationObserver: NSObjectProtocol?

    // MARK: - Subtitles on the output

    /// Replaces the cues, styles and picture areas the burn-in draws from.
    /// Called by the host when the composition, its subtitle sources or their
    /// styles change — never per frame.
    func updateSubtitleContext(_ context: DeckLinkSubtitleContext) {
        overlays.update(context)
    }

    /// The clock the overlay is resolved against, in composition seconds. Set
    /// by the host alongside the engine; read on the compose queue, so it must
    /// be safe to call from any thread (AVPlayer's own time is).
    func setClock(_ clock: (@Sendable () -> Double)?) {
        self.clock = clock
        applyOverlaySource()
    }

    private var clock: (@Sendable () -> Double)?

    private func applyOverlaySource() {
        pipeline.setOverlay(cleanFeed ? nil : overlays, clock: clock)
    }

    // MARK: - Player attachment

    /// Points the controller at the player's frame hook. Call whenever the host
    /// builds a new DCPPlayer (every composition playback start). Re-wires the
    /// hook immediately when streaming; otherwise just remembers the player.
    /// Pass nil when playback ends.
    func attach(to player: DCPPlayer?) {
        let changed = self.player !== player
        if changed {
            self.player?.setFrameHook(nil)
        }
        self.player = player
        // A different player means a different picture on a transport that has
        // just been reloaded and re-seeked. Everything the card still holds
        // describes the previous one, so it has to go before the first new
        // frame arrives — see `reprime()`.
        if changed { reprime() }
        guard isStreaming, let player else { return }
        let pipeline = self.pipeline
        player.setFrameHook { pixelBuffer in pipeline.feed(pixelBuffer) }
    }

    /// Re-zero the card's scheduled timelines after a transport discontinuity —
    /// a composition reloaded under the player, media replaced, a seek across
    /// a reload.
    ///
    /// Both timelines are free-running counters: video schedules each accepted
    /// frame one frame-duration after the last, and audio is handed to the card
    /// in continuous mode, where it plays in the order it was scheduled. Neither
    /// knows the transport jumped. Left alone across a reload the card goes on
    /// playing buffered sound from the old position under picture from the new
    /// one, which is the "SDI is out of sync with the player, but re-opening the
    /// project fixes it" fault: re-opening rebuilt the output from scratch,
    /// which is all this does, without dropping the SDI signal.
    func reprime() {
        guard isStreaming else { return }
        pipeline.drain {
            output.stopScheduledPlayback()
            audio.reset()
        }
    }

    // MARK: - Enumeration

    /// Re-enumerates attached devices and refreshes the mode list. Safe to call
    /// any time (e.g. on settings-view appear, or on a device-hotplug timer).
    /// With the stub bridge this just reports "no devices".
    func refreshDevices() {
        runtimeAvailable = type(of: output).isRuntimeAvailable
        devices = type(of: output).availableDevices()

        if let id = selectedDeviceID, devices.contains(where: { $0.id == id }) {
            // Selection still valid.
        } else if isStreaming {
            // The streamed-from device vanished.
            stop()
            lastError = String(localized: "The DeckLink device was disconnected.")
        } else {
            selectedDeviceID = devices.first?.id
        }
        reloadModes()
    }

    private func reloadModes() {
        guard let id = selectedDeviceID else {
            modes = []
            selectedModeID = nil
            return
        }
        modes = output.availableModes(deviceID: id)
        guard !modes.isEmpty else {
            selectedModeID = nil
            return
        }
        if let current = selectedModeID, modes.contains(where: { $0.id == current }) {
            updateRateMismatch()
            return
        }
        // Rate first, and rate absolutely — see DeckLinkRateMatch.preferredMode.
        selectedModeID = DeckLinkRateMatch.preferredMode(from: modes,
                                                         sourceFPS: preferredFPS,
                                                         sourceSize: sourceDisplaySize)?.id
    }

    private func updateRateMismatch() {
        rateMismatch = DeckLinkRateMatch.mismatch(
            mode: modes.first { $0.id == selectedModeID },
            sourceFPS: preferredFPS,
            available: modes)
    }

    // MARK: - Streaming

    /// Depth of an in-progress change that will re-open the output when it
    /// settles. Picking a device reloads the mode list, which can in turn
    /// replace the selected mode; without this the cascade re-opened the card
    /// twice, the first time on the mode that was about to be discarded.
    private var reopenSuppression = 0

    /// Run `body`, then re-open once for everything it changed.
    private func withCoalescedReopen(_ body: () -> Void) {
        reopenSuppression += 1
        body()
        reopenSuppression -= 1
        reopenIfStreaming()
    }

    /// Re-apply the current device / mode / pixel format / colour space to a
    /// card that is already running.
    ///
    /// All four are baked into the hardware by `enableOutput`, which only runs
    /// inside `start()`. Changing one while output was live therefore persisted
    /// the new value, redrew the menu with a tick beside it, and left the card
    /// on the raster and pixel format it was enabled with — an operator setting
    /// DCI 2K RGB 10-bit and watching the FSI stay on 1920×1080 YCbCr 4:2:2,
    /// with nothing anywhere saying why. `embedAudio` already re-opened for
    /// exactly this reason; these four were the rest of it.
    ///
    /// AlphaSUB has always done this — every one of its equivalents calls
    /// `reconfigureDeckLink()`. This is the half of that path the AlphaDCP port
    /// left behind.
    private func reopenIfStreaming() {
        guard reopenSuppression == 0, isStreaming else { return }
        start()
    }

    /// Opens the selected device, enables output at the selected mode, and starts
    /// pushing frames from the attached player. Failures are reported via
    /// `lastError`; nothing throws.
    func start() {
        stop()
        guard let deviceID = selectedDeviceID else {
            lastError = DeckLinkError.noDeviceOpen.localizedDescription
            return
        }
        guard let modeID = selectedModeID else {
            lastError = DeckLinkError.noModeSelected.localizedDescription
            return
        }
        guard output.open(deviceID: deviceID) else {
            lastError = DeckLinkError.noDeviceOpen.localizedDescription
            return
        }
        // BEFORE enableOutput: these are device-level settings the card reads
        // when the output comes up, and they persist across processes — so
        // they are written every time rather than only when they change, or a
        // card left in RGB by the last session stays there.
        let sdiWarning = output.applySDISettings(colorSpace: sdiColorSpace,
                                                 link: sdiLink,
                                                 threeGig: sdi3GFormat)
        // The card's width is decided here and nowhere else, so the scheduler,
        // the enable call and the sink all agree: 2, 8 or 16, which is all
        // Blackmagic takes — anything else it silently declines.
        let cardChannels = DCPAudioRoutingSettings.shared.sdiChannels
        openedAudioChannels = embedAudio ? cardChannels : 0
        audio.configure(channels: embedAudio ? cardChannels : 2, matrix: sdiMatrix)
        if case .failure(let error) = output.enableOutput(modeID: modeID,
                                                          pixelFormat: pixelFormat,
                                                          colorSpace: colorSpace,
                                                          audioChannels: embedAudio ? cardChannels : 0) {
            output.close()
            if DeckLinkError.isOutputBusy(error) {
                // Named, and said where it cannot be missed: the only trace
                // used to be "EnableVideoOutput failed" at the bottom of the
                // Video Output menu, while the monitor stayed on whatever the
                // other program was sending.
                lastError = DeckLinkError.outputBusy.localizedDescription
                warnOutputBusy()
            } else {
                lastError = error.localizedDescription
            }
            return
        }
        outputBusyWarned = false
        output.setSourceDisplaySize(sourceDisplaySize)
        output.setFillsFrame(fillsFrame)
        // The overlay is drawn at OUTPUT resolution, so text is crisp on the
        // monitor rather than being a scaled-up copy of a preview-sized render.
        if let mode = modes.first(where: { $0.id == modeID }) {
            overlays.setCanvasSize(CGSize(width: mode.width, height: mode.height))
        }
        applyOverlaySource()
        audio.reset()
        pipeline.start()
        if let player {
            let pipeline = self.pipeline
            player.setFrameHook { pixelBuffer in pipeline.feed(pixelBuffer) }
        }
        // Picture comes from the Grok player's frame hook — a DCP has nothing
        // in the AVPlayer's video output — but the engine is playing the DCP's
        // extracted WAV, so its tap is where the sound comes from.
        if embedAudio {
            // Every channel, taken before anything folds them, through the
            // SDI routing — a stereo fold is a routing like any other.
            let audio = self.audio
            engine?.audioProgramSink = { samples, channels, frames in
                audio.schedule(samples, frameCount: frames, sourceChannels: channels)
            }
        }
        // The sound now leaves by the card. If the Mac keeps playing it too,
        // the operator hears the desk — which is ahead of the SDI monitor by
        // the card's buffering and the monitor's own processing — and reads
        // that as the picture running late.
        engine?.localOutputMuted = embedAudio
        applyAudioOffset()
        isStreaming = true
        // Output is up, so this is not an error — but a card that quietly
        // ignored half the request must still say so. `lastError` is the one
        // place the UI already shows a sentence about the output, and an empty
        // one beside a monitor showing the wrong format is how this fault went
        // unexplained in the first place.
        lastError = sdiWarning ?? output.configurationWarning
    }

    /// Set once the operator has been told the output is taken, cleared when
    /// it next comes up. `start` is also called by every setting that reopens
    /// the output, and one answer to "it's busy" is enough.
    private var outputBusyWarned = false
    private var outputBusyWarnedAt = Date.distantPast

    /// Tells the operator another application has the SDI output.
    private func warnOutputBusy() {
        // Once per attempt, not once until it works: the alert says "turn the
        // output on again", so the next press has to answer too. The window
        // only absorbs the burst of re-opens a single setting change makes.
        let now = Date()
        if outputBusyWarned, now.timeIntervalSince(outputBusyWarnedAt) < 3 { return }
        outputBusyWarned = true
        outputBusyWarnedAt = now
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "The SDI output is in use by another application")
        alert.informativeText = String(localized: "AlphaDCP can't send picture to the DeckLink card while another program is using its output. Quit that program (DaVinci Resolve, Media Express, Desktop Video…) or release its video output, then turn the SDI output on again.")
        alert.addButton(withTitle: String(localized: "OK"))
        // Deferred: `start` runs inside menu actions and property observers,
        // and a modal alert raised from there re-enters them.
        DispatchQueue.main.async { alert.runModal() }
    }

    /// Stops the frame feed, releases the player's hook, and closes the device.
    /// Safe to call when not streaming.
    func stop() {
        guard isStreaming else { return }
        player?.setFrameHook(nil)
        engine?.audioTapSink = nil
        engine?.audioProgramSink = nil
        engine?.localOutputMuted = false
        // The picture is gone, so the reason to hold the sound back is too.
        engine?.localAudioDelayMilliseconds = 0
        pipeline.stop()
        output.stopScheduledPlayback()
        output.close()
        isStreaming = false
        // The cached overlay was drawn for the mode just closed; the next
        // start may be at another raster.
        overlays.invalidate()
    }

    /// Frames still queued in the hardware (diagnostics).
    var bufferedVideoFrameCount: Int { output.bufferedVideoFrameCount }

    /// Frames the card took, and frames it never got, since output started.
    var frameTotals: (delivered: Int, dropped: Int) { pipeline.totals }
}
