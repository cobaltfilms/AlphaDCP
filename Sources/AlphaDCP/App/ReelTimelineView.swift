import SwiftUI
import AlphaSubDCPNaming
import AppKit
import AlphaSubDCPRead
import AlphaSubWaveform
import AlphaDCPKit

// MARK: - Reel timeline
//
// The multi-lane reel timeline: ruler / REELS / PICTURE / SOUND / SUBTITLE /
// MARKERS, plus the playhead. Built on the WaveformOverlay architecture
// (Sources/AlphaSub/UI/WaveformOverlay.swift) — linear viewport map,
// static-content NSImage cache invalidated by a signature hash, a 60 Hz timer
// driving the playhead only, priority-chained mouseDown hit-testing, keyDown
// transport — as a new class, not a subclass: WaveformOverlay's coupling to
// subtitling makes parameterising it a trap.
//
// The view is a pure function of its inputs. Every mutation is emitted as a
// closure call; the host owns `markDirty(); snapshotForUndo(); mutate;
// syncPlaybackTimebase`.

// MARK: Pure geometry/formatting helpers
//
// File-scope and internal so a future test target can exercise them directly.

/// HH:MM:SS:FF in composition time. Non-integer edit rates (24000/1001) round
/// the frame number — the ruler is a reading aid, not a spotting tool.
func reelTimelineTimecode(_ seconds: Double, editRate: Double) -> String {
    let fps = editRate > 0 ? editRate : 24
    let roundedFps = max(1, Int(fps.rounded()))
    let totalFrames = max(0, Int((seconds * fps).rounded()))
    let ff = totalFrames % roundedFps
    let totalSeconds = totalFrames / roundedFps
    return String(format: "%02d:%02d:%02d:%02d",
                  totalSeconds / 3600, (totalSeconds / 60) % 60, totalSeconds % 60, ff)
}

/// Compact reel-duration label: "20s" under a minute, "1:25" above.
func reelTimelineDurationLabel(_ seconds: Double) -> String {
    if seconds < 60 { return String(format: "%.0fs", seconds.rounded()) }
    let total = Int(seconds.rounded())
    return String(format: "%d:%02d", total / 60, total % 60)
}

/// Adaptive tick ladder, copied from WaveformOverlay's ruler.
func reelTimelineRulerInterval(pps: CGFloat, minPx: CGFloat = 80) -> Double {
    let spm = Double(minPx / max(pps, 0.01))
    for i: Double in [0.04, 0.1, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600] {
        if i >= spm { return i }
    }
    return 600
}

/// The time to seek to for frame `frame`: a thousandth of a frame INTO it.
///
/// The picture shows frame ⌊time × rate⌋, and `Double(frame) / rate` is not
/// always ≥ the frame's exact start once it has been through a division, a
/// CMTime and back. A seek that lands a hair early shows the previous frame,
/// and the next arrow press appears to do nothing.
func reelTimelineSeconds(ofFrame frame: Int, editRate: Double) -> Double {
    (Double(frame) + 0.001) / max(editRate, 1)
}

/// The time to seek to so that a cue starting at `cueStart` is ON SCREEN: the
/// first frame the cue is visible on, entered a thousandth of a frame in.
///
/// A cue's time-in rarely is a frame's exact start once it has been through a
/// file: an SRT states milliseconds, a DCP ticks of 1/250 s, and a division
/// leaves 10.041666… a hair under the frame it means. Seeking to those seconds
/// as they stand showed frame ⌊time × rate⌋ — the frame BEFORE the cue — so
/// clicking a line in the subtitle inspector put the playhead one frame early
/// and the subtitle it was clicked for was not there.
///
/// A start within 1% of a frame boundary is that frame (float noise, either
/// side). A start genuinely inside a frame goes to the NEXT one: the cue is
/// not up for the whole of the frame it starts in, and it is on the next.
func reelTimelineSeconds(showingCueStartingAt cueStart: Double, editRate: Double) -> Double {
    let rate = max(editRate, 1)
    let frame = Int((max(0, cueStart) * rate - 0.01).rounded(.up))
    return reelTimelineSeconds(ofFrame: max(0, frame), editRate: rate)
}

/// The time the subtitle overlay is resolved at, for a clock reading `time`:
/// the frame on screen, sampled where `reelTimelineSeconds(showingCueStartingAt:)`
/// says a cue begins — a hundredth of a frame in.
///
/// Parked on a frame, the overlay's clock is that frame's exact start
/// (`DCPPlaybackClock.time(ofFrame:)`). A cue's start out of an SRT
/// (milliseconds) or a DCP file (1/250 s ticks) is often a hair AFTER it —
/// frame 241 at 24 fps is 10.041666 s, the SRT says 10.042 — so the cue the
/// playhead had just been sent to failed `start <= time` and was not drawn,
/// on some cues and not others (Paul, 2026-11-23). Sampling inside the frame,
/// at the same 1 % the seek uses, puts the jump and the overlay on one rule:
/// the frame a double-click lands on is the frame its cue is drawn on.
func reelOverlayTime(_ time: Double, editRate: Double) -> Double {
    guard time.isFinite else { return time }
    let rate = max(editRate, 1)
    // A clock a nanosecond short of a frame still reads as that frame.
    let frame = (time * rate + 0.001).rounded(.down)
    return (frame + 0.01) / rate
}

/// Where an arrow-key step from `time` lands: counted in FRAMES, not by
/// adding 1/rate to the seconds.
///
/// Adding 1/rate and rounding down again left 8% of frames where → did
/// nothing even with the playhead exactly on a frame, and every frame when it
/// sat a nanosecond early — as the player clock does after a jump to a marker
/// (Paul, 2026-09-13: "near a marker the right arrow doesn't work"). A
/// playhead within 1% of a frame's start counts as on that frame; anywhere
/// else inside a frame counts as the frame on screen.
func reelTimelineStepTarget(from time: Double, by delta: Int, editRate: Double, frameCount: Int) -> Double {
    let rate = max(editRate, 1)
    let current = Int((max(0, time) * rate + 0.01).rounded(.down))
    let target = min(max(0, current + delta), max(0, frameCount - 1))
    return reelTimelineSeconds(ofFrame: target, editRate: rate)
}

/// Pull `t` onto the nearest snap candidate within `threshold` seconds.
/// Returns nil when nothing is close enough (no snap).
func reelTimelineSnapTarget(_ t: Double, candidates: [Double], threshold: Double) -> Double? {
    var best: Double?
    var bestD = threshold
    for c in candidates {
        let d = abs(c - t)
        if d <= bestD { bestD = d; best = c }
    }
    return best
}

/// Reorder drop position (0...ranges.count, pre-removal coordinates): the
/// index of the segment whose midpoint is right of the cursor.
func reelTimelineInsertionIndex(ranges: [(start: Double, end: Double)], at t: Double) -> Int {
    for (i, r) in ranges.enumerated() where t < (r.start + r.end) / 2 { return i }
    return ranges.count
}

// MARK: - The cut's symbol

/// The cut, one symbol wherever it is offered: the timeline's razor tool and
/// the Composition pane's Split are the same edit, so they look the same
/// (#15).
enum CutSymbol {
    static let name = "scissors"
}

// MARK: - Sound analysis status

/// Where the sound lane's analysis is, from `TimelineWaveformStore`: the lane
/// says so while it runs, or why it failed, rather than sitting empty — a
/// feature takes minutes, and an empty lane reads as broken.
struct TimelineSoundAnalysis: Equatable {
    var isAnalysing = false
    /// 0…1.
    var progress: Double = 0
    var failure: String?
    /// The channels the analysis found, known before its peaks are.
    var channelCount: Int?
}

// MARK: - Shared control state

/// Glue between the SwiftUI control bar and the canvas NSView. The bar owns
/// no behaviour of its own: the canvas stays the source of truth for the
/// tool (the C/V keys live in its keyDown) and for the zoom, publishes its
/// state up through this object, and the bar sends commands back down via
/// `nsView`. Moving the controls out of the canvas is user feedback: painted
/// over the ruler they overlapped the timecode labels and the playhead and
/// left no room to click.
@MainActor
final class ReelTimelineControlState: ObservableObject {
    @Published var tool: ReelTimelineNSView.TimelineTool = .selection
    /// Logarithmic zoom slider position: 0 = tightest zoom, 1 = fit-all.
    @Published var zoomSliderValue: Double = 1
    @Published var zoomEnabled = false
    @Published var fitEnabled = false
    /// The sound lane's vertical gain, ×1 to ×8 (linear scale). Remembered.
    @Published var waveGain: Int = ReelTimelineControlState.storedWaveGain {
        didSet { UserDefaults.standard.set(waveGain, forKey: Self.waveGainKey) }
    }
    static let waveGainKey = "dcpTimelineWaveGain"
    static let waveGains = [1, 2, 4, 8]
    /// ×2 until chosen: a cinema mix's dialogue sits around -20 dBFS, a tenth
    /// of the row at ×1.
    static var storedWaveGain: Int {
        let stored = UserDefaults.standard.integer(forKey: waveGainKey)
        return waveGains.contains(stored) ? stored : 2
    }
    /// Command target, set by the representable's makeNSView. Weak — the
    /// canvas owns its own lifetime.
    weak var nsView: ReelTimelineNSView?
}

// MARK: - SwiftUI wrapper
//
// A VStack: the control bar (tool picker + zoom controls as real AppKit
// controls with real hit targets), a divider, then the timeline canvas.

struct ReelTimelineView: View {
    let composition: DCPComposition
    /// Markers keyed by reel index (composition-relative positions are
    /// derived from `composition.reelOffsets`).
    let markerSets: [Int: [DCPMarker]]
    /// Cue spans in composition-time seconds, flattened by the host. When
    /// non-empty the SUBTITLE lane draws one small dark bar per cue at its
    /// real time position; when empty the lane falls back to the per-reel
    /// presence/ghost rendering.
    var cuesForTimeline: [(start: Double, end: Double)] = []
    /// The text of each cue in `cuesForTimeline`, same order and count
    /// (`SubtitleTimebase.timelineTexts`). Empty, or a count that does not
    /// match, draws the blocks without text.
    var cueTextsForTimeline: [String] = []
    /// Per-channel peaks for the whole composition, or nil while the analysis
    /// is still running. Drives the expanded SOUND lane.
    var waveformPeaks: MultiChannelPeaks? = nil
    /// Picture track files the host knows are encrypted (the asset pool's
    /// `isEncrypted`), even where a reel's ref carries no key id. The
    /// timeline never tries to decode a thumbnail from one.
    var encryptedPicturePaths: Set<String> = []
    /// The sound analysis's progress or failure, shown in the sound lane
    /// until the peaks arrive.
    var soundAnalysis = TimelineSoundAnalysis()
    @Binding var selection: Set<Int>
    /// Visible window in seconds. `visibleDuration == 0` means fit-all.
    @Binding var visibleStart: Double
    @Binding var visibleDuration: Double
    /// Playhead position in seconds — read off the 60 Hz timer, never a
    /// @Published (a 60 Hz playhead must bypass SwiftUI diffing).
    let timeProvider: () -> Double
    /// Which way the picture runs, read off the same timer: positive
    /// forward, negative in reverse, 0 at rest. While it runs, the window
    /// keeps the playhead in the middle.
    var directionProvider: () -> Float = { 0 }

    var onSeek: (Double) -> Void = { _ in }
    /// ⌘B — cut at the given composition time.
    var onCut: (Double) -> Void = { _ in }
    /// Delete everything before / after a time (the playhead).
    var onTrimStart: (Double) -> Void = { _ in }
    var onTrimEnd: (Double) -> Void = { _ in }
    /// Delete the selected reels and close the gap (⌫ on the timeline).
    var onDeleteReels: ([Int]) -> Void = { _ in }
    /// Slide the sound under the picture (⌥← / ⌥→, ⌘-drag in the SOUND lane).
    var onSlipSound: (SoundSlipRequest) -> Void = { _ in }
    /// ⌘⌫ on a multi-selection.
    var onMerge: (Set<Int>) -> Void = { _ in }
    /// Drag-reorder drop: (from, finalPositionAfterRemoval) — the store's
    /// `moveReel(from:to:)` semantics.
    var onMoveReel: (Int, Int) -> Void = { _, _ in }
    /// Marker dragged: (markerID, new REEL-LOCAL seconds) — matches the
    /// store's `moveMarker(_:to:)` domain; the host converts to edit units.
    var onMoveMarker: (UUID, Double) -> Void = { _, _ in }
    /// Single-reel selection hook for the inspector; nil when the selection
    /// is empty or a multi-reel range.
    var onSelectReel: (Int?) -> Void = { _ in }

    // Transport keys live in the NSView's keyDown. Optional
    // so the view is usable without a playback engine attached.
    var onPlayPause: (() -> Void)? = nil
    var onShuttleReverse: (() -> Void)? = nil
    var onPause: (() -> Void)? = nil
    var onShuttleForward: (() -> Void)? = nil
    /// M key — add a marker at the given composition time.
    var onAddMarker: ((Double) -> Void)? = nil

    /// Whether the composition's profile carries a marker track
    /// (`DCPProfile.allowsMarkers` — true only for SMPTE Bv2.1). When false
    /// the markers lane is not drawn, the M key is ignored, and the view's
    /// intrinsic height shrinks by the lane height: an InterOp or SMPTE 429
    /// package has no marker asset, so offering the edit would be a lie.
    var allowsMarkers: Bool = true
    /// Pool asset dropped on an essence lane: (assetID, reelIndex). A
    /// reelIndex equal to the reel count means "dropped past the last reel" —
    /// the host decides whether that appends a reel.
    var onDropAsset: (UUID, Int) -> Void = { _, _ in }
    /// Asset-kind lookup used to refuse a mis-aimed drag (a subtitle asset
    /// over the picture lane) at canDrop time, so a refused drag shows the
    /// no-drop cursor instead of a silent failure. Nil means accept
    /// everything and let the host validate.
    var assetKindForID: ((UUID) -> DCPAssetKind?)? = nil
    /// Reels-lane context menu: duplicate the given reel.
    var onDuplicateReel: (Int) -> Void = { _ in }
    /// Reels-lane context menu: remove the given reel.
    var onRemoveReel: (Int) -> Void = { _ in }
    /// Reels-lane context menu: append a new reel.
    var onAddReel: () -> Void = {}
    /// Lane-height drags change the timeline's wanted height; fired with the
    /// new `requiredHeight` so the host can resize the container. Optional —
    /// without it the view still updates its `intrinsicContentSize`.
    var onTimelineHeightChange: ((CGFloat) -> Void)? = nil
    /// What each reel's slots hold, under the Bin's names, one entry per reel
    /// (`DCPProject.essences(of:)`). The clips are labelled with the names;
    /// empty, or a count that does not match, labels them by id as before.
    var reelEssences: [DCPReelEssences] = []
    /// The pointer moved onto an essence that has a Bin row (its id), or off
    /// every one (nil). Fired on a change only, never per mouse move.
    var onHoverEssence: ((UUID?) -> Void)? = nil
    /// A click on an essence that has a Bin row, with the selection tool.
    /// The click still moves the playhead as it always did.
    var onSelectEssence: ((UUID) -> Void)? = nil
    /// "Inspect" in the context menu of an essence that has a Bin row: show
    /// what that file is, in the inspector, in one gesture.
    var onInspectEssence: ((UUID) -> Void)? = nil

    @StateObject private var control = ReelTimelineControlState()
    /// True while the canvas holds the keyboard, so the whole pane — control
    /// bar included — can show it owns space/J/K/L and the tool keys.
    @State private var hasKeyboard = false

    var body: some View {
        VStack(spacing: 0) {
            controlBar
            Divider()
            ReelTimelineCanvasRepresentable(
                composition: composition,
                markerSets: markerSets,
                cuesForTimeline: cuesForTimeline,
                cueTextsForTimeline: cueTextsForTimeline,
                waveformPeaks: waveformPeaks,
                encryptedPicturePaths: encryptedPicturePaths,
                soundAnalysis: soundAnalysis,
                selection: $selection,
                visibleStart: $visibleStart,
                visibleDuration: $visibleDuration,
                timeProvider: timeProvider,
                directionProvider: directionProvider,
                onSeek: onSeek,
                onCut: onCut,
                onTrimStart: onTrimStart,
                onTrimEnd: onTrimEnd,
                onDeleteReels: onDeleteReels,
                onSlipSound: onSlipSound,
                onMerge: onMerge,
                onMoveReel: onMoveReel,
                onMoveMarker: onMoveMarker,
                onSelectReel: onSelectReel,
                onPlayPause: onPlayPause,
                onShuttleReverse: onShuttleReverse,
                onPause: onPause,
                onShuttleForward: onShuttleForward,
                onAddMarker: onAddMarker,
                allowsMarkers: allowsMarkers,
                onDropAsset: onDropAsset,
                assetKindForID: assetKindForID,
                onDuplicateReel: onDuplicateReel,
                onRemoveReel: onRemoveReel,
                onAddReel: onAddReel,
                onTimelineHeightChange: onTimelineHeightChange,
                reelEssences: reelEssences,
                onHoverEssence: onHoverEssence,
                onSelectEssence: onSelectEssence,
                onInspectEssence: onInspectEssence,
                onActiveChange: { hasKeyboard = $0 },
                control: control)
            .onChange(of: control.tool) { newTool in
                control.nsView?.setTool(newTool)
            }
        }
        .activeRegionRing(hasKeyboard, cornerRadius: 4)
    }

    // MARK: Control bar (tool + zoom — above the canvas, never inside it)

    private var controlBar: some View {
        HStack(spacing: 8) {
            // Icons, not words (user feedback): a mouse cursor for Select,
            // scissors for Razor — the Composition pane's Split, which is the
            // same edit (#15). Tooltips name the tool and its key.
            // Console keys, not a system segmented control — see
            // `ConsoleKeyStyle` for what that control did to a file dialog.
            ConsoleKeyGroup {
                Button { control.tool = .selection } label: {
                    Image(systemName: "cursorarrow")
                }
                .buttonStyle(ConsoleKeyStyle(isOn: control.tool == .selection, width: 30, height: 22,
                                             isChoice: true))
                .help("Selection tool (V)")
                .accessibilityLabel(Text("Selection tool (V)"))
                .accessibilityAddTraits(control.tool == .selection ? .isSelected : [])
                Button { control.tool = .razor } label: {
                    Image(systemName: CutSymbol.name)
                }
                .buttonStyle(ConsoleKeyStyle(isOn: control.tool == .razor, width: 30, height: 22,
                                             isChoice: true))
                .help("Razor tool (C) — hold ⌥ for a temporary razor")
                .accessibilityLabel(Text("Razor tool (C) — hold ⌥ for a temporary razor"))
                .accessibilityAddTraits(control.tool == .razor ? .isSelected : [])
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text("Timeline tool"))

            Spacer()

            // The sound lane's vertical gain, as AlphaSUB's timeline has it.
            HStack(spacing: 4) {
                Text("WAVE")
                    .font(.system(size: 9, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(.secondary)
                ConsoleKeyGroup {
                    ForEach(ReelTimelineControlState.waveGains, id: \.self) { gain in
                        Button { control.waveGain = gain } label: {
                            Text(verbatim: "\(gain)×")
                        }
                        .buttonStyle(ConsoleKeyStyle(isOn: control.waveGain == gain, width: 24, height: 18,
                                                     fontSize: 10, isChoice: true))
                        .accessibilityAddTraits(control.waveGain == gain ? .isSelected : [])
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(Text("Waveform gain"))
                // Nothing to scale until the analysis has delivered.
                .disabled(waveformPeaks == nil)
            }
            .help("Waveform gain — the scale stays linear; a peak past full scale is held at the edge")

            Button { control.nsView?.applyZoomOut() } label: {
                Image(systemName: "minus.magnifyingglass")
            }
            .controlSize(.small)
            .help("Zoom out")
            .disabled(!control.zoomEnabled)

            Slider(value: Binding(
                get: { control.zoomSliderValue },
                set: { v in
                    control.zoomSliderValue = v
                    control.nsView?.applyZoomSlider(v)
                }), in: 0...1)
                .frame(width: 90)
                .controlSize(.small)
                .help("Zoom")
                .disabled(!control.zoomEnabled)

            Button { control.nsView?.applyZoomIn() } label: {
                Image(systemName: "plus.magnifyingglass")
            }
            .controlSize(.small)
            .help("Zoom in")
            .disabled(!control.zoomEnabled)

            Button("Fit") { control.nsView?.applyFit() }
                .controlSize(.small)
                .help("Fit the whole composition")
                .disabled(!control.fitEnabled)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }
}

// MARK: - Canvas representable (the timeline NSView itself)

private struct ReelTimelineCanvasRepresentable: NSViewRepresentable {
    let composition: DCPComposition
    let markerSets: [Int: [DCPMarker]]
    var cuesForTimeline: [(start: Double, end: Double)]
    var cueTextsForTimeline: [String]
    var waveformPeaks: MultiChannelPeaks?
    var encryptedPicturePaths: Set<String>
    var soundAnalysis: TimelineSoundAnalysis
    @Binding var selection: Set<Int>
    @Binding var visibleStart: Double
    @Binding var visibleDuration: Double
    let timeProvider: () -> Double
    let directionProvider: () -> Float

    var onSeek: (Double) -> Void
    var onCut: (Double) -> Void
    var onTrimStart: (Double) -> Void
    var onTrimEnd: (Double) -> Void
    var onDeleteReels: ([Int]) -> Void
    var onSlipSound: (SoundSlipRequest) -> Void
    var onMerge: (Set<Int>) -> Void
    var onMoveReel: (Int, Int) -> Void
    var onMoveMarker: (UUID, Double) -> Void
    var onSelectReel: (Int?) -> Void
    var onPlayPause: (() -> Void)?
    var onShuttleReverse: (() -> Void)?
    var onPause: (() -> Void)?
    var onShuttleForward: (() -> Void)?
    var onAddMarker: ((Double) -> Void)?
    var allowsMarkers: Bool
    var onDropAsset: (UUID, Int) -> Void
    var assetKindForID: ((UUID) -> DCPAssetKind?)?
    var onDuplicateReel: (Int) -> Void
    var onRemoveReel: (Int) -> Void
    var onAddReel: () -> Void
    var onTimelineHeightChange: ((CGFloat) -> Void)?
    var reelEssences: [DCPReelEssences]
    var onHoverEssence: ((UUID?) -> Void)?
    var onSelectEssence: ((UUID) -> Void)?
    var onInspectEssence: ((UUID) -> Void)?
    /// True while the timeline holds the keyboard — drives the active-region ring.
    var onActiveChange: ((Bool) -> Void)? = nil

    let control: ReelTimelineControlState

    @Environment(\.accessibilityDifferentiateWithoutColor)
    private var differentiateWithoutColor

    func makeNSView(context: Context) -> ReelTimelineNSView {
        let v = ReelTimelineNSView()
        v.wantsLayer = true
        v.controlState = control
        control.nsView = v
        v.onToolChange = { [weak control] newTool in
            control?.tool = newTool
        }
        // Captured by value: the closure outlives this call, and the
        // representable is a struct rebuilt on every redraw.
        if let report = onActiveChange {
            v.onActiveRegionChange = { active in
                DispatchQueue.main.async { report(active) }
            }
        }
        return v
    }

    func updateNSView(_ nsView: ReelTimelineNSView, context: Context) {
        nsView.composition = composition
        nsView.markerSets = markerSets
        nsView.cuesForTimeline = cuesForTimeline
        nsView.cueTextsForTimeline = cueTextsForTimeline
        nsView.waveformPeaks = waveformPeaks
        nsView.encryptedPicturePaths = encryptedPicturePaths
        nsView.soundAnalysis = soundAnalysis
        nsView.waveformGain = Float(control.waveGain)
        nsView.selection = selection
        nsView.takeHostWindow(start: visibleStart, duration: visibleDuration)
        nsView.timeProvider = timeProvider
        nsView.directionProvider = directionProvider
        nsView.differentiateWithoutColor = differentiateWithoutColor
        nsView.onSeek = onSeek
        nsView.onCut = onCut
        nsView.onTrimStart = onTrimStart
        nsView.onTrimEnd = onTrimEnd
        nsView.onDeleteReels = onDeleteReels
        nsView.onSlipSound = onSlipSound
        nsView.onMerge = onMerge
        nsView.onMoveReel = onMoveReel
        nsView.onMoveMarker = onMoveMarker
        nsView.onSelectReel = onSelectReel
        nsView.onPlayPause = onPlayPause
        nsView.onShuttleReverse = onShuttleReverse
        nsView.onPause = onPause
        nsView.onShuttleForward = onShuttleForward
        nsView.onAddMarker = onAddMarker
        nsView.allowsMarkers = allowsMarkers
        nsView.onDropAsset = onDropAsset
        nsView.assetKindForID = assetKindForID
        nsView.onDuplicateReel = onDuplicateReel
        nsView.onRemoveReel = onRemoveReel
        nsView.onAddReel = onAddReel
        nsView.onTimelineHeightChange = onTimelineHeightChange
        nsView.reelEssences = reelEssences
        nsView.onHoverEssence = onHoverEssence
        nsView.onSelectEssence = onSelectEssence
        nsView.onInspectEssence = onInspectEssence
        nsView.onZoomPan = { start, duration in
            $visibleStart.wrappedValue = start
            $visibleDuration.wrappedValue = duration
        }
        nsView.onSelectionChange = { newSelection in
            $selection.wrappedValue = newSelection
        }
        // Repaints only when something drawn actually changed: a SwiftUI
        // update that hands over the same inputs costs a few hashes, not a
        // redraw. The playhead is the timer's business.
        nsView.inputsDidChange()
    }
}

// MARK: - NSView

@MainActor
/// A request to slide the sound under the picture, as the timeline makes it.
/// Frames are positive for later, negative for earlier.
enum SoundSlipRequest: Equatable {
    /// These reels, or every reel of the composition when nil.
    case reels([Int]?, frames: Int)
    /// From this composition time to the end.
    case from(seconds: Double, frames: Int)
    /// Ask the operator how many frames, for these reels (nil: every reel).
    case ask(reels: [Int]?)
}

final class ReelTimelineNSView: NSView {

    // Inputs pushed from SwiftUI
    var composition: DCPComposition?
    var markerSets: [Int: [DCPMarker]] = [:]
    /// Flattened cue spans (composition seconds) for the subtitle lane.
    var cuesForTimeline: [(start: Double, end: Double)] = []
    /// The cues' text, parallel to `cuesForTimeline` (may be empty).
    var cueTextsForTimeline: [String] = []
    var selection: Set<Int> = []
    var visibleStart: Double = 0
    var visibleDuration: Double = 0    // 0 = fit all
    var timeProvider: (() -> Double)?
    var directionProvider: (() -> Float)?
    var differentiateWithoutColor = false

    var onSeek: ((Double) -> Void)?
    var onCut: ((Double) -> Void)?
    var onTrimStart: ((Double) -> Void)?
    var onTrimEnd: ((Double) -> Void)?
    var onDeleteReels: (([Int]) -> Void)?
    var onSlipSound: ((SoundSlipRequest) -> Void)?
    var onMerge: ((Set<Int>) -> Void)?
    var onMoveReel: ((Int, Int) -> Void)?
    var onMoveMarker: ((UUID, Double) -> Void)?
    var onSelectReel: ((Int?) -> Void)?
    var onPlayPause: (() -> Void)?
    var onShuttleReverse: (() -> Void)?
    var onPause: (() -> Void)?
    var onShuttleForward: (() -> Void)?
    var onAddMarker: ((Double) -> Void)?
    /// Profile gate for the markers lane (`DCPProfile.allowsMarkers`).
    var allowsMarkers: Bool = true {
        didSet {
            if allowsMarkers != oldValue { invalidateIntrinsicContentSize() }
        }
    }
    var onDropAsset: ((UUID, Int) -> Void)?
    var assetKindForID: ((UUID) -> DCPAssetKind?)?
    var onDuplicateReel: ((Int) -> Void)?
    var onRemoveReel: ((Int) -> Void)?
    var onAddReel: (() -> Void)?
    /// Zoom/pan writes back to the host's visibleStart/visibleDuration bindings.
    var onZoomPan: ((Double, Double) -> Void)?
    /// Selection writes back to the host's selection binding.
    var onSelectionChange: ((Set<Int>) -> Void)?
    /// Lane-height drags report the new wanted height so the host can resize.
    var onTimelineHeightChange: ((CGFloat) -> Void)?
    /// Each reel's essences under the Bin's names (see `ReelTimelineView`).
    /// Set on every SwiftUI update; compared here, once, so the follow —
    /// which recomputes the signatures every frame — hashes a counter and not
    /// every name.
    var reelEssences: [DCPReelEssences] = [] {
        didSet { if reelEssences != oldValue { essencesRevision &+= 1 } }
    }
    private var essencesRevision = 0
    var onHoverEssence: ((UUID?) -> Void)?
    var onSelectEssence: ((UUID) -> Void)?
    var onInspectEssence: ((UUID) -> Void)?
    /// The Bin row last reported under the pointer, so a report is made on a
    /// change and not on every mouse move.
    private var reportedHoverEssence: UUID?
    /// Clip names fitted to their clips (`TimelineLabelFitter`).
    private lazy var labelFitter = TimelineLabelFitter(font: style.clipLabelFont)

    private var currentTime: Double = 0
    /// Paced by the display (see `startTimer`).
    private var frameLink: CADisplayLink?
    /// Set by any user pan/zoom so playhead-follow never fights the user
    /// (copied from AlphaSUB, learned the hard way there).
    var suppressAutoScrollUntil: CFAbsoluteTime = 0

    // MARK: Layout (per-lane adjustable heights)

    private enum Lane: CaseIterable, Hashable {
        case ruler, reels, picture, sound, subtitle, markers
        /// Default height; the ruler's is fixed, the others are the reset
        /// target for a per-lane UserDefaults override.
        var defaultHeight: CGFloat {
            switch self {
            case .ruler: return 22
            case .reels: return 44
            case .picture, .sound, .subtitle: return 26
            case .markers: return 30
            }
        }
        var minHeight: CGFloat {
            switch self {
            case .ruler: return 22
            case .reels: return 30
            case .picture, .sound, .subtitle: return 18
            case .markers: return 20
            }
        }
        var maxHeight: CGFloat {
            switch self {
            case .ruler: return 22
            case .reels: return 160
            case .picture, .sound, .subtitle: return 160
            case .markers: return 120
            }
        }
        /// UserDefaults key suffix under "alphadcp.timeline.laneHeight.".
        var persistenceName: String {
            switch self {
            case .ruler: return "ruler"
            case .reels: return "reels"
            case .picture: return "picture"
            case .sound: return "sound"
            case .subtitle: return "subtitle"
            case .markers: return "markers"
            }
        }
    }
    /// The lanes actually laid out. The markers lane exists only when the
    /// profile allows markers, so layout, drawing and hit-testing never see
    /// a lane the package cannot write.
    private var activeLanes: [Lane] {
        allowsMarkers ? Lane.allCases : Lane.allCases.filter { $0 != .markers }
    }

    // MARK: Per-lane heights
    //
    // Every lane except the ruler is resizable: drag the separator BELOW the
    // lane (the NLE convention — the boundary under a track resizes that
    // track), double-click it to reset. Overrides persist in UserDefaults
    // under "alphadcp.timeline.laneHeight.<lane>".

    // MARK: Sound lane expansion (1.1.0)
    //
    // Collapsed, SOUND is one bar per reel saying "there is sound here".
    // Expanded, it becomes one row per channel with that channel's waveform —
    // which is the only way to see that the centre carries the dialogue, that
    // the LFE is nearly empty, or that a surround was never filled.

    /// Peaks for the whole composition, or nil while they are still being
    /// analysed. Set by the host.
    var waveformPeaks: MultiChannelPeaks? {
        didSet {
            guard waveformPeaks != oldValue else { return }
            waveformReader = waveformPeaks.flatMap { $0.isEmpty ? nil : WaveformColumnReader($0) }
            laneHeightsDidChange()
        }
    }
    /// Reads the waveform's columns; kept as long as the peaks are, so what
    /// can be worked out once per analysis is.
    private var waveformReader: WaveformColumnReader?
    /// Encrypted picture files (see `ReelTimelineView.encryptedPicturePaths`).
    var encryptedPicturePaths: Set<String> = []
    /// The analysis's progress or failure (see `TimelineSoundAnalysis`).
    var soundAnalysis = TimelineSoundAnalysis() {
        didSet {
            // The channel count lays out the expanded lane before the peaks
            // arrive.
            if soundAnalysis.channelCount != oldValue.channelCount { laneHeightsDidChange() }
        }
    }

    /// Channels the sound lane can open into: the peaks' own, or the
    /// analysis's while the peaks are still coming.
    private var soundChannelCount: Int? {
        if let peaks = waveformPeaks { return peaks.channelCount }
        return soundAnalysis.channelCount
    }

    /// Whether the SOUND header is a disclosure.
    private var soundCanExpand: Bool { waveformPeaks != nil || soundAnalysis.channelCount != nil }
    private static let soundExpandedKey = "alphadcp.timeline.soundExpanded"
    private static let soundRowHeightKey = "alphadcp.timeline.soundChannelRowHeight"
    private static let defaultSoundRowHeight: CGFloat = 18

    /// Backed by the preference rather than by view state, so the View menu and
    /// the lane header are two ways of writing ONE thing. Held as view state it
    /// was reachable only by hitting a 7-point chevron, and a menu item bound
    /// to a separate @AppStorage would have been a second source of truth that
    /// could disagree with it.
    var soundExpanded: Bool {
        get { UserDefaults.standard.bool(forKey: Self.soundExpandedKey) }
        set {
            guard newValue != soundExpanded else { return }
            UserDefaults.standard.set(newValue, forKey: Self.soundExpandedKey)
            laneHeightsDidChange()
        }
    }

    /// Redraw when the preference is changed from anywhere else — the View
    /// menu, or another window onto the same project.
    private func observeExpansionPreference() {
        preferenceObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let wanted = self.soundExpanded
            guard wanted != self.lastDrawnSoundExpanded else { return }
            self.lastDrawnSoundExpanded = wanted
            self.laneHeightsDidChange()
        }
        lastDrawnSoundExpanded = soundExpanded
    }
    private var preferenceObserver: NSObjectProtocol?
    private var lastDrawnSoundExpanded = false

    /// Height of ONE channel row while expanded. Dragging the sound lane's
    /// boundary sets this rather than the lane height, so the lane keeps
    /// showing every channel instead of cropping the surrounds off the bottom.
    var soundChannelRowHeight: CGFloat = {
        let stored = UserDefaults.standard.double(forKey: ReelTimelineNSView.soundRowHeightKey)
        return stored > 0 ? CGFloat(stored) : ReelTimelineNSView.defaultSoundRowHeight
    }()

    /// Channels the expanded lane draws, or nil when it cannot expand.
    var expandedSoundChannelCount: Int? {
        guard soundExpanded, let channels = soundChannelCount, channels > 0 else { return nil }
        return channels
    }

    /// Per-lane height overrides (ruler excluded); absent = default height.
    private var laneHeights: [Lane: CGFloat] = [:]
    private static let laneHeightKeyPrefix = "alphadcp.timeline.laneHeight."
    /// Hit-zone half-width around a lane boundary in the header strip.
    private static let boundaryHitSlack: CGFloat = 3

    private func heightForLane(_ lane: Lane) -> CGFloat {
        if lane == .sound, let channels = expandedSoundChannelCount {
            // Derived, not stored: the lane is exactly as tall as the package
            // is wide. A 16-channel Bv2.1 package and a stereo one cannot share
            // a height and both show every channel.
            return CGFloat(channels) * soundChannelRowHeight + 4
        }
        return lane == .ruler ? lane.defaultHeight : (laneHeights[lane] ?? lane.defaultHeight)
    }

    private func clampLaneHeight(_ lane: Lane, _ height: CGFloat) -> CGFloat {
        min(lane.maxHeight, max(lane.minHeight, height))
    }

    private func loadLaneHeights() {
        for lane in Lane.allCases where lane != .ruler {
            let stored = UserDefaults.standard.double(
                forKey: Self.laneHeightKeyPrefix + lane.persistenceName)
            if stored > 0 { laneHeights[lane] = clampLaneHeight(lane, CGFloat(stored)) }
        }
    }

    private func persistLaneHeight(_ lane: Lane) {
        UserDefaults.standard.set(Double(heightForLane(lane)),
                                  forKey: Self.laneHeightKeyPrefix + lane.persistenceName)
    }

    private func setLaneHeight(_ lane: Lane, _ height: CGFloat) {
        if lane == .sound, let channels = expandedSoundChannelCount {
            let row = min(60, max(6, (height - 4) / CGFloat(channels)))
            guard row != soundChannelRowHeight else { return }
            soundChannelRowHeight = row
            UserDefaults.standard.set(Double(row), forKey: Self.soundRowHeightKey)
            laneHeightsDidChange()
            return
        }
        let clamped = clampLaneHeight(lane, height)
        guard clamped != heightForLane(lane) else { return }
        laneHeights[lane] = clamped
        laneHeightsDidChange()
    }

    private func resetLaneHeight(_ lane: Lane) {
        if lane == .sound, expandedSoundChannelCount != nil {
            soundChannelRowHeight = Self.defaultSoundRowHeight
            UserDefaults.standard.removeObject(forKey: Self.soundRowHeightKey)
            laneHeightsDidChange()
            return
        }
        laneHeights[lane] = nil
        UserDefaults.standard.removeObject(
            forKey: Self.laneHeightKeyPrefix + lane.persistenceName)
        laneHeightsDidChange()
    }

    private func laneHeightsDidChange() {
        // The caches key on the lane layout themselves; the signatures are
        // refreshed because the waveform or the expansion may have changed.
        refreshSignatures()
        invalidateIntrinsicContentSize()
        onTimelineHeightChange?(requiredHeight)
        needsDisplay = true
    }

    /// The resizable lane whose BOTTOM boundary is under the point: dragging
    /// the separator below a lane resizes THAT lane. The hit zone is unambigu-
    /// ous at shared boundaries (a boundary belongs to the lane above it), and
    /// the bottom-most lane's boundary at y == 0 stays grabbable thanks to
    /// the slack.
    private func hitTestLaneBoundary(_ pt: NSPoint) -> Lane? {
        for lane in activeLanes where lane != .ruler {
            let rect = laneRect(lane)
            if !rect.isNull, abs(pt.y - rect.minY) <= Self.boundaryHitSlack { return lane }
        }
        return nil
    }

    /// Total height of the active lanes — the view's wanted height. The host
    /// can read this to size the timeline; `intrinsicContentSize` exposes the
    /// same value to SwiftUI's sizing pass.
    var requiredHeight: CGFloat { activeLanes.reduce(0) { $0 + heightForLane($1) } }
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: requiredHeight)
    }
    /// Fixed lane-header strip at the left; lanes scroll under it as one unit.
    private static let headerWidth: CGFloat = 90
    private static let markerHitWidth: CGFloat = 9

    // MARK: Drag state

    private enum DragTarget: Equatable {
        case playhead
        case marker(UUID, reelIndex: Int)
        case reel(Int)
        case panTimeline
        case laneBoundary(Lane, startHeight: CGFloat, startY: CGFloat)
        /// ⌘-drag in the SOUND lane: the sound of these reels slides under
        /// the picture.
        case soundSlip(reels: [Int], startX: CGFloat)
    }
    private var dragging: DragTarget?
    /// A sound slip in flight: the frames it would move by now, held inside
    /// what the sound files allow, and the frames the pointer asks for.
    private var soundSlipFrames = 0
    private var soundSlipWanted = 0
    // Reel-reorder drag
    private var reelDragMouseDownX: CGFloat = 0
    private var reelDragDidMove = false
    private var reelDragCursorTime: Double = 0
    private var reelInsertionIndex: Int?
    // Middle-mouse pan anchor
    private var panStartVisibleStart: Double = 0
    private var panStartMouseX: CGFloat = 0
    /// Transient snap-tick highlight during marker drags and playhead scrubs.
    private var transientSnapTime: Double?

    // MARK: Hover / drop state

    /// Reel segment under the cursor on the reels lane (hover highlight,
    /// cursor shape, tooltip). Nil when the cursor is anywhere else.
    private var hoveredReel: Int?
    /// A live pool-asset drop target: the lane and reel under the drag, plus
    /// the dragged asset's id when the pasteboard gave it up synchronously.
    /// Set only for drops we will accept — a refused drop never highlights.
    private struct DropTarget: Equatable {
        let lane: Lane
        let reelIndex: Int
        let assetID: UUID?
    }
    private var dropTarget: DropTarget?

    // MARK: Razor tool (replaces the ruler scissors — the cut is a mode, not
    // a button parked on the playhead)

    enum TimelineTool {
        case selection, razor
    }
    private var tool: TimelineTool = .selection
    /// Hold-to-use modifier: while ⌥ (Option) is held the timeline acts as
    /// razor without switching mode. Chosen over ⌘/⇧ — ⌘ is taken by ⌘B,
    /// ⌘-wheel pan and multi-select, ⇧ by range selection; ⌥ is the free,
    /// macOS-conventional "alternate tool" modifier.
    private var optionRazorHeld: Bool { NSEvent.modifierFlags.contains(.option) }
    /// True while a click would cut: razor mode on, or ⌥ held.
    var razorActive: Bool { tool == .razor || optionRazorHeld }
    /// Pointer x of the razor cut guide; nil when the razor isn't armed or
    /// the pointer is outside the lanes.
    private var razorGuideX: CGFloat?

    /// The tool picker in the control bar drives the canvas through this;
    /// internal because the bar is another type in the same file.
    func setTool(_ newTool: TimelineTool) {
        guard newTool != tool else { return }
        tool = newTool
        onToolChange?(newTool)
        // A cursor left changed after the mode flips is the classic "stuck
        // cursor" bug — refresh from the real pointer position immediately.
        refreshPointerFeedback()
    }

    /// Re-evaluate cursor + cut guide from the window's mouse location. Used
    /// on mode changes and flagsChanged, where no mouse event is in flight.
    private func refreshPointerFeedback() {
        guard let win = window else { return }
        let pt = convert(win.mouseLocationOutsideOfEventStream, from: nil)
        guard bounds.contains(pt) else {
            if razorGuideX != nil { razorGuideX = nil; needsDisplay = true }
            return
        }
        updateHover(at: pt)
        updateRazorGuide(at: pt)
    }

    private func updateRazorGuide(at pt: NSPoint) {
        let armed = razorActive && pt.x >= Self.headerWidth
            && totalDuration > 1e-6 && dragging == nil
        let newX: CGFloat? = armed ? pt.x : nil
        if newX != razorGuideX {
            razorGuideX = newX
            needsDisplay = true
        }
    }

    /// The razor blade glyph of the razor cursor. macOS has no razor
    /// NSCursor, so we draw a 16×16 blade. The control bar's Razor key shows
    /// `CutSymbol` instead, the symbol of the Composition pane's Split (#15).
    /// - Parameter template: true for a black silhouette with `isTemplate`
    ///   set; false for the cursor (white blade with a dark outline, visible
    ///   on any content).
    static func drawRazorBladeImage(template: Bool) -> NSImage {
        let size = NSSize(width: 16, height: 16)
        let img = NSImage(size: size)
        img.lockFocus()
        // Draw in top-left-origin coordinates so the cursor hotSpot matches.
        let flip = NSAffineTransform()
        flip.translateX(by: 0, yBy: size.height)
        flip.scaleX(by: 1, yBy: -1)
        flip.concat()
        let blade = NSBezierPath()
        blade.move(to: NSPoint(x: 2.0, y: 14.0))   // cutting tip = hot spot
        blade.line(to: NSPoint(x: 10.5, y: 5.5))
        blade.line(to: NSPoint(x: 14.0, y: 9.0))
        blade.line(to: NSPoint(x: 5.5, y: 0.5))
        blade.close()
        // The slot real razor blades carry, so the glyph reads as a blade.
        let slot = NSBezierPath()
        slot.move(to: NSPoint(x: 5.0, y: 10.0))
        slot.line(to: NSPoint(x: 8.0, y: 7.0))
        slot.lineWidth = 1
        if template {
            // Silhouette only: fill, then punch the slot out of the alpha.
            NSColor.black.setFill()
            blade.fill()
            if let ctx = NSGraphicsContext.current?.cgContext {
                ctx.setBlendMode(.clear)
                ctx.addPath(slot.cgPath)
                ctx.strokePath()
            }
            img.isTemplate = true
        } else {
            NSColor.white.setFill()
            blade.fill()
            NSColor.black.withAlphaComponent(0.85).setStroke()
            blade.lineWidth = 1
            blade.stroke()
            slot.stroke()
        }
        img.unlockFocus()
        return img
    }

    /// macOS has no razor NSCursor — use the blade, hot spot on the cutting
    /// tip (the exact cut point).
    private static let razorCursor: NSCursor =
        NSCursor(image: drawRazorBladeImage(template: false),
                 hotSpot: NSPoint(x: 2.0, y: 14.0))

    // MARK: Control-bar bridge (tool + zoom)
    //
    // The controls themselves live in the SwiftUI bar above the canvas
    // (ReelTimelineView.controlBar) — never drawn inside this view. This
    // section is the bridge: the bar's commands in, the canvas's state out.

    /// The bar publishes through this object; set by the representable.
    weak var controlState: ReelTimelineControlState?
    /// Tool changes (C/V keys, Escape) are reported so the bar's picker
    /// follows.
    var onToolChange: ((TimelineTool) -> Void)?
    /// Tightest zoom the bar's slider/buttons reach, in seconds. Matches the
    /// clamp already inside `zoomCentred`.
    private static let minVisibleDuration: Double = 1.0

    func applyZoomOut() {
        guard totalDuration > 1e-6 else { return }
        suppressAutoScrollUntil = CFAbsoluteTimeGetCurrent() + 0.5
        zoomCentred(factor: 1.5)
    }

    func applyZoomIn() {
        guard totalDuration > 1e-6 else { return }
        suppressAutoScrollUntil = CFAbsoluteTimeGetCurrent() + 0.5
        zoomCentred(factor: 1.0 / 1.5)
    }

    /// Fit-all is one click: 0/0 is the fit-all binding convention, and not
    /// suppressing auto-scroll re-enables playhead follow.
    func applyFit() {
        guard totalDuration > 1e-6 else { return }
        onZoomPan?(0, 0)
    }

    /// Logarithmic slider: 0 = tightest zoom, 1 = fit-all (written as 0/0).
    func applyZoomSlider(_ value: Double) {
        let total = totalDuration
        let minDur = Self.minVisibleDuration
        guard total > minDur else { return }
        let v = min(1, max(0, value))
        suppressAutoScrollUntil = CFAbsoluteTimeGetCurrent() + 0.5
        if v >= 0.999 {
            onZoomPan?(0, 0)
            return
        }
        let newDur = min(total, minDur * pow(total / minDur, v))
        let newStart = max(0, min(total - newDur, playheadTime - newDur / 2))
        onZoomPan?(newStart, newDur)
    }

    /// Reflect zoom changes (wheel, magnify, bar, host) into the bar's
    /// control state. Called from draw; every write is guarded by an equality
    /// check so a 60 Hz playhead-only frame publishes nothing. Skipped while
    /// a mouse button is down so a slider drag never fights the user.
    private func syncZoomControls() {
        guard let control = controlState else { return }
        let total = totalDuration
        let minDur = Self.minVisibleDuration
        let enabled = total > minDur * 1.001
        if control.zoomEnabled != enabled { control.zoomEnabled = enabled }
        let fitEnabled = total > 1e-6 && effVisibleDuration < total * 0.999
        if control.fitEnabled != fitEnabled { control.fitEnabled = fitEnabled }
        guard enabled, NSEvent.pressedMouseButtons & 0x1 == 0 else { return }
        let ratio = max(1e-9, effVisibleDuration / minDur)
        let v = min(1, max(0, log(ratio) / log(total / minDur)))
        if abs(control.zoomSliderValue - v) > 0.001 { control.zoomSliderValue = v }
    }

    // MARK: Init

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        // Pool assets dragged out of the Bin (PoolAssetDrag in BinView.swift).
        // SwiftUI's .onDrop cannot be used here: the lanes are one NSView,
        // and a drop must resolve lane + reel from the drag location.
        // Plain text as well as the private type: a subtitle SOURCE is dragged
        // by the same gesture as a pool asset, and registering only the
        // private type meant the timeline never even saw a subtitle drag.
        registerForDraggedTypes([
            NSPasteboard.PasteboardType(PoolAssetDrag.identifier),
            .string])
        loadLaneHeights()
        observeExpansionPreference()
    }

    // MARK: Tracking area (hover feedback, cursor, tooltip)

    private var hoverTrackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area = hoverTrackingArea { removeTrackingArea(area) }
        let area = NSTrackingArea(
            rect: .zero,   // .inVisibleRect makes AppKit track the visible rect
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    /// The sound lane's vertical gain (×1 to ×8), from the control bar.
    var waveformGain: Float = 2

    // MARK: Time model

    private var editRate: Double {
        guard let c = composition, c.editRate > 0 else { return 24 }
        return c.editRate
    }

    var totalDuration: Double {
        guard let c = composition else { return 0 }
        let units = c.reels.reduce(0) { $0 + $1.durationEditUnits }
        return Double(units) / editRate
    }

    /// Effective viewport: a zero visibleDuration binding means fit-all.
    private var effVisibleDuration: Double {
        if visibleDuration > 1e-6 { return min(visibleDuration, max(totalDuration, 1e-6)) }
        return max(totalDuration, 1e-6)
    }
    private var effVisibleStart: Double {
        guard visibleDuration > 1e-6 else { return 0 }
        return max(0, min(visibleStart, max(0, totalDuration - effVisibleDuration)))
    }

    private var playheadTime: Double { timeProvider?() ?? currentTime }

    /// (start, end) of every reel in composition seconds.
    private func reelRanges() -> [(start: Double, end: Double)] {
        guard let c = composition else { return [] }
        let offsets = c.reelOffsets
        return c.reels.enumerated().map { i, reel in
            let s = Double(offsets[i]) / editRate
            return (s, s + Double(reel.durationEditUnits) / editRate)
        }
    }

    private struct MarkerItem {
        let id: UUID
        let label: String
        let time: Double       // composition seconds
        let reelIndex: Int
    }

    private func markerItems() -> [MarkerItem] {
        guard let c = composition else { return [] }
        let offsets = c.reelOffsets
        var items: [MarkerItem] = []
        for (reelIndex, markers) in markerSets.sorted(by: { $0.key < $1.key }) {
            guard offsets.indices.contains(reelIndex) else { continue }
            for m in markers {
                items.append(MarkerItem(
                    id: m.id, label: m.label.rawValue,
                    time: Double(offsets[reelIndex] + m.offsetEditUnits) / editRate,
                    reelIndex: reelIndex))
            }
        }
        return items
    }

    // MARK: Viewport map (x = (t − visibleStart) × (width / visibleDuration))

    private var timelineWidth: CGFloat { max(1, bounds.width - Self.headerWidth) }
    private var pixelsPerSecond: Double { Double(timelineWidth) / effVisibleDuration }

    private func xForTime(_ t: Double) -> CGFloat {
        Self.headerWidth + CGFloat(t - effVisibleStart) / CGFloat(effVisibleDuration) * timelineWidth
    }
    private func timeForX(_ x: CGFloat) -> Double {
        effVisibleStart + Double((x - Self.headerWidth) / timelineWidth) * effVisibleDuration
    }

    /// Lane rect in view coordinates (y-up; visual top is bounds.maxY).
    /// A lane the profile hides (markers, when `allowsMarkers` is false)
    /// returns `.null` — `CGRect.null.contains` is false, so every existing
    /// hit test against a hidden lane simply never matches.
    private func laneRect(_ lane: Lane) -> CGRect {
        var top = bounds.height
        for l in activeLanes {
            let h = heightForLane(l)
            if l == lane {
                return CGRect(x: 0, y: top - h, width: bounds.width, height: h)
            }
            top -= h
        }
        return .null
    }

    // MARK: Snapping
    //
    // Candidates are every reel boundary plus/minus one frame — the only
    // magnetic things in a DCP are reel edges. The threshold is ±6 px
    // converted to time at the current zoom.

    private func snapCandidates() -> [Double] {
        let frame = 1.0 / editRate
        let total = totalDuration
        var out: [Double] = []
        for r in reelRanges() {
            for b in [r.start, r.end] {
                out.append(b)
                if b - frame >= 0 { out.append(b - frame) }
                if b + frame <= total { out.append(b + frame) }
            }
        }
        return out
    }

    private func snappedTime(_ t: Double) -> (time: Double, didSnap: Bool) {
        let threshold = 6.0 / max(1e-6, pixelsPerSecond)
        if let target = reelTimelineSnapTarget(t, candidates: snapCandidates(), threshold: threshold) {
            return (target, true)
        }
        return (t, false)
    }

    // MARK: Content signatures
    //
    // What each cached layer draws, hashed. Geometry is not in them — the
    // window, the bounds, the pixel density, the colour space and the lane
    // layout are compared directly when drawing — so a scroll or a resize
    // never hashes four hundred cues.

    private struct Signatures: Equatable {
        var strip = Int.min
        var sticky = Int.min
        var header = Int.min
    }
    private var signatures = Signatures()
    /// Repaints `inputsDidChange` has asked for (the tests count them).
    private(set) var repaintRequests = 0
    /// The window the last `inputsDidChange` saw.
    private var lastInputWindow: (start: Double, duration: Double) = (.nan, .nan)

    /// The window the host last set, or was last told of. While the picture
    /// plays, the follow moves the view's own window every frame and tells
    /// the host only now and then: re-rendering the host — the whole main
    /// window — sixty times a second saturated the main thread and the
    /// timeline scrolled in jerks (2026-11-18). A host value equal to this
    /// one is the host repeating itself, not a change: the follow has moved
    /// on since, and taking it would pull the window back.
    private var lastHostWindow: (start: Double, duration: Double)?
    /// Follow frames since the host was last told of the window.
    private var unreportedFollowFrames = 0
    /// Every this many follow frames the host hears of the window — about
    /// ten times a second — so a zoom it makes starts from where the view is.
    static let followReportInterval = 6

    /// The window from a SwiftUI update: taken when the host changed it.
    func takeHostWindow(start: Double, duration: Double) {
        if let last = lastHostWindow, last.start == start, last.duration == duration { return }
        lastHostWindow = (start, duration)
        visibleStart = start
        visibleDuration = duration
    }

    private func reportFollowedWindow() {
        unreportedFollowFrames = 0
        lastHostWindow = (visibleStart, visibleDuration)
        onZoomPan?(visibleStart, visibleDuration)
    }

    /// Called with every set of inputs from SwiftUI: re-hashes what is drawn
    /// and repaints only when something drawn changed.
    func inputsDidChange() {
        let before = signatures
        refreshSignatures()
        let window = (effVisibleStart, effVisibleDuration)
        if signatures != before || window != lastInputWindow {
            lastInputWindow = window
            repaintRequests += 1
            needsDisplay = true
        }
    }

    private func refreshSignatures() {
        signatures = Signatures(strip: stripSignature(), sticky: stickySignature(), header: headerSignature())
    }

    private func combineComposition(into h: inout Hasher) {
        guard let c = composition else { h.combine(0); return }
        h.combine(c.uuid)
        h.combine(c.editRateNum)
        h.combine(c.editRateDen)
        h.combine(c.reels.count)
        for r in c.reels {
            h.combine(r.durationEditUnits)
            h.combine(r.picture?.uuid)
            h.combine(r.sound?.uuid)
            h.combine(r.subtitle?.uuid)
        }
    }

    private var isDarkAppearance: Bool {
        effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    /// The scrolling layer: tracks, ruler, reel boundaries, picture clips
    /// and their thumbnails, sound clips and their waveforms.
    private func stripSignature() -> Int {
        var h = Hasher()
        combineComposition(into: &h)
        if let c = composition {
            for r in c.reels {
                h.combine(r.picture?.filePath)
                h.combine(r.picture?.keyID)
                h.combine(r.picture?.entryPoint)
                h.combine(r.picture?.aspectRaw)
                h.combine(r.pictureSourceID)
            }
        }
        h.combine(encryptedPicturePaths)
        h.combine(waveformGain)
        // The waveform is cached content: without these the lane keeps drawing
        // whatever was there when the analysis finished, which looks like the
        // analysis never ran.
        h.combine(soundExpanded)
        h.combine(waveformPeaks?.channelCount ?? -1)
        h.combine(waveformPeaks?.bucketCount ?? -1)
        h.combine(waveformPeaks?.duration ?? -1)
        h.combine(isDarkAppearance)
        return h.finalize()
    }

    /// The layer that follows the window: reel bands, clip labels, empty
    /// slots, cues and markers — everything clamped to the visible edges.
    private func stickySignature() -> Int {
        var h = Hasher()
        combineComposition(into: &h)
        for (reel, markers) in markerSets.sorted(by: { $0.key < $1.key }) {
            h.combine(reel)
            h.combine(markers.count)
            for m in markers {
                h.combine(m.id)
                h.combine(m.offsetEditUnits)
                h.combine(m.label.rawValue)
            }
        }
        // The cue bars are drawn content — a cue edit must repaint exactly
        // like a reel or marker edit.
        h.combine(cuesForTimeline.count)
        for cue in cuesForTimeline {
            h.combine(cue.start)
            h.combine(cue.end)
        }
        h.combine(cueTextsForTimeline)
        // The clips' names: a rename in the Bin relabels them.
        h.combine(essencesRevision)
        h.combine(selection.sorted())
        // The lane's status note: what it says changes with each percent.
        h.combine(soundStatusText)
        h.combine(differentiateWithoutColor)
        h.combine(isDarkAppearance)
        return h.finalize()
    }

    /// The lane headers at the left.
    private func headerSignature() -> Int {
        var h = Hasher()
        for lane in Lane.allCases {
            h.combine(headerIsDimmed(lane))
        }
        h.combine(soundCanExpand)
        h.combine(expandedSoundChannelCount ?? -1)
        h.combine(soundExpanded)
        h.combine(isDarkAppearance)
        return h.finalize()
    }

    // MARK: Timer (60 Hz playhead)

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { startTimer() } else { stopTimer() }
    }

    /// Ticks paced by the display, at up to 60 a second, on the main run
    /// loop in common modes. A free-running 60 Hz timer drifts against the
    /// refresh: a frame shown twice or skipped every few seconds, which a
    /// timeline scrolling under a centred playhead makes plain to see.
    private func startTimer() {
        guard frameLink == nil else { return }
        let target = FrameLinkTarget { [weak self] in
            guard let self else { return false }
            self.timerTick()
            return true
        }
        let link = displayLink(target: target, selector: #selector(FrameLinkTarget.step(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        frameLink = link
    }

    private func stopTimer() {
        frameLink?.invalidate()
        frameLink = nil
    }

    /// Whether the last tick saw a pointer interaction in flight, so the tick
    /// after it ends still repaints once and no hover or guide is left behind.
    private var tickSawInteraction = false

    /// Hover, a drag, a drop target, the razor guide or a snap tick: the
    /// transient drawing that follows the pointer rather than the playhead.
    private var hasTransientInteraction: Bool {
        dragging != nil || hoveredReel != nil || dropTarget != nil
            || razorGuideX != nil || transientSnapTime != nil
    }

    private func timerTick() {
        var moved = false
        if let time = timeProvider?() {
            let prev = currentTime
            currentTime = time
            // Bit patterns, not `!=`: with nothing loaded the player's clock
            // reads NaN, and NaN != NaN would count as a move on every tick.
            moved = time.bitPattern != prev.bitPattern
            // Playhead follow: when zoomed and the playhead
            // leaves the part of the viewport it may wander in, nudge the
            // window by the minimum amount — unless a recent user pan/zoom
            // parked us. At rest that part is the inner 80 %. While the
            // picture runs, the margin on the side it is heading to is half
            // the window: the playhead reaches the middle and the timeline
            // scrolls under it, so what comes next is on screen.
            let now = CFAbsoluteTimeGetCurrent()
            let effDur = effVisibleDuration
            if visibleDuration > 1e-6, effDur < totalDuration,
               time != prev, now > suppressAutoScrollUntil,
               let newStart = Self.followedStart(playhead: time, visibleStart: effVisibleStart,
                                                 visibleDuration: effDur, totalDuration: totalDuration,
                                                 direction: directionProvider?() ?? 0) {
                // The window moves here, in the frame that draws the playhead.
                // Moved after a round trip through SwiftUI, the playhead was
                // drawn at the new time over the old window — past the middle
                // — and pulled back a frame later: playing, it oscillated.
                visibleStart = newStart
                inputsDidChange()
                unreportedFollowFrames += 1
                if unreportedFollowFrames >= Self.followReportInterval { reportFollowedWindow() }
            } else if unreportedFollowFrames > 0 {
                // The follow has stopped: the host hears where it ended.
                reportFollowedWindow()
            }
        }
        // Repaint when something on the clock or under the pointer changed,
        // not every tick. Everything else — the composition, the zoom, the
        // lanes, the appearance — invalidates the view where it changes. An
        // unconditional repaint kept a resting window redrawing the whole
        // timeline sixty times a second, placeholder included (2026-11-13:
        // part of ~60% CPU on an idle M1 Max).
        //
        // A move of the playhead alone repaints only where it was and where
        // it is — the line and its triangle — drawn at the time this tick
        // read, so the repainted area and the drawn playhead cannot disagree.
        let interacting = hasTransientInteraction
        if interacting || tickSawInteraction {
            needsDisplay = true
        } else if moved {
            invalidatePlayhead(at: currentTime)
        }
        tickSawInteraction = interacting
    }

    /// At rest, how close to either edge the playhead may come before the
    /// window follows it.
    static let followMarginFraction = 0.10
    /// Playing, how far from the edge it is heading to: the middle.
    static let playbackLeadFraction = 0.5

    /// The window start that brings `playhead` back inside the part of the
    /// window it may wander in, or nil when it is there already. `direction`
    /// is the transport's: positive forward, negative in reverse, 0 at rest.
    static func followedStart(playhead: Double, visibleStart: Double, visibleDuration: Double,
                              totalDuration: Double, direction: Float) -> Double? {
        let margin = visibleDuration * followMarginFraction
        let lead = visibleDuration * playbackLeadFraction
        let leftMargin = direction < 0 ? lead : margin
        let rightMargin = direction > 0 ? lead : margin
        let start: Double
        if direction == 0, playhead < visibleStart || playhead > visibleStart + visibleDuration {
            // A jump while parked to somewhere off screen — a double-clicked
            // cue, a marker, a finding — lands in the MIDDLE, with what leads
            // up to it and what follows both in view. Nudged by the minimum,
            // it sat against the edge: the cue just inside the window, the
            // reel it belongs to mostly outside it (2026-11-23).
            start = max(0, min(totalDuration - visibleDuration, playhead - visibleDuration / 2))
        } else if playhead < visibleStart + leftMargin {
            start = max(0, playhead - leftMargin)
        } else if playhead > visibleStart + visibleDuration - rightMargin {
            start = max(0, min(totalDuration - visibleDuration, playhead - visibleDuration + rightMargin))
        } else {
            return nil
        }
        return start == visibleStart ? nil : start
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshSignatures()   // palette colours are appearance-adaptive
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsDisplay = true }
    }

    // MARK: Input — keyboard (JKL/arrows live here, not in SwiftUI)

    override var acceptsFirstResponder: Bool { true }

    /// Reports the keyboard arriving and leaving, for the active-region ring.
    /// The timeline owns space/J/K/L and the tool keys, so "does this pane have
    /// the keyboard" is exactly the question the ring answers.
    var onActiveRegionChange: ((Bool) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onActiveRegionChange?(true) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        onActiveRegionChange?(false)
        return super.resignFirstResponder()
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Which side of the playhead ⌥[ / ⌥] deletes.
    enum TrimEdge { case before, after }

    /// The bracket a key press with ⌥ held stands for, if any.
    ///
    /// `bare` is what the key types without ⌥ and `typed` what the press
    /// itself typed. A US keyboard has a "[" key, and ⌥ turns it into a quote
    /// mark: there the bare character is the bracket. An AZERTY or a German
    /// keyboard has no such key and types "[" WITH ⌥ (⌥⇧( on a Belgian or
    /// French Mac, ⌥5 on a German one): there the typed character is. The key
    /// codes 33 and 30 this used to match are "[" and "]" on a US keyboard
    /// only — "^" and "$" on an AZERTY, where the shortcut printed in the
    /// guide therefore did nothing.
    static func trimEdge(typed: String?, bare: String?) -> TrimEdge? {
        if typed == "[" || bare == "[" { return .before }
        if typed == "]" || bare == "]" { return .after }
        return nil
    }

    override func keyDown(with event: NSEvent) {
        let chars = event.charactersIgnoringModifiers
        let cmd = event.modifierFlags.contains(.command)
        if cmd, chars == "b" {          // ⌘B — cut at playhead
            onCut?(playheadTime)
            return
        }
        // ⌥[ / ⌥] — delete everything before / after the playhead (a
        // leader, a tail).
        let opt = event.modifierFlags.contains(.option)
        if opt, !cmd, let edge = Self.trimEdge(typed: event.characters, bare: chars) {
            switch edge {
            case .before: onTrimStart?(playheadTime)
            case .after: onTrimEnd?(playheadTime)
            }
            return
        }
        if cmd, event.keyCode == 51 {   // ⌘⌫ — merge the multi-selection
            if selection.count > 1 { onMerge?(selection) }
            return
        }
        // ⌥← / ⌥→ — slide the sound one frame earlier / later under the
        // picture: the selected reels, or the whole track when none is. With
        // ⇧, from the playhead to the end.
        if opt, !cmd, event.keyCode == 123 || event.keyCode == 124 {
            let frames = event.keyCode == 124 ? 1 : -1
            if event.modifierFlags.contains(.shift) {
                onSlipSound?(.from(seconds: playheadTime, frames: frames))
            } else {
                onSlipSound?(.reels(selection.isEmpty ? nil : selection.sorted(), frames: frames))
            }
            return
        }
        // ⌫ / ⌦ — delete the selected reels; what follows moves earlier. A
        // cut (⌘B) then this is how a piece of film is taken out.
        if !cmd, !opt, event.keyCode == 51 || event.keyCode == 117 {
            if !selection.isEmpty { onDeleteReels?(selection.sorted()) }
            return
        }
        if chars == " " {
            onPlayPause?()
            return
        }
        if !cmd {
            switch chars {
            case "j": onShuttleReverse?(); return
            case "k": onPause?(); return
            case "l": onShuttleForward?(); return
            // Markers exist only in Bv2.1 (DCPProfile.allowsMarkers); on an
            // InterOp / SMPTE 429 package the key must do nothing.
            case "m": if allowsMarkers { onAddMarker?(playheadTime) }; return
            // Tool keys (NLE convention): C arms the razor, V selection.
            case "c": setTool(.razor); return
            case "v": setTool(.selection); return
            default: break
            }
        }
        switch event.keyCode {
        case 53: setTool(.selection); return   // Escape always returns to selection
        case 123: stepFrame(-1); return  // ←
        case 124: stepFrame(1); return   // →
        default: break
        }
        super.keyDown(with: event)
    }

    /// ⌥ hold-to-use razor: re-evaluate cursor + cut guide when the modifier
    /// changes while this view is first responder. (When it isn't, the next
    /// mouseMoved picks the change up — `razorActive` reads the live flags.)
    override func flagsChanged(with event: NSEvent) {
        refreshPointerFeedback()
        super.flagsChanged(with: event)
    }

    /// Frame-step the playhead at the composition's edit rate — see
    /// `reelTimelineStepTarget` for why it counts frames.
    private func stepFrame(_ delta: Int) {
        onSeek?(reelTimelineStepTarget(from: playheadTime, by: delta, editRate: editRate,
                                       frameCount: Int((totalDuration * editRate).rounded())))
    }

    // MARK: Input — mouse (priority-chained hit testing)

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)

        // Lane-height boundaries live in the header strip: drag the separator
        // below a lane to resize that lane, double-click to reset it.
        if pt.x < Self.headerWidth, let lane = hitTestLaneBoundary(pt) {
            if event.clickCount == 2 {
                resetLaneHeight(lane)
            } else {
                dragging = .laneBoundary(lane, startHeight: heightForLane(lane), startY: pt.y)
                NSCursor.resizeUpDown.set()
            }
            return
        }

        // The SOUND header is a disclosure: click it to open the lane into one
        // row per channel, click again to collapse. Checked AFTER the boundary
        // hit above, so the resize grip at the lane's edge still wins.
        if pt.x < Self.headerWidth, laneRect(.sound).contains(pt), soundCanExpand {
            soundExpanded.toggle()
            return
        }

        guard pt.x >= Self.headerWidth, totalDuration > 1e-6 else {
            super.mouseDown(with: event)
            return
        }

        // Razor mode (C, or ⌥ held): a click cuts the reel under the pointer
        // at that exact position — never at the playhead.
        if razorActive {
            onCut?(max(0, min(totalDuration, timeForX(pt.x))))
            return
        }

        // 0b. Markers lane (Bv2.1 only): grab a pennant to drag it.
        if allowsMarkers, laneRect(.markers).contains(pt), let item = hitTestMarker(pt) {
            dragging = .marker(item.id, reelIndex: item.reelIndex)
            transientSnapTime = nil
            needsDisplay = true
            return
        }

        // 1. Reels lane: click selects (⌘/⇧ toggles a merge range); a
        //    horizontal drag reorders.
        if laneRect(.reels).contains(pt) {
            if let index = hitTestReel(pt) {
                // Double-click: select the reel and seek the playhead to its
                // start.
                if event.clickCount == 2 {
                    onSelectionChange?([index])
                    onSelectReel?(index)
                    let ranges = reelRanges()
                    if ranges.indices.contains(index) { onSeek?(ranges[index].start) }
                    needsDisplay = true
                    return
                }
                var newSelection = selection
                if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.shift) {
                    if newSelection.contains(index) { newSelection.remove(index) } else { newSelection.insert(index) }
                } else {
                    newSelection = [index]
                }
                onSelectionChange?(newSelection)
                onSelectReel?(newSelection.count == 1 ? newSelection.first : nil)
                dragging = .reel(index)
                reelDragMouseDownX = pt.x
                reelDragCursorTime = timeForX(pt.x)
                reelDragDidMove = false
                reelInsertionIndex = nil
            } else {
                // Empty reels lane (outside the composition): clear selection.
                onSelectionChange?([])
                onSelectReel?(nil)
            }
            needsDisplay = true
            return
        }

        // 1b. SOUND lane with ⌘ held: slide the sound under the picture —
        //     the reel under the pointer, and the rest of the selection when
        //     that reel is part of it.
        if event.modifierFlags.contains(.command), let index = soundReel(at: pt) {
            dragging = .soundSlip(reels: selection.contains(index) ? selection.sorted() : [index], startX: pt.x)
            soundSlipFrames = 0
            soundSlipWanted = 0
            NSCursor.resizeLeftRight.set()
            needsDisplay = true
            return
        }

        // 2. Ruler or a lane: seek and scrub the playhead. A click on an
        //    essence also selects it in the Assets (#30) — and still moves
        //    the playhead, as it always did.
        if let id = essence(at: pt)?.binItemID { onSelectEssence?(id) }
        dragging = .playhead
        scrubTo(pt)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let target = dragging else { return }
        let pt = convert(event.locationInWindow, from: nil)
        switch target {
        case .playhead:
            scrubTo(pt)
        case .marker(let id, let reelIndex):
            dragMarker(id: id, reelIndex: reelIndex, to: pt)
        case .reel:
            if !reelDragDidMove, abs(pt.x - reelDragMouseDownX) > 3 {
                reelDragDidMove = true
            }
            if reelDragDidMove {
                reelDragCursorTime = timeForX(pt.x)
                reelInsertionIndex = reelTimelineInsertionIndex(ranges: reelRanges(), at: reelDragCursorTime)
                suppressAutoScrollUntil = CFAbsoluteTimeGetCurrent() + 0.5
            }
        case .panTimeline:
            break   // driven by otherMouseDragged
        case .soundSlip(let reels, let startX):
            soundSlipWanted = Self.soundSlipFrames(dragX: pt.x - startX, pixelsPerSecond: pixelsPerSecond,
                                                   editRate: editRate, room: nil)
            soundSlipFrames = Self.soundSlipFrames(
                dragX: pt.x - startX, pixelsPerSecond: pixelsPerSecond, editRate: editRate,
                room: composition.flatMap { DCPReelEditing.soundSlipRoom($0.reels, indices: reels) } ?? (0, 0))
        case .laneBoundary(let lane, let startHeight, let startY):
            // This view is unflipped, so y grows UPWARD while the lanes are
            // stacked downward. The grip is a lane's BOTTOM edge, and pulling
            // it down — away from the lane's body — must make that lane
            // taller, which is what the eye expects and what every NLE does.
            // Dragging down decreases pt.y, hence the subtraction: adding it
            // made the gesture backwards, and you had to drag UP to enlarge.
            setLaneHeight(lane, startHeight - (pt.y - startY))
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if case .laneBoundary(let lane, _, _)? = dragging {
            persistLaneHeight(lane)
        }
        if case .reel(let index)? = dragging, reelDragDidMove, let insertion = reelInsertionIndex {
            // The insertion index is in pre-removal coordinates; the store's
            // moveReel(from:to:) wants the final position after removal.
            let count = composition?.reels.count ?? 0
            let target = insertion > index ? insertion - 1 : insertion
            if target != index, target >= 0, target < count {
                onMoveReel?(index, target)
            }
        }
        if case .soundSlip(let reels, _)? = dragging {
            // Held at zero by the file while the pointer asked for more: the
            // request goes out all the same, so the host can say why nothing
            // moved.
            let frames = soundSlipFrames != 0 ? soundSlipFrames : soundSlipWanted
            if frames != 0 { onSlipSound?(.reels(reels, frames: frames)) }
        }
        soundSlipFrames = 0
        soundSlipWanted = 0
        dragging = nil
        reelDragDidMove = false
        reelInsertionIndex = nil
        transientSnapTime = nil
        // Restore the hover cursor (a boundary drag leaves resizeUpDown set).
        let pt = convert(event.locationInWindow, from: nil)
        updateHover(at: pt)
        updateRazorGuide(at: pt)
        needsDisplay = true
    }

    private func scrubTo(_ pt: NSPoint) {
        let t0 = max(0, min(totalDuration, timeForX(pt.x)))
        let (t, snapped) = snappedTime(t0)
        transientSnapTime = snapped ? t : nil
        onSeek?(t)
    }

    /// Marker drags clamp into their own reel (the store clamps too) and emit
    /// reel-local seconds.
    private func dragMarker(id: UUID, reelIndex: Int, to pt: NSPoint) {
        let ranges = reelRanges()
        guard ranges.indices.contains(reelIndex) else { return }
        let r = ranges[reelIndex]
        let t0 = max(r.start, min(r.end, timeForX(pt.x)))
        let (t, snapped) = snappedTime(t0)
        let clamped = max(r.start, min(r.end, t))
        transientSnapTime = snapped ? clamped : nil
        onMoveMarker?(id, clamped - r.start)
    }

    /// The marker whose stem/pennant is under the cursor, if any.
    private func hitTestMarker(_ pt: NSPoint) -> MarkerItem? {
        var best: (item: MarkerItem, dx: CGFloat)?
        for item in markerItems() {
            let dx = abs(pt.x - xForTime(item.time))
            if dx <= Self.markerHitWidth, best == nil || dx < best!.dx {
                best = (item, dx)
            }
        }
        return best?.item
    }

    /// The reel segment under the cursor on the reels lane, if any.
    private func hitTestReel(_ pt: NSPoint) -> Int? {
        let t = timeForX(pt.x)
        let ranges = reelRanges()
        for (i, r) in ranges.enumerated() {
            let isLast = i == ranges.count - 1
            if t >= r.start, t < r.end || (isLast && t <= r.end) { return i }
        }
        return nil
    }

    /// The reel whose sound is under the pointer in the SOUND lane, if any.
    private func soundReel(at pt: NSPoint) -> Int? {
        guard pt.x >= Self.headerWidth, totalDuration > 1e-6, laneRect(.sound).contains(pt),
              let index = hitTestReel(pt), let reels = composition?.reels,
              reels.indices.contains(index), reels[index].sound != nil else { return nil }
        return index
    }

    /// The frames a horizontal drag of `dragX` points slides the sound by:
    /// to the right is later. With `room`, held inside what the sound files
    /// allow; without, what the pointer asks for.
    static func soundSlipFrames(dragX: CGFloat, pixelsPerSecond: Double, editRate: Double,
                                room: (earlier: Int, later: Int)?) -> Int {
        guard pixelsPerSecond > 0, editRate > 0 else { return 0 }
        let frames = Int((Double(dragX) / pixelsPerSecond * editRate).rounded())
        guard let room else { return frames }
        return min(max(frames, -room.earlier), room.later)
    }

    // MARK: Hover feedback (cursor, subtle highlight, tooltip)

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        updateRazorGuide(at: pt)
        updateHover(at: pt)
    }

    override func mouseExited(with event: NSEvent) {
        reportHoveredEssence(nil)
        hoveredReel = nil
        razorGuideX = nil
        toolTip = nil
        // Never leave a razor/resize cursor set after the view loses the
        // mouse — that is the "my cursor is stuck" bug.
        NSCursor.arrow.set()
        needsDisplay = true
    }

    private func updateHover(at pt: NSPoint) {
        var cursor: NSCursor = .arrow
        var newHoveredReel: Int?
        var newToolTip: String?
        // The resize tooltip fires only over the separator hit zone, so it
        // never covers the lane content it describes.
        if pt.x < Self.headerWidth, hitTestLaneBoundary(pt) != nil {
            cursor = .resizeUpDown
            newToolTip = String(localized: "Drag to resize — double-click resets")
        } else if pt.x >= Self.headerWidth, totalDuration > 1e-6 {
            if razorActive {
                cursor = Self.razorCursor
                newToolTip = String(localized: "Razor — click to cut")
            } else if laneRect(.reels).contains(pt), let index = hitTestReel(pt) {
                newHoveredReel = index
                cursor = .pointingHand
                let ranges = reelRanges()
                if ranges.indices.contains(index) {
                    let r = ranges[index]
                    newToolTip = String(localized: "Reel \(index + 1)") + " — \(reelTimelineDurationLabel(r.end - r.start))"
                        + " — \(reelTimelineTimecode(r.start, editRate: editRate))"
                        + " → \(reelTimelineTimecode(r.end, editRate: editRate))"
                }
            }
        }
        // ⌘ over a sound: a drag slides it under the picture.
        if !razorActive, NSEvent.modifierFlags.contains(.command), soundReel(at: pt) != nil {
            cursor = .resizeLeftRight
            newToolTip = String(localized: "Drag to slide the sound under the picture")
        }
        // An essence under the pointer lights its row in the Assets (#30),
        // and is named in the tooltip. Not with the razor: there a click cuts.
        var hoveredEssence: DCPReelEssence?
        if !razorActive, newHoveredReel == nil, pt.x >= Self.headerWidth {
            hoveredEssence = essence(at: pt)
            if newToolTip == nil, let name = hoveredEssence?.name, !name.isEmpty { newToolTip = name }
        }
        reportHoveredEssence(hoveredEssence?.binItemID)
        if newHoveredReel != hoveredReel {
            hoveredReel = newHoveredReel
            needsDisplay = true
        }
        if toolTip != newToolTip { toolTip = newToolTip }
        cursor.set()
    }

    // MARK: Context menu (reels lane)

    /// Box so an NSMenuItem can carry a Swift closure as its action. The item
    /// retains the box via `representedObject`; the box is its own target.
    private final class MenuActionBox: NSObject {
        let action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
        @objc func run() { action() }
    }

    override func rightMouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        // A clip on an essence lane: "Inspect", what the navigator's outline
        // of CPLs did on a click of a reel's slot before it went.
        // On a sound, also "Slip Sound…": the same reels a ⌘-drag would move.
        let clipMenu = NSMenu()
        if let id = essence(at: pt)?.binItemID, let onInspectEssence {
            let box = MenuActionBox { onInspectEssence(id) }
            let inspect = NSMenuItem(title: String(localized: "Inspect"),
                                     action: #selector(MenuActionBox.run), keyEquivalent: "")
            inspect.target = box
            inspect.representedObject = box
            clipMenu.addItem(inspect)
        }
        if let index = soundReel(at: pt) {
            let reels = selection.contains(index) ? selection.sorted() : [index]
            let box = MenuActionBox { [weak self] in self?.onSlipSound?(.ask(reels: reels)) }
            let slip = NSMenuItem(title: String(localized: "Slip Sound…"),
                                  action: #selector(MenuActionBox.run), keyEquivalent: "")
            slip.target = box
            slip.representedObject = box
            clipMenu.addItem(slip)
        }
        if clipMenu.numberOfItems > 0 {
            NSMenu.popUpContextMenu(clipMenu, with: event, for: self)
            return
        }
        guard pt.x >= Self.headerWidth, totalDuration > 1e-6,
              laneRect(.reels).contains(pt) else {
            super.rightMouseDown(with: event)
            return
        }
        // Right-clicking an unselected reel selects it first (the macOS
        // convention), so the menu always acts on what was clicked.
        let clicked = hitTestReel(pt)
        if let clicked, !selection.contains(clicked) {
            onSelectionChange?([clicked])
            onSelectReel?(clicked)
        }

        func item(_ title: String, enabled: Bool = true, keyEquivalent: String = "",
                  action: @escaping () -> Void) -> NSMenuItem {
            let box = MenuActionBox(action)
            let i = NSMenuItem(title: title, action: #selector(MenuActionBox.run),
                               keyEquivalent: keyEquivalent)
            i.target = box
            i.representedObject = box
            i.isEnabled = enabled
            return i
        }

        let menu = NSMenu()
        let cutTime = max(0, min(totalDuration, timeForX(pt.x)))
        menu.addItem(item(String(localized: "Cut Here"), enabled: clicked != nil, keyEquivalent: "b") { [weak self] in
            self?.onCut?(cutTime)
        })
        // Merge acts on the multi-selection; when it can't, the item says why
        // instead of greying out with no explanation.
        let canMerge = selection.count > 1
        menu.addItem(item(canMerge ? String(localized: "Merge Selected")
                                   : String(localized: "Merge Selected (select two or more reels)"),
                          enabled: canMerge) { [weak self] in
            guard let self else { return }
            self.onMerge?(self.selection)
        })
        let playhead = playheadTime
        let canTrim = playhead > 1e-6 && playhead < totalDuration - 1e-6
        menu.addItem(item(String(localized: "Delete Before Playhead"), enabled: canTrim) { [weak self] in
            self?.onTrimStart?(playhead)
        })
        menu.addItem(item(String(localized: "Delete After Playhead"), enabled: canTrim) { [weak self] in
            self?.onTrimEnd?(playhead)
        })
        menu.addItem(.separator())
        menu.addItem(item(String(localized: "Duplicate Reel"), enabled: clicked != nil) { [weak self] in
            if let clicked { self?.onDuplicateReel?(clicked) }
        })
        menu.addItem(item(String(localized: "Remove Reel"), enabled: clicked != nil) { [weak self] in
            if let clicked { self?.onRemoveReel?(clicked) }
        })
        menu.addItem(.separator())
        menu.addItem(item(String(localized: "Add Reel")) { [weak self] in
            self?.onAddReel?()
        })
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    // MARK: Drag & drop from the Bin (PoolAssetDrag)

    /// The Bin writes the asset id as a plain string under the PoolAssetDrag
    /// type, so it is readable synchronously during the drag — which is what
    /// makes canDrop-time validation (and its no-drop cursor) possible.
    private func draggedAssetID(_ pasteboard: NSPasteboard) -> UUID? {
        for type in [NSPasteboard.PasteboardType(PoolAssetDrag.identifier),
                     .string] {
            // Data, not `string(forType:)`: a private drag type is not
            // guaranteed to hold UTF-8, and when it did not the id came back
            // nil and the drop silently did nothing. `decodeID` reads both
            // spellings.
            if let data = pasteboard.data(forType: type),
               let id = PoolAssetDrag.decodeID(data) { return id }
            if let text = pasteboard.string(forType: type),
               let id = UUID(uuidString: text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return id
            }
        }
        return nil
    }

    /// Resolve a drag position to a lane + reel and decide whether the drop
    /// is acceptable. Nil means refused: no highlight, no-drop cursor.
    /// A position past the last reel reports reelIndex == reel count
    /// ("append"); the host decides what that means.
    ///
    /// The reel is where the drop is along the time axis; the slot is what
    /// the item IS, not which lane the pointer happens to be over. Only the
    /// three essence lanes used to take a drop, so letting go over the ruler,
    /// the REELS bar or the MARKERS lane — or anywhere on an empty
    /// composition, whose lanes are not even drawn — was refused without a
    /// word, and the same gesture worked or not by a few points (2026-11-23,
    /// on a trackpad with a 21 pt PICTURE lane).
    private func dropTarget(at pt: NSPoint, pasteboard: NSPasteboard) -> DropTarget? {
        guard pt.x >= Self.headerWidth, pt.x <= bounds.width,
              pt.y >= 0, pt.y <= bounds.height,
              let id = draggedAssetID(pasteboard) else { return nil }
        let reelIndex = Self.dropReelIndex(atTime: timeForX(pt.x),
                                           reelRanges: totalDuration > 1e-6 ? reelRanges() : [],
                                           reelCount: composition?.reels.count ?? 0)
        let lane: Lane
        if let kind = assetKindForID?(id) {
            lane = Self.dropLane(for: kind)
        } else if laneRect(.picture).contains(pt) { lane = .picture }
        else if laneRect(.sound).contains(pt) { lane = .sound }
        else if laneRect(.subtitle).contains(pt) { lane = .subtitle }
        else {
            // Nothing says what it is: aim is all there is to go on.
            return nil
        }
        return DropTarget(lane: lane, reelIndex: reelIndex, assetID: id)
    }

    /// The lane a dropped item of this kind goes to.
    private static func dropLane(for kind: DCPAssetKind) -> Lane {
        switch kind {
        case .picture: return .picture
        case .sound: return .sound
        case .subtitle: return .subtitle
        }
    }

    /// The reel a drop at `time` lands on. Past the last reel is the reel
    /// count ("append"). A composition with no length yet has no time axis
    /// to aim along — but it is exactly the composition the first asset is
    /// dropped on: the last existing reel, or a new one when there is none.
    static func dropReelIndex(atTime time: Double,
                              reelRanges: [(start: Double, end: Double)],
                              reelCount: Int) -> Int {
        guard !reelRanges.isEmpty else { return max(0, reelCount - 1) }
        return reelRanges.firstIndex { time < $0.end } ?? reelRanges.count
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        updateDropTarget(sender)
        return dropTarget != nil ? .copy : []
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        updateDropTarget(sender)
        return dropTarget != nil ? .copy : []
    }

    private func updateDropTarget(_ sender: NSDraggingInfo) {
        let pt = convert(sender.draggingLocation, from: nil)
        let new = dropTarget(at: pt, pasteboard: sender.draggingPasteboard)
        if new != dropTarget {
            dropTarget = new
            needsDisplay = true
        }
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        dropTarget = nil
        needsDisplay = true
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let pt = convert(sender.draggingLocation, from: nil)
        guard let target = dropTarget(at: pt, pasteboard: sender.draggingPasteboard) else {
            dropTarget = nil
            return false
        }
        dropTarget = nil
        needsDisplay = true
        // No async fallback: `draggedAssetID` reads the pasteboard directly and
        // both payload spellings are covered there. The fallback that used to
        // stand here asked the pasteboard for `NSItemProvider` objects, which
        // is not an `NSPasteboardReading` type — so it always came back empty
        // and the drop reported success while doing nothing.
        guard let id = target.assetID else { return false }
        onDropAsset?(id, target.reelIndex)
        return true
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        dropTarget = nil
        needsDisplay = true
    }

    // MARK: Middle-mouse pan

    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2,
              totalDuration > 1e-6,
              effVisibleDuration < totalDuration else {
            super.otherMouseDown(with: event)
            return
        }
        dragging = .panTimeline
        panStartVisibleStart = effVisibleStart
        panStartMouseX = convert(event.locationInWindow, from: nil).x
        NSCursor.closedHand.set()
    }

    override func otherMouseDragged(with event: NSEvent) {
        guard dragging == .panTimeline else {
            super.otherMouseDragged(with: event)
            return
        }
        let x = convert(event.locationInWindow, from: nil).x
        let pps = pixelsPerSecond
        // Drag right → reveal earlier time (window moves left), so subtract dx.
        let newStart = max(0, min(totalDuration - effVisibleDuration,
                                  panStartVisibleStart - Double(x - panStartMouseX) / pps))
        suppressAutoScrollUntil = CFAbsoluteTimeGetCurrent() + 0.5
        onZoomPan?(newStart, effVisibleDuration)
    }

    override func otherMouseUp(with event: NSEvent) {
        if dragging == .panTimeline {
            dragging = nil
            NSCursor.arrow.set()
        } else {
            super.otherMouseUp(with: event)
        }
    }

    // MARK: Zoom / pan (the same semantics as AlphaSUB's timeline)
    //
    // Vertical wheel = exponential zoom centred on the playhead (mouse wheel up
    // = zoom in; a trackpad keeps its own direction);
    // trackpad magnify = zoom; horizontal wheel = pan; ⌘+wheel = pan (folds
    // the dominant axis for wheel-only mice). Every user pan/zoom parks
    // playhead-follow via suppressAutoScrollUntil.

    override func scrollWheel(with event: NSEvent) {
        guard totalDuration > 1e-6 else { return }
        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY
        suppressAutoScrollUntil = CFAbsoluteTimeGetCurrent() + 0.5
        if event.modifierFlags.contains(.command) {
            let delta = abs(dx) > abs(dy) ? dx : dy
            pan(by: -Double(delta) / pixelsPerSecond)
            return
        }
        if abs(dy) > abs(dx) {
            // Clamp momentum spikes; the small base keeps zoom gentle.
            let step = max(-20, min(20, dy))
            // A mouse wheel turned UP zooms IN — the direction every NLE
            // timeline uses; it was the other way round. A trackpad keeps the
            // direction it has always had (Paul, 2026-11-10: only the wheel
            // was wrong): two fingers on glass follow the system's scroll
            // direction, and precise deltas are how the two are told apart.
            let wheel = !event.hasPreciseScrollingDeltas
            zoomCentred(factor: pow(1.02, wheel ? -Double(step) : Double(step)))
        } else {
            pan(by: -Double(dx) / pixelsPerSecond)
        }
    }

    override func magnify(with event: NSEvent) {
        guard totalDuration > 1e-6 else { return }
        suppressAutoScrollUntil = CFAbsoluteTimeGetCurrent() + 0.5
        zoomCentred(factor: 1.0 / max(0.1, 1.0 + Double(event.magnification)))
    }

    /// Zoom so the playhead stays in the centre of the view.
    private func zoomCentred(factor: Double) {
        let total = totalDuration
        guard total > 1e-6 else { return }
        let newDur = max(min(1.0, total), min(total, effVisibleDuration * factor))
        let newStart = max(0, min(total - newDur, playheadTime - newDur / 2))
        onZoomPan?(newStart, newDur)
    }

    private func pan(by dt: Double) {
        let total = totalDuration
        let effDur = effVisibleDuration
        guard total > effDur else { return }
        let newStart = max(0, min(total - effDur, effVisibleStart + dt))
        onZoomPan?(newStart, effDur)
    }

    // MARK: Drawing (the console timeline — Timeline/*.swift)
    //
    // Three cached layers, each a bitmap at the drawing context's own pixel
    // density (so the waveform's columns land one per device pixel) and in
    // its colour space (so a blit is a copy, not a colour match):
    //
    // - the STRIP: everything that only moves with time — lane tracks, the
    //   ruler, reel boundaries, picture clips and their thumbnails, sound
    //   clips and their waveforms. Rendered in tiles 512 device pixels wide
    //   on a grid anchored in time, and translated by whole device pixels as
    //   the window moves: a scroll renders only the tile that comes into
    //   view, and while scrolling the tiles ahead are rendered between
    //   frames. Playhead follow at a tight zoom moves the window on every
    //   tick, and re-rendering the lanes on every tick was the cost.
    // - the STICKY layer: what is clamped to the view's edges, so a reel, a
    //   clip or a cue scrolled half out of view keeps its label on screen —
    //   reel bands, clip labels, empty slots, cues, markers. Cheap, and
    //   redrawn whenever the window moves.
    // - the HEADERS at the left, which never scroll.
    //
    // Over them, per frame: the ruler labels the playhead's flag hides are
    // painted out, then the transient feedback and the playhead. The view
    // itself stays unflipped: every hit test above is written y-up.
    //
    // Always dark: the timeline is judged on dark in every appearance.

    private let style = TimelineStyle.console()
    private static let drawingAppearance = NSAppearance(named: .darkAqua)

    /// Picture-lane thumbnails. A frame landing redraws the picture lane of
    /// the strip tiles on screen — at most four times a second, however fast
    /// they land.
    private lazy var thumbnails: TimelineThumbnailLoader = {
        let loader = TimelineThumbnailLoader()
        loader.onChange = { [weak self] key in self?.thumbnailLanded(key) }
        return loader
    }()

    /// A stretch of the time axis laid across x: the view's own window, or
    /// a strip tile's.
    private struct TimeSpace {
        let start: Double
        let duration: Double
        let minX: CGFloat
        let width: CGFloat
        var maxX: CGFloat { minX + width }
        var end: Double { start + duration }
        func x(_ t: Double) -> CGFloat { minX + CGFloat(t - start) / CGFloat(duration) * width }
        func time(_ x: CGFloat) -> Double { start + Double((x - minX) / width) * duration }
    }

    /// The view's window, mapped as `xForTime` maps it.
    private var viewSpace: TimeSpace {
        TimeSpace(start: effVisibleStart, duration: effVisibleDuration, minX: Self.headerWidth, width: timelineWidth)
    }

    /// What every cached layer depends on besides its content and the window.
    private struct LayoutKey: Equatable {
        let size: CGSize
        let scale: CGFloat
        let colorSpace: CGColorSpace?
        let laneHeights: [CGFloat]
    }

    private func layoutKey(scale: CGFloat, colorSpace: CGColorSpace?) -> LayoutKey {
        LayoutKey(size: bounds.size, scale: scale, colorSpace: colorSpace,
                  laneHeights: activeLanes.map { heightForLane($0) })
    }

    /// One tile of the scrolling layer: a fixed run of device pixels on a
    /// grid that is anchored in time, so a tile drawn once serves every
    /// window that shows it.
    private final class StripTile {
        let index: Int
        let bitmap: TimelineBitmap
        let space: TimeSpace
        /// The thumbnail tiles drawn, in order, with their x spans in the tile.
        let thumbnails: [(key: TimelineThumbnailKey, span: ClosedRange<CGFloat>)]
        let thumbnailSpans: [TimelineThumbnailKey: ClosedRange<CGFloat>]
        /// Thumbnails that landed after the tile drew them.
        var pending: Set<TimelineThumbnailKey> = []

        init(index: Int, bitmap: TimelineBitmap, space: TimeSpace,
             thumbnails: [(key: TimelineThumbnailKey, span: ClosedRange<CGFloat>)]) {
            self.index = index
            self.bitmap = bitmap
            self.space = space
            self.thumbnails = thumbnails
            var spans: [TimelineThumbnailKey: ClosedRange<CGFloat>] = [:]
            for thumbnail in thumbnails { spans[thumbnail.key] = thumbnail.span }
            self.thumbnailSpans = spans
        }
    }

    /// What the tiles were drawn for, besides the window.
    private struct StripGeometry: Equatable {
        let signature: Int
        let layout: LayoutKey
        let windowDuration: Double
        let trackWidth: CGFloat
    }

    /// The sticky layer or the headers.
    private struct FixedLayer {
        let bitmap: TimelineBitmap
        let signature: Int
        let layout: LayoutKey
        let window: (start: Double, duration: Double)
    }

    private var stripTiles: [Int: StripTile] = [:]
    private var stripGeometry: StripGeometry?
    /// The tile grid's phase in device pixels: grid pixel p shows the time
    /// (p + phase) / pixels-per-second. Chosen when the grid is laid, so the
    /// view's left edge then falls on a whole point of it and a fresh render
    /// puts everything exactly where drawing straight into the view would.
    private var stripPhase: Double = 0
    /// Tiles kept for reuse instead of allocating new bitmaps.
    private var spareTileBitmaps: [TimelineBitmap] = []
    /// The way the window last moved at this zoom: +1 later, -1 earlier.
    private var stripDirection = 0
    private var lastStripWindowStart: Double = .nan
    private var prefetchScheduled = false
    /// Width of a strip tile in device pixels.
    static let stripTilePixels = 512
    private var sticky: FixedLayer?
    private var header: FixedLayer?
    /// Strip tiles rendered so far (the tests count them).
    private(set) var stripRenderCount = 0
    /// The window the tiles' pending thumbnails were last checked against.
    private var pendingCheckedStart: Double = .nan
    private var thumbnailFlushScheduled = false
    private var lastThumbnailFlush: CFAbsoluteTime = 0
    /// At most this often does a landing thumbnail redraw the strip.
    private static let thumbnailFlushInterval: CFAbsoluteTime = 0.25

    /// Drops every cached layer; the next draw renders them afresh.
    func invalidateLayers() {
        stripTiles = [:]
        stripGeometry = nil
        sticky = nil
        header = nil
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let drawBody = {
            guard self.totalDuration > 1e-6 else {
                self.drawPlaceholder(ctx: ctx)
                return
            }
            let scale = TimelineDrawing.backingScale(of: ctx)
            let layout = self.layoutKey(scale: scale, colorSpace: TimelineDrawing.cacheColorSpace(for: ctx))
            self.prepareLayers(layout: layout)
            self.blitLayers(into: ctx)
            // Per-frame moving parts only.
            let time = self.pinnedPlayheadTime ?? self.playheadTime
            let x = self.playheadX(at: time)
            self.drawTransient(ctx: ctx)
            self.withFlipped(ctx) { self.drawPlayhead(in: $0, x: x) }
            self.lastPlayheadRect = x.map { self.dirtyRect(forPlayheadAt: $0) }
            self.pinnedPlayheadTime = nil
            self.syncZoomControls()
        }
        if let dark = Self.drawingAppearance {
            dark.performAsCurrentDrawingAppearance(drawBody)
        } else {
            drawBody()
        }
    }

    private func drawPlaceholder(ctx: CGContext) {
        ctx.setFillColor(style.background.cgColor)
        ctx.fill(bounds)
        // An open composition with nothing on it yet is where the first asset
        // is dropped — the whole canvas takes it, so the whole canvas says so
        // and lights up under the drag.
        if composition != nil, dropTarget != nil {
            let rect = bounds.insetBy(dx: 6, dy: 6)
            let path = CGPath(roundedRect: rect, cornerWidth: 6, cornerHeight: 6, transform: nil)
            ctx.setFillColor(accentNS.withAlphaComponent(0.18).cgColor)
            ctx.addPath(path)
            ctx.fillPath()
            ctx.setStrokeColor(accentNS.cgColor)
            ctx.setLineWidth(1.5)
            ctx.setLineDash(phase: 0, lengths: [6, 4])
            ctx.addPath(path)
            ctx.strokePath()
            ctx.setLineDash(phase: 0, lengths: [])
        }
        let s = (composition == nil
            ? String(localized: "Open a composition to see its reels")
            : String(localized: "Drag a picture, sound or subtitle here from Assets to make the first reel")) as NSString
        let a: [NSAttributedString.Key: Any] = [
            .font: Theme.NSFonts.ui(11),
            .foregroundColor: style.laneDetail
        ]
        let size = s.size(withAttributes: a)
        s.draw(at: NSPoint(x: (bounds.width - size.width) / 2,
                           y: (bounds.height - size.height) / 2),
               withAttributes: a)
    }

    /// Runs `body` with `ctx` flipped to the primitives' top-left origin.
    private func withFlipped(_ ctx: CGContext, _ body: (CGContext) -> Void) {
        ctx.saveGState()
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1, y: -1)
        body(ctx)
        ctx.restoreGState()
    }

    /// A rect of this (unflipped) view in the flipped drawing space, and back.
    private func flipped(_ r: CGRect) -> CGRect {
        guard !r.isNull else { return r }
        return CGRect(x: r.minX, y: bounds.height - r.maxY, width: r.width, height: r.height)
    }

    /// The sound lane in view coordinates, for the render tests' crop.
    var soundLaneRectForTests: CGRect { laneRect(.sound) }

    /// A lane's track (right of the header column), flipped.
    private func track(_ lane: Lane) -> CGRect {
        track(lane, in: viewSpace)
    }

    /// A lane's track across `space`, flipped.
    private func track(_ lane: Lane, in space: TimeSpace) -> CGRect {
        let r = flipped(laneRect(lane))
        guard !r.isNull else { return r }
        return CGRect(x: space.minX, y: r.minY, width: max(0, space.width), height: r.height)
    }

    /// A lane's header cell, flipped.
    private func header(_ lane: Lane) -> CGRect {
        let r = flipped(laneRect(lane))
        guard !r.isNull else { return r }
        return CGRect(x: 0, y: r.minY, width: Self.headerWidth, height: r.height)
    }

    /// The bottom of the last lane, flipped.
    private var lanesBottom: CGFloat { min(bounds.height, requiredHeight) }

    // MARK: Layers

    /// Makes every layer current for `layout` and the window.
    private func prepareLayers(layout: LayoutKey) {
        if header == nil || header?.layout != layout || header?.signature != signatures.header {
            header = renderHeader(layout: layout)
        }
        prepareStrip(layout: layout)
        let window = (effVisibleStart, effVisibleDuration)
        if let sticky, sticky.layout == layout, sticky.signature == signatures.sticky, sticky.window == window {
        } else {
            self.sticky = renderSticky(layout: layout)
        }
        // A thumbnail that landed while off screen redraws once it scrolls in.
        if effVisibleStart.bitPattern != pendingCheckedStart.bitPattern {
            pendingCheckedStart = effVisibleStart
            if visibleTiles().contains(where: { !visiblePending(in: $0).isEmpty }) { scheduleThumbnailFlush() }
        }
    }

    /// The view's track's left edge on the tile grid, in whole device pixels.
    private func stripGridLeft(scale: CGFloat) -> Int {
        let pixels = effVisibleStart * pixelsPerSecond * Double(scale) - stripPhase
        return Int(max(min(pixels, 1e15), -1e15).rounded())
    }

    /// The indices of the tiles the track shows.
    private func visibleTileRange(scale: CGFloat) -> ClosedRange<Int> {
        let left = stripGridLeft(scale: scale)
        let width = max(1, Int((timelineWidth * scale).rounded()))
        let size = Self.stripTilePixels
        func tile(_ pixel: Int) -> Int { pixel >= 0 ? pixel / size : -((-pixel + size - 1) / size) }
        return tile(left)...tile(left + width - 1)
    }

    /// Where a tile's left edge is in the view, in points.
    private func tileOrigin(_ index: Int, scale: CGFloat) -> CGFloat {
        Self.headerWidth + CGFloat(index * Self.stripTilePixels - stripGridLeft(scale: scale)) / scale
    }

    private func visibleTiles() -> [StripTile] {
        guard let scale = stripGeometry?.layout.scale else { return [] }
        return visibleTileRange(scale: scale).compactMap { stripTiles[$0] }
    }

    /// Whether a tile has any of the composition in it (a window never goes
    /// past either end, so a tile that has none is never needed).
    private func tileHasContent(_ index: Int, scale: CGFloat) -> Bool {
        let pixelsPerSecond = self.pixelsPerSecond * Double(scale)
        let start = (Double(index * Self.stripTilePixels) + stripPhase) / pixelsPerSecond
        let end = start + Double(Self.stripTilePixels) / pixelsPerSecond
        return end > 0 && start < totalDuration
    }

    /// Lays the tile grid afresh when the content, the layout or the zoom
    /// changed; renders the tiles the view shows that are missing; asks for
    /// the ones ahead when the window is scrolling.
    private func prepareStrip(layout: LayoutKey) {
        let geometry = StripGeometry(signature: signatures.strip, layout: layout,
                                     windowDuration: effVisibleDuration, trackWidth: timelineWidth)
        let scale = layout.scale
        if forceStripRender || geometry != stripGeometry {
            forceStripRender = false
            for tile in stripTiles.values { recycle(tile.bitmap) }
            stripTiles = [:]
            stripGeometry = geometry
            let pixels = effVisibleStart * pixelsPerSecond * Double(scale)
            stripPhase = pixels - (pixels / Double(scale)).rounded(.down) * Double(scale)
            stripDirection = 0
            lastStripWindowStart = effVisibleStart
        } else if effVisibleStart != lastStripWindowStart {
            stripDirection = effVisibleStart > lastStripWindowStart ? 1 : -1
            lastStripWindowStart = effVisibleStart
        }
        let range = visibleTileRange(scale: scale)
        var rendered = false
        for index in range where stripTiles[index] == nil {
            stripTiles[index] = renderTile(index, layout: layout)
            rendered = true
        }
        // Keep a few tiles either side for a scroll back; let go of the rest.
        for index in stripTiles.keys where index < range.lowerBound - 3 || index > range.upperBound + 3 {
            if let tile = stripTiles.removeValue(forKey: index) { recycle(tile.bitmap) }
        }
        if rendered { requestThumbnails() }
        if stripDirection != 0 { schedulePrefetch() }
    }

    private func recycle(_ bitmap: TimelineBitmap) {
        if spareTileBitmaps.count < 4 { spareTileBitmaps.append(bitmap) }
    }

    /// Renders tile `index` of the grid.
    private func renderTile(_ index: Int, layout: LayoutKey) -> StripTile? {
        let scale = layout.scale
        let pixelsPerSecond = self.pixelsPerSecond * Double(scale)
        let size = CGSize(width: CGFloat(Self.stripTilePixels) / scale, height: bounds.height)
        let bitmap: TimelineBitmap
        if let spare = spareTileBitmaps.firstIndex(where: {
            $0.size == size && $0.scale == scale && $0.colorSpace == layout.colorSpace
        }) {
            bitmap = spareTileBitmaps.remove(at: spare)
        } else {
            spareTileBitmaps.removeAll()
            guard let made = TimelineBitmap(size: size, scale: scale, colorSpace: layout.colorSpace) else { return nil }
            bitmap = made
        }
        let space = TimeSpace(start: (Double(index * Self.stripTilePixels) + stripPhase) / pixelsPerSecond,
                              duration: Double(Self.stripTilePixels) / pixelsPerSecond, minX: 0, width: size.width)
        var thumbnails: [(key: TimelineThumbnailKey, span: ClosedRange<CGFloat>)] = []
        bitmap.draw(opaqueBody: true) { c in
            drawStripContent(in: c, space: space, tiles: &thumbnails)
        }
        stripRenderCount += 1
        return StripTile(index: index, bitmap: bitmap, space: space, thumbnails: thumbnails)
    }

    /// The tiles just past the view, rendered between frames rather than in
    /// the frame that first shows them: one per run-loop turn, two ahead of
    /// the way the window moves and one behind.
    private func schedulePrefetch() {
        guard !prefetchScheduled else { return }
        prefetchScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.prefetchStripTiles() }
        }
    }

    func prefetchStripTiles() {
        prefetchScheduled = false
        guard let geometry = stripGeometry, stripDirection != 0,
              geometry.signature == signatures.strip, geometry.windowDuration == effVisibleDuration,
              geometry.trackWidth == timelineWidth, geometry.layout.size == bounds.size else { return }
        let scale = geometry.layout.scale
        let range = visibleTileRange(scale: scale)
        let wanted = stripDirection > 0
            ? [range.upperBound + 1, range.upperBound + 2, range.lowerBound - 1]
            : [range.lowerBound - 1, range.lowerBound - 2, range.upperBound + 1]
        guard let next = wanted.first(where: { stripTiles[$0] == nil && tileHasContent($0, scale: scale) })
        else { return }
        stripTiles[next] = renderTile(next, layout: geometry.layout)
        requestThumbnails()
        schedulePrefetch()
    }

    /// Asks the loader for every tile's thumbnails: the view's first, left
    /// to right, then the tiles beside it.
    private func requestThumbnails() {
        guard let scale = stripGeometry?.layout.scale else { return }
        let range = visibleTileRange(scale: scale)
        let left = Self.headerWidth, right = max(Self.headerWidth, bounds.width)
        var onScreen: [TimelineThumbnailKey] = []
        var offScreen: [TimelineThumbnailKey] = []
        let ordered = stripTiles.values.sorted {
            let a = range.contains($0.index) ? 0 : 1, b = range.contains($1.index) ? 0 : 1
            return a != b ? a < b : $0.index < $1.index
        }
        for tile in ordered {
            let origin = tileOrigin(tile.index, scale: scale)
            for thumbnail in tile.thumbnails {
                let x0 = origin + thumbnail.span.lowerBound, x1 = origin + thumbnail.span.upperBound
                if x1 > left && x0 < right { onScreen.append(thumbnail.key) } else { offScreen.append(thumbnail.key) }
            }
        }
        thumbnails.request(onScreen + offScreen)
    }

    private func renderSticky(layout: LayoutKey) -> FixedLayer? {
        let bitmap: TimelineBitmap
        if let old = sticky?.bitmap, old.size == bounds.size, old.scale == layout.scale,
           old.colorSpace == layout.colorSpace {
            bitmap = old
        } else {
            sticky = nil
            guard let made = TimelineBitmap(size: bounds.size, scale: layout.scale, colorSpace: layout.colorSpace)
            else { return nil }
            bitmap = made
        }
        bitmap.draw { c in drawStickyContent(in: c) }
        return FixedLayer(bitmap: bitmap, signature: signatures.sticky, layout: layout,
                          window: (effVisibleStart, effVisibleDuration))
    }

    private func renderHeader(layout: LayoutKey) -> FixedLayer? {
        let size = CGSize(width: min(Self.headerWidth, bounds.width), height: bounds.height)
        guard let bitmap = TimelineBitmap(size: size, scale: layout.scale, colorSpace: layout.colorSpace)
        else { return nil }
        bitmap.draw(opaqueBody: true) { c in
            c.setFillColor(style.background.cgColor)
            c.fill(CGRect(origin: .zero, size: size))
            drawRemainderHeader(in: c)
            drawLaneHeaders(in: c)
        }
        return FixedLayer(bitmap: bitmap, signature: signatures.header, layout: layout, window: (0, 0))
    }

    /// The layers into the view, each drawn pixel for pixel; only what the
    /// repaint touches.
    private func blitLayers(into ctx: CGContext) {
        let dirty = ctx.boundingBoxOfClipPath
        ctx.saveGState()
        ctx.interpolationQuality = .none
        if let scale = stripGeometry?.layout.scale {
            ctx.saveGState()
            ctx.clip(to: CGRect(x: Self.headerWidth, y: 0, width: max(0, bounds.width - Self.headerWidth),
                                height: bounds.height))
            for index in visibleTileRange(scale: scale) {
                guard let tile = stripTiles[index], let image = tile.bitmap.image else { continue }
                let rect = CGRect(x: tileOrigin(index, scale: scale), y: 0, width: tile.bitmap.size.width,
                                  height: bounds.height)
                if rect.intersects(dirty) { ctx.draw(image, in: rect) }
            }
            ctx.restoreGState()
        }
        if let image = sticky?.bitmap.image {
            ctx.draw(image, in: bounds)
        }
        if let header, let image = header.bitmap.image, dirty.minX < header.bitmap.size.width {
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: header.bitmap.size.width, height: bounds.height))
        }
        ctx.restoreGState()
    }

    // MARK: Thumbnails landing

    private func thumbnailLanded(_ key: TimelineThumbnailKey) {
        var due = false
        for tile in stripTiles.values where tile.thumbnailSpans[key] != nil {
            tile.pending.insert(key)
            due = due || !visiblePending(in: tile).isEmpty
        }
        if due { scheduleThumbnailFlush() }
    }

    /// The pending thumbnails of `tile` that are on screen.
    private func visiblePending(in tile: StripTile) -> [TimelineThumbnailKey] {
        guard !tile.pending.isEmpty, let scale = stripGeometry?.layout.scale else { return [] }
        let origin = tileOrigin(tile.index, scale: scale)
        let left = Self.headerWidth, right = max(Self.headerWidth, bounds.width)
        return tile.pending.filter { key in
            guard let span = tile.thumbnailSpans[key] else { return false }
            return origin + span.upperBound > left && origin + span.lowerBound < right
        }
    }

    /// Coalesces landings: one redraw of the visible tiles at most every
    /// `thumbnailFlushInterval`.
    private func scheduleThumbnailFlush() {
        guard !thumbnailFlushScheduled else { return }
        thumbnailFlushScheduled = true
        let wait = max(0, lastThumbnailFlush + Self.thumbnailFlushInterval - CFAbsoluteTimeGetCurrent())
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            MainActor.assumeIsolated { self?.flushThumbnails() }
        }
    }

    /// Redraws the picture lane of each tile on screen where thumbnails have
    /// landed since it was drawn. Tiles off screen wait until they scroll in.
    func flushThumbnails() {
        thumbnailFlushScheduled = false
        lastThumbnailFlush = CFAbsoluteTimeGetCurrent()
        var redrew = false
        for tile in visibleTiles() where !visiblePending(in: tile).isEmpty {
            guard tile.bitmap.image != nil else { continue }
            let lane = track(.picture, in: tile.space)
            guard !lane.isNull, lane.height > 0 else { continue }
            tile.bitmap.draw(in: lane, opaqueBody: true) { c in
                drawPictureLaneBase(in: c, space: tile.space)
            }
            tile.pending.removeAll()
            redrew = true
        }
        if redrew { setNeedsDisplay(laneRect(.picture)) }
    }

    // MARK: Strip content (time-linear)

    /// Everything that only moves with time, across `space`. Returns the
    /// ruler's labels as drawn; collects the thumbnail tiles.
    private func drawStripContent(in c: CGContext, space: TimeSpace,
                                  tiles: inout [(key: TimelineThumbnailKey, span: ClosedRange<CGFloat>)]) {
        let full = CGRect(x: space.minX, y: 0, width: space.width, height: bounds.height)
        c.setFillColor(style.background.cgColor)
        c.fill(full)
        for lane in activeLanes where lane != .ruler {
            TimelineLaneTrack.draw(in: c, rect: track(lane, in: space), style: style)
        }
        drawRemainderTrack(in: c, space: space)
        drawReelBoundaries(in: c, space: space)
        drawRuler(in: c, space: space)
        c.saveGState()
        c.clip(to: full)
        tiles += drawPictureClips(in: c, space: space)
        drawSoundClips(in: c, space: space)
        c.restoreGState()
    }

    /// The picture lane's part of the strip on its own, for a thumbnail
    /// redraw clipped to it.
    private func drawPictureLaneBase(in c: CGContext, space: TimeSpace) {
        let full = CGRect(x: space.minX, y: 0, width: space.width, height: bounds.height)
        c.setFillColor(style.background.cgColor)
        c.fill(c.boundingBoxOfClipPath)
        TimelineLaneTrack.draw(in: c, rect: track(.picture, in: space), style: style)
        drawReelBoundaries(in: c, space: space)
        c.saveGState()
        c.clip(to: full)
        _ = drawPictureClips(in: c, space: space)
        c.restoreGState()
    }

    /// Below the lanes when the view is taller than they are: the track
    /// carries on, so there is no dead strip.
    private func drawRemainderTrack(in c: CGContext, space: TimeSpace) {
        let y = lanesBottom
        guard y < bounds.height else { return }
        c.setFillColor(style.laneTrack.cgColor)
        c.fill(CGRect(x: space.minX, y: y, width: max(0, space.width), height: bounds.height - y))
    }

    /// The header column below the lanes, and its hairline.
    private func drawRemainderHeader(in c: CGContext) {
        let y = lanesBottom
        guard y < bounds.height else { return }
        let height = bounds.height - y
        c.setFillColor(style.laneHeaderBackground.cgColor)
        c.fill(CGRect(x: 0, y: y, width: Self.headerWidth, height: height))
        c.setFillColor(style.hairline.cgColor)
        c.fill(CGRect(x: Self.headerWidth - 1, y: y, width: 1, height: height))
    }

    /// A faint line down every lane at each reel start, so a channel row or a
    /// cue can be read against the reel it belongs to.
    private func drawReelBoundaries(in c: CGContext, space: TimeSpace) {
        let top = track(.reels, in: space).minY
        let bottom = lanesBottom
        guard bottom > top else { return }
        c.saveGState()
        c.clip(to: CGRect(x: space.minX, y: top, width: max(0, space.width), height: bottom - top))
        c.setFillColor(style.reelBoundary.cgColor)
        for r in reelRanges().dropFirst() {
            let x = TimelineDrawing.snap(space.x(r.start), in: c)
            c.fill(CGRect(x: x - 0.5, y: top, width: 1, height: bottom - top))
        }
        c.restoreGState()
    }

    /// x of a span clamped to `space` (a little past each edge, so rounded
    /// corners and seams stay out of sight) — in the view's space, a band
    /// scrolled half out of view keeps its badge and its label on screen.
    private func visibleSpan(_ start: Double, _ end: Double, in space: TimeSpace) -> (x0: CGFloat, x1: CGFloat)? {
        let x0 = max(space.minX - 4, space.x(start))
        let x1 = min(space.maxX + 4, space.x(end))
        return x1 > x0 ? (x0, x1) : nil
    }

    private func visibleSpan(_ start: Double, _ end: Double) -> (x0: CGFloat, x1: CGFloat)? {
        visibleSpan(start, end, in: viewSpace)
    }

    // MARK: Ruler

    /// The ruler: composition timecode on whole multiples of a readable
    /// interval, each label at least a label-gap after the one before.
    private func drawRuler(in c: CGContext, space: TimeSpace) {
        let rect = track(.ruler, in: space)
        guard rect.width > 1 else { return }
        let interval = TimelineRuler.interval(secondsPerPoint: effVisibleDuration / Double(timelineWidth),
                                              framesPerSecond: editRate)
        let rate = editRate
        let ticks = TimelineRuler.ticks(visibleStart: space.start, visibleEnd: space.end, in: rect,
                                        interval: interval) {
            reelTimelineTimecode($0, editRate: rate)
        }
        TimelineRuler.draw(in: c, rect: rect, ticks: ticks, hiding: nil, style: style)
    }

    // MARK: Sticky content (clamped to the view)

    private func drawStickyContent(in c: CGContext) {
        c.saveGState()
        c.clip(to: CGRect(x: Self.headerWidth, y: 0, width: max(0, bounds.width - Self.headerWidth),
                          height: bounds.height))
        drawReelsLane(in: c)
        drawPictureLabels(in: c)
        drawSoundEmptySlots(in: c)
        drawSoundLabels(in: c)
        drawSoundStatus(in: c)
        drawSubtitleLane(in: c)
        drawMarkersLane(in: c)
        c.restoreGState()
    }

    // MARK: Reels lane

    private func drawReelsLane(in c: CGContext) {
        let lane = track(.reels)
        for (i, r) in reelRanges().enumerated() {
            guard let span = visibleSpan(r.start, r.end) else { continue }
            // The hue is the REEL's (the ramp AlphaSUB shares), not an essence
            // colour: the lanes below already carry picture/sound/subtitle.
            TimelineReelBand.draw(in: c, frame: TimelineReelBand.frame(startX: span.x0, endX: span.x1, lane: lane),
                                  badge: "R\(i + 1)",
                                  // The reel's LENGTH, and said to be: where it
                                  // starts is the ruler's business.
                                  caption: String(localized: "DUR", comment: "Reel band on the timeline: caption before the reel's duration, as short as the language allows"),
                                  text: reelTimelineTimecode(r.end - r.start, editRate: editRate),
                                  color: Theme.NS.reel(i), isSelected: selection.contains(i),
                                  emphasised: differentiateWithoutColor, style: style)
        }
    }

    /// The reel band's rectangle in VIEW coordinates (unflipped), for the
    /// hover lift drawn per frame over the cache.
    private func reelBandRect(_ index: Int) -> CGRect? {
        let ranges = reelRanges()
        guard ranges.indices.contains(index), let span = visibleSpan(ranges[index].start, ranges[index].end)
        else { return nil }
        let lane = laneRect(.reels)
        return CGRect(x: span.x0 + 1, y: lane.minY + 3, width: max(1, span.x1 - span.x0 - 2),
                      height: max(0, lane.height - 6))
    }

    // MARK: Picture lane

    /// The clips' bodies and thumbnails (strip). Returns the tiles drawn.
    private func drawPictureClips(in c: CGContext, space: TimeSpace)
        -> [(key: TimelineThumbnailKey, span: ClosedRange<CGFloat>)] {
        guard let comp = composition else { return [] }
        let lane = track(.picture, in: space)
        var tiles: [(key: TimelineThumbnailKey, span: ClosedRange<CGFloat>)] = []
        for (i, r) in reelRanges().enumerated() where comp.reels.indices.contains(i) {
            guard comp.reels[i].picture != nil, let span = visibleSpan(r.start, r.end, in: space) else { continue }
            let frame = TimelineClip.frame(startX: span.x0, endX: span.x1, lane: lane)
            guard c.boundingBoxOfClipPath.intersects(frame) else { continue }
            TimelineClip.draw(in: c, frame: frame, fill: style.picturePlaceholder, bar: style.picture,
                              outline: .black) { area in
                tiles += self.drawThumbnails(in: c, area: area, reel: comp.reels[i], range: r, space: space)
            }
        }
        return tiles
    }

    /// Each clip's label and each empty slot (sticky: clamped to the view).
    private func drawPictureLabels(in c: CGContext) {
        guard let comp = composition else { return }
        let lane = track(.picture)
        for (i, r) in reelRanges().enumerated() where comp.reels.indices.contains(i) {
            guard let span = visibleSpan(r.start, r.end) else { continue }
            let frame = TimelineClip.frame(startX: span.x0, endX: span.x1, lane: lane)
            guard let picture = comp.reels[i].picture else {
                TimelineLaneTrack.drawEmpty(in: c, rect: frame, emphasised: differentiateWithoutColor, style: style)
                continue
            }
            TimelineClip.drawLabel(in: c, frame: frame,
                                   label: clipLabel(essence(.picture, reel: i)?.name ?? Self.shortID(picture.uuid),
                                                    reel: r),
                                   background: style.picture, ink: style.pictureInk, style: style)
        }
    }

    // MARK: Essences (#30)

    /// What `slot` of reel `index` holds, as the Bin names it — nil when the
    /// host gave no essences, or not one per reel.
    private func essence(_ slot: DCPEssenceSlot, reel index: Int) -> DCPReelEssence? {
        guard let c = composition, reelEssences.count == c.reels.count,
              reelEssences.indices.contains(index) else { return nil }
        return reelEssences[index][slot]
    }

    /// The essence lane under `pt`.
    private func essenceSlot(at pt: NSPoint) -> DCPEssenceSlot? {
        if laneRect(.picture).contains(pt) { return .picture }
        if laneRect(.sound).contains(pt) { return .sound }
        if laneRect(.subtitle).contains(pt) { return .subtitle }
        return nil
    }

    /// The essence on the clip under `pt`, if there is one.
    private func essence(at pt: NSPoint) -> DCPReelEssence? {
        guard pt.x >= Self.headerWidth, totalDuration > 1e-6, let slot = essenceSlot(at: pt),
              let reel = hitTestReel(pt) else { return nil }
        return essence(slot, reel: reel)
    }

    /// Tell the host which Bin row is under the pointer, on a change only.
    private func reportHoveredEssence(_ id: UUID?) {
        guard id != reportedHoverEssence else { return }
        reportedHoverEssence = id
        onHoverEssence?(id)
    }

    /// A name cut to fit the clip of reel range `r`: its WHOLE width, from
    /// its length and the zoom, so scrolling (the follow, every frame while
    /// playing) never refits it. The label tag's text room is the clip less
    /// the gaps (1 pt either side) and the tag's 6 pt either side. Where only
    /// part of the clip is on screen, the drawing cuts the label there.
    private func clipLabel(_ name: String, reel r: (start: Double, end: Double)) -> TimelineFittedLabel {
        let duration = effVisibleDuration
        guard duration > 1e-9 else { return .empty }
        let clipWidth = CGFloat((r.end - r.start) / duration) * timelineWidth
        return labelFitter.fit(name, width: clipWidth - 14)
    }

    /// The fitter, for the tests that count its work.
    var labelFitterForTests: TimelineLabelFitter { labelFitter }

    /// "11111111": how a track file is named on a timeline.
    static func shortID(_ uuid: UUID) -> String {
        String(uuid.uuidString.lowercased().prefix(8))
    }

    /// The picture's aspect ratio as the CPL states it ("1998 1080",
    /// "1.85"), 1.85 when it does not say.
    static func aspect(_ raw: String?) -> CGFloat {
        guard let raw else { return 1.85 }
        let parts = raw.split(separator: " ").compactMap { Double($0) }
        if parts.count == 2, parts[1] > 0 { return CGFloat(parts[0] / parts[1]) }
        if parts.count == 1, parts[0] > 0.5 { return CGFloat(parts[0]) }
        return 1.85
    }

    /// Whether the timeline may try to decode thumbnails from this picture:
    /// never an encrypted track (a key id on the ref, or the pool says so),
    /// never a linked video, never a file it cannot read.
    private func canShowThumbnails(of reel: DCPReel) -> String? {
        guard let picture = reel.picture, picture.keyID == nil, reel.pictureSourceID == nil,
              let path = picture.filePath, !encryptedPicturePaths.contains(path),
              thumbnails.canDecode(path: path) else { return nil }
        return path
    }

    /// Thumbnails across a picture clip, a film strip of tiles on a grid that
    /// starts at the reel's first frame. Returns the frames the tiles want
    /// and where they are, for the loader. A track the timeline cannot decode
    /// cheaply (encrypted, a linked video, no decoder) leaves the clip a
    /// clean block. Tiles outside the clip region are not drawn.
    private func drawThumbnails(in c: CGContext, area: CGRect, reel: DCPReel, range r: (start: Double, end: Double),
                                space: TimeSpace) -> [(key: TimelineThumbnailKey, span: ClosedRange<CGFloat>)] {
        guard let picture = reel.picture, area.height >= 8, let path = canShowThumbnails(of: reel) else { return [] }
        let tileWidth = max(16, (area.height * Self.aspect(picture.aspectRaw)).rounded())
        let reelX = space.x(r.start)
        let reelEndX = space.x(r.end)
        let pps = CGFloat(pixelsPerSecond)
        guard pps > 0 else { return [] }
        let tileSeconds = Double(tileWidth / pps)
        let duration = max(1, reel.durationEditUnits)
        let tileFrames = max(1, Int((tileSeconds * editRate).rounded()))
        let firstTile = max(0, Int(((area.minX - reelX) / tileWidth).rounded(.down)))
        let drawable = c.boundingBoxOfClipPath
        let range = picture.entryPoint...(picture.entryPoint + duration - 1)
        var tiles: [(key: TimelineThumbnailKey, span: ClosedRange<CGFloat>)] = []
        var k = firstTile
        while true {
            let left = reelX + CGFloat(k) * tileWidth
            guard left < min(reelEndX, area.maxX), tiles.count < 400 else { break }
            let local = min(duration - 1, Int((Double(k) * tileSeconds * editRate).rounded()))
            let key = TimelineThumbnailKey(path: path, frame: picture.entryPoint + local)
            let rect = CGRect(x: left, y: area.minY, width: tileWidth, height: area.height)
            tiles.append((key, rect.minX...rect.maxX))
            if rect.intersects(drawable) {
                if let image = thumbnails.nearestImage(to: key, in: range, maxDistance: tileFrames * 2) {
                    Self.drawImage(image, in: rect, context: c)
                }
                // A hairline between tiles, as a film strip.
                c.setFillColor(NSColor.black.withAlphaComponent(0.55).cgColor)
                c.fill(CGRect(x: rect.maxX - 1, y: rect.minY, width: 1, height: rect.height))
            }
            k += 1
        }
        return tiles
    }

    /// An image filling `rect` (cropped to keep its aspect), right side up in
    /// a flipped context.
    private static func drawImage(_ image: CGImage, in rect: CGRect, context: CGContext) {
        let imageAspect = CGFloat(image.width) / CGFloat(max(1, image.height))
        var target = rect
        if rect.width / max(1, rect.height) > imageAspect {
            let height = rect.width / imageAspect
            target = CGRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height)
        } else {
            let width = rect.height * imageAspect
            target = CGRect(x: rect.midX - width / 2, y: rect.minY, width: width, height: rect.height)
        }
        context.saveGState()
        context.clip(to: rect)
        context.interpolationQuality = .high
        context.translateBy(x: target.minX, y: target.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: target.size))
        context.restoreGState()
    }

    // MARK: Sound lane
    //
    // Collapsed, SOUND is one row per reel: the loudest channel's peak and
    // RMS per column, so the lane says where the sound is at a glance.
    // Expanded (1.1.0), one row per channel — the only way to see that the
    // centre carries the dialogue, that the LFE is nearly empty, or that a
    // surround was never filled. Drawn like a professional editor draws
    // audio (TimelineWaveform.swift): crisp, one column per device pixel,
    // peak and RMS in two tones, linear, on a neutral well.

    /// The channel rows of the expanded lane, flipped: the same rows as the
    /// channel names in its header.
    private func soundChannelRows(lane: CGRect, channels: Int) -> [CGRect] {
        (0..<channels).map { channel in
            CGRect(x: lane.minX, y: lane.minY + 2 + CGFloat(channel) * soundChannelRowHeight,
                   width: lane.width, height: soundChannelRowHeight)
        }
    }

    /// A reel's sound clip on the lane, clamped to `space`.
    private func soundClipRect(_ r: (start: Double, end: Double), lane: CGRect, space: TimeSpace) -> CGRect? {
        guard let span = visibleSpan(r.start, r.end, in: space) else { return nil }
        return CGRect(x: span.x0 + 1, y: lane.minY, width: max(1, span.x1 - span.x0 - 2),
                      height: max(0, lane.height - 1))
    }

    /// The clips with sound and their waveforms (strip).
    private func drawSoundClips(in c: CGContext, space: TimeSpace) {
        guard let comp = composition else { return }
        let lane = track(.sound, in: space)
        let scale = TimelineDrawing.backingScale(of: c)
        let secondsPerColumn = effVisibleDuration / (Double(timelineWidth) * Double(scale))
        let rows: [(rect: CGRect, lane: WaveformLane)]
        if let channels = expandedSoundChannelCount {
            rows = soundChannelRows(lane: lane, channels: channels).enumerated().map { ($1, .channel($0)) }
        } else {
            rows = [(CGRect(x: lane.minX, y: lane.minY + 2 + TimelineClip.barHeight, width: lane.width,
                            height: max(0, lane.height - 5 - TimelineClip.barHeight)), .loudest)]
        }
        for (i, r) in reelRanges().enumerated() where comp.reels.indices.contains(i) {
            guard comp.reels[i].sound != nil, let clip = soundClipRect(r, lane: lane, space: space) else { continue }
            c.saveGState()
            c.clip(to: clip)
            c.setFillColor(style.soundClipFill.cgColor)
            c.fill(clip)
            // The lane's colour along the clip's top, as on the picture lane.
            c.setFillColor(style.sound.cgColor)
            c.fill(CGRect(x: clip.minX, y: clip.minY, width: clip.width, height: TimelineClip.barHeight))
            for (index, row) in rows.enumerated() {
                let visible = row.rect.intersection(clip)
                guard !visible.isNull, visible.width > 0, visible.height > 1 else { continue }
                var grid = WaveformGrid.make(for: visible, in: c)
                // Between channel rows, the row's first pixel row is the
                // separator.
                if index > 0, grid.rows > 2 {
                    let pixel = 1 / grid.scale
                    grid = WaveformGrid(rect: CGRect(x: grid.rect.minX, y: grid.rect.minY + pixel,
                                                     width: grid.rect.width, height: grid.rect.height - pixel),
                                        scale: grid.scale, columns: grid.columns, rows: grid.rows - 1)
                    c.saveGState()
                    c.setShouldAntialias(false)
                    c.setFillColor(style.hairline.cgColor)
                    c.fill(CGRect(x: grid.rect.minX, y: grid.rect.minY - pixel, width: grid.rect.width, height: pixel))
                    c.restoreGState()
                }
                TimelineWaveform.drawRow(in: c, grid: grid, windowStart: space.time(grid.rect.minX),
                                         secondsPerColumn: secondsPerColumn, reader: waveformReader, lane: row.lane,
                                         appearance: style.soundWaveform, gain: waveformGain,
                                         timelineDuration: totalDuration)
            }
            c.restoreGState()
        }
    }

    /// The reels without sound: an empty slot (sticky: clamped to the view).
    private func drawSoundEmptySlots(in c: CGContext) {
        guard let comp = composition else { return }
        let lane = track(.sound)
        for (i, r) in reelRanges().enumerated() where comp.reels.indices.contains(i) && comp.reels[i].sound == nil {
            guard let clip = soundClipRect(r, lane: lane, space: viewSpace) else { continue }
            TimelineLaneTrack.drawEmpty(in: c, rect: clip.insetBy(dx: 0, dy: 2),
                                        emphasised: differentiateWithoutColor, style: style)
        }
    }

    /// Each sound clip's name in a tag at its top-left, as the picture
    /// clips have (sticky: clamped to the view). Where the first visible tag
    /// ends is kept, so the analysis note starts after it.
    private func drawSoundLabels(in c: CGContext) {
        firstSoundLabelMaxX = nil
        guard let comp = composition else { return }
        let lane = track(.sound)
        for (i, r) in reelRanges().enumerated() where comp.reels.indices.contains(i) {
            guard let sound = comp.reels[i].sound, let clip = soundClipRect(r, lane: lane, space: viewSpace)
            else { continue }
            let label = clipLabel(essence(.sound, reel: i)?.name ?? Self.shortID(sound.uuid), reel: r)
            TimelineClip.drawLabel(in: c, frame: clip, label: label, background: style.sound, ink: style.reelInk,
                                   style: style)
            if firstSoundLabelMaxX == nil, !label.text.isEmpty, clip.width >= 24 {
                firstSoundLabelMaxX = clip.minX + min(label.width + 12, clip.width)
            }
        }
    }
    private var firstSoundLabelMaxX: CGFloat?

    /// What the sound lane says while it has no waveform: the analysis's
    /// progress, or why it failed. Nil once the peaks are in, or when there
    /// is no sound to analyse.
    var soundStatusText: String? {
        guard waveformPeaks == nil, composition?.reels.contains(where: { $0.sound != nil }) == true else { return nil }
        if let failure = soundAnalysis.failure, !failure.isEmpty {
            return String(localized: "No waveform: \(failure)")
        }
        guard soundAnalysis.isAnalysing else { return nil }
        let fraction = min(1, max(0, soundAnalysis.progress.isFinite ? soundAnalysis.progress : 0))
        let percent = fraction.formatted(.percent.precision(.fractionLength(0)))
        return String(localized: "Analysing sound… \(percent)")
    }

    /// The status note at the start of the visible lane, on a plate of the
    /// clip's colour so the zero line does not run through it. The channel
    /// rows and their zero lines are drawn as usual around it.
    private func drawSoundStatus(in c: CGContext) {
        guard let text = soundStatusText else { return }
        let lane = track(.sound)
        guard !lane.isNull, lane.height > 6 else { return }
        let font = style.laneDetailFont
        let rowHeight = expandedSoundChannelCount != nil
            ? soundChannelRowHeight : max(0, lane.height - 5 - TimelineClip.barHeight)
        let rowTop = lane.minY + 2 + (expandedSoundChannelCount != nil ? 0 : TimelineClip.barHeight)
        let size = TimelineDrawing.size(of: text, font: font)
        let width = min(size.width + 12, max(0, lane.width - 16))
        let height = min(max(rowHeight, 1), TimelineDrawing.lineHeight(font) + 2)
        guard width > 24 else { return }
        // After the first clip's name tag, not under it.
        let left = max(lane.minX + 8, (firstSoundLabelMaxX ?? 0) + 6)
        let plate = CGRect(x: left, y: (rowTop + (rowHeight - height) / 2).rounded(.down),
                           width: min(width, max(0, lane.maxX - 8 - left)), height: height)
        guard plate.width > 24 else { return }
        c.addPath(CGPath(roundedRect: plate, cornerWidth: 2, cornerHeight: 2, transform: nil))
        c.setFillColor(style.soundClipFill.cgColor)
        c.fillPath()
        TimelineDrawing.drawTruncated(text, in: plate.insetBy(dx: 6, dy: 0), font: font,
                                      color: soundAnalysis.failure != nil ? style.laneName : style.laneDetail,
                                      in: c)
    }

    // MARK: Subtitle lane

    /// Cue-level preview of where the subtitles are. With the host's cue spans
    /// (`cuesForTimeline`), one block per cue at its real time position, with
    /// its text when it is wide enough to read and a tick when it is not.
    /// Without cue data, the per-reel presence or the empty slot — the only
    /// thing knowable without parsing the timed text.
    private func drawSubtitleLane(in c: CGContext) {
        let lane = track(.subtitle)
        guard !cuesForTimeline.isEmpty else {
            guard let comp = composition else { return }
            for (i, r) in reelRanges().enumerated() where comp.reels.indices.contains(i) {
                guard let span = visibleSpan(r.start, r.end) else { continue }
                let frame = TimelineClip.frame(startX: span.x0, endX: span.x1, lane: lane)
                guard let subtitle = comp.reels[i].subtitle else {
                    TimelineLaneTrack.drawEmpty(in: c, rect: frame, emphasised: differentiateWithoutColor,
                                                style: style)
                    continue
                }
                let tone = TimelineDrawing.token(style.subtitle)
                TimelineClip.draw(in: c, frame: frame,
                                  fill: tone.mixed(0.22, over: TimelineDrawing.token(style.laneTrack)).nsColor,
                                  bar: style.subtitle)
                TimelineClip.drawLabel(in: c, frame: frame,
                                       label: clipLabel(essence(.subtitle, reel: i)?.name ?? Self.shortID(subtitle.uuid),
                                                        reel: r),
                                       background: style.subtitle, ink: style.reelInk, style: style)
            }
            return
        }
        let texts = cueTextsForTimeline.count == cuesForTimeline.count ? cueTextsForTimeline : nil
        // The mapping and the edges once, not per cue: a feature has
        // hundreds of cues and only a few are in view.
        let space = viewSpace
        let right = bounds.width
        for (index, cue) in cuesForTimeline.enumerated() where cue.end > cue.start {
            var x0 = space.x(cue.start)
            var x1 = space.x(cue.end)
            guard x1 >= Self.headerWidth, x0 <= right else { continue }
            // Clamped to the track so a cue scrolled half out of view keeps
            // its text readable.
            x0 = max(Self.headerWidth, x0)
            x1 = min(right, x1)
            TimelineCueBlock.draw(in: c, frame: TimelineCueBlock.frame(startX: x0, endX: x1, lane: lane),
                                  text: texts?[index], color: style.subtitle, style: style)
        }
    }

    // MARK: Markers lane

    private func drawMarkersLane(in c: CGContext) {
        guard allowsMarkers else { return }
        let lane = track(.markers)
        let space = viewSpace
        for item in markerItems() {
            let x = space.x(item.time)
            guard x >= Self.headerWidth - 10, x <= bounds.width + 10 else { continue }
            TimelineMarkerFlag.draw(in: c, x: x, lane: lane, label: item.label,
                                    side: TimelineMarkerFlag.side(x: x, label: item.label, lane: lane, style: style),
                                    color: style.marker, style: style)
        }
    }

    // MARK: Lane headers (fixed at the left: a stripe in the lane's colour and
    // its name — colour is never the only signal)

    /// The lane names are the catalog's own words for these things, uppercased
    /// — as literals they stayed REELS / PICTURE / SOUND in every language.
    private func headerName(_ lane: Lane) -> String? {
        switch lane {
        case .ruler: return nil
        case .reels: return String(localized: "Reels")
        case .picture: return String(localized: "Picture")
        case .sound: return String(localized: "Sound")
        case .subtitle: return String(localized: "Subtitle")
        case .markers: return String(localized: "Markers")
        }
    }

    private func headerStripe(_ lane: Lane) -> NSColor {
        switch lane {
        case .ruler, .reels: return ThemeColor(hex: 0x777777).nsColor
        case .picture: return style.picture
        case .sound: return style.sound
        case .subtitle: return style.subtitle
        case .markers: return style.marker
        }
    }

    /// Whether a lane has nothing in it: its name is drawn dim.
    private func headerIsDimmed(_ lane: Lane) -> Bool {
        guard let comp = composition else { return true }
        switch lane {
        case .ruler, .reels: return false
        case .picture: return !comp.reels.contains { $0.picture != nil }
        case .sound: return !comp.reels.contains { $0.sound != nil }
        case .subtitle: return cuesForTimeline.isEmpty && !comp.reels.contains { $0.subtitle != nil }
        case .markers: return markerSets.values.allSatisfy(\.isEmpty)
        }
    }

    private func drawLaneHeaders(in c: CGContext) {
        // The ruler's corner: blank, its hairlines continuing the grid.
        let corner = header(.ruler)
        c.setFillColor(style.laneHeaderBackground.cgColor)
        c.fill(corner)
        c.setFillColor(style.hairline.cgColor)
        c.fill(CGRect(x: corner.minX, y: corner.maxY - 1, width: corner.width, height: 1))
        c.fill(CGRect(x: corner.maxX - 1, y: corner.minY, width: 1, height: corner.height))

        for lane in activeLanes {
            guard let name = headerName(lane) else { continue }
            let rect = header(lane)
            TimelineLaneHeader.drawBackground(in: c, rect: rect, stripe: headerStripe(lane), style: style)
            c.saveGState()
            c.clip(to: rect)
            let colour = headerIsDimmed(lane) ? style.laneDetail : style.laneName
            var nameLeft = rect.minX + TimelineLaneHeader.padding
            if lane == .sound, soundCanExpand {
                // The SOUND header is a disclosure: the triangle says it opens.
                let rowHeight = expandedSoundChannelCount != nil ? min(rect.height, soundChannelRowHeight + 2) : rect.height
                let row = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rowHeight)
                TimelineLaneHeader.drawDisclosure(in: c, rect: CGRect(x: rect.minX + 5, y: row.minY, width: 8,
                                                                     height: row.height),
                                                  isOpen: soundExpanded, color: style.laneDetail)
                nameLeft = rect.minX + 15
            }
            if lane == .sound, let channels = expandedSoundChannelCount {
                drawSoundHeaderRows(in: c, rect: rect, channels: channels, name: name, nameLeft: nameLeft,
                                    color: colour)
            } else {
                TimelineLaneHeader.drawName(name, in: CGRect(x: nameLeft, y: rect.minY,
                                                             width: max(0, rect.maxX - 5 - nameLeft),
                                                             height: rect.height - 1),
                                            color: colour, style: style, context: c)
            }
            c.restoreGState()
        }
    }

    /// Expanded SOUND: the lane's name on the first row and each channel's
    /// name at the trailing edge of its row, aligned to the waveforms.
    private func drawSoundHeaderRows(in c: CGContext, rect: CGRect, channels: Int, name: String,
                                     nameLeft: CGFloat, color: NSColor) {
        let names = DCPSoundConfiguration.canonicalSlots[Self.soundGroupKey(channels: channels) ?? ""] ?? []
        let rows = soundChannelRows(lane: rect, channels: channels)
        let font = style.channelFont
        let showsChannels = soundChannelRowHeight >= TimelineDrawing.lineHeight(font) - 1
        for (channel, row) in rows.enumerated() {
            var right = rect.maxX - 6
            if showsChannels {
                // A name where the layout gives one, a number where it does
                // not — a DCP's slots past the soundfield group are HI, VI-N
                // and sync, and a wrong name there is worse than no name.
                let label = channel < names.count ? names[channel] : "\(channel + 1)"
                let size = TimelineDrawing.size(of: label, font: font)
                let origin = CGPoint(x: rect.maxX - 6 - size.width,
                                     y: TimelineDrawing.textTop(centredOn: row.midY, font: font))
                TimelineDrawing.draw(label, at: origin, font: font, color: style.laneDetail, in: c)
                right = origin.x - 4
            }
            if channel == 0 {
                TimelineLaneHeader.drawName(name, in: CGRect(x: nameLeft, y: row.minY,
                                                             width: max(0, right - nameLeft),
                                                             height: max(row.height, 14)),
                                            color: color, style: style, context: c)
            }
        }
    }

    /// Soundfield-group key for a channel count, or nil when the count has no
    /// conventional layout.
    private static func soundGroupKey(channels: Int) -> String? {
        switch channels {
        case 1: return "10"
        case 2: return "20"
        case 6: return "51"
        case 7: return "61"
        case 8: return "71"
        default: return nil
        }
    }

    // MARK: Transient per-frame feedback (not cached; view coordinates)

    private var accentNS: NSColor { style.accent.nsColor }

    /// What the tag of a slip in flight reads: "+3", "−2", "0".
    static func soundSlipLabel(_ frames: Int) -> String {
        frames > 0 ? "+\(frames)" : frames < 0 ? "−\(-frames)" : "0"
    }

    private func drawTransient(ctx: CGContext) {
        // Razor cut guide: a thin vertical line under the pointer while the
        // razor is armed, so the cut point is visible before committing.
        if let gx = razorGuideX {
            ctx.saveGState()
            ctx.clip(to: CGRect(x: Self.headerWidth, y: 0,
                                width: bounds.width - Self.headerWidth, height: bounds.height))
            ctx.setStrokeColor(style.playhead.withAlphaComponent(0.8).cgColor)
            ctx.setLineWidth(1)
            ctx.setLineDash(phase: 0, lengths: [3, 2])
            ctx.move(to: CGPoint(x: gx, y: 0))
            ctx.addLine(to: CGPoint(x: gx, y: bounds.height))
            ctx.strokePath()
            ctx.restoreGState()
        }

        // A sound slip in flight: how many frames, by the pointer's reel.
        if case .soundSlip(let reels, _)? = dragging, let first = reels.first {
            let ranges = reelRanges()
            if ranges.indices.contains(first) {
                let lane = laneRect(.sound)
                let text = NSAttributedString(
                    string: Self.soundSlipLabel(soundSlipFrames),
                    attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
                                 .foregroundColor: NSColor.white])
                let size = text.size()
                let x = max(Self.headerWidth + 4, xForTime(ranges[first].start) + 4)
                let box = CGRect(x: x, y: lane.midY - size.height / 2 - 2, width: size.width + 10, height: size.height + 4)
                ctx.setFillColor(accentNS.withAlphaComponent(0.9).cgColor)
                ctx.addPath(CGPath(roundedRect: box, cornerWidth: 3, cornerHeight: 3, transform: nil))
                ctx.fillPath()
                text.draw(at: NSPoint(x: box.minX + 5, y: box.minY + 2))
            }
        }

        // Snap tick: a short accent line in the ruler where the drag snapped.
        if let t = transientSnapTime {
            let x = xForTime(t)
            let lane = laneRect(.ruler)
            ctx.setStrokeColor(accentNS.cgColor)
            ctx.setLineWidth(1.5)
            ctx.move(to: CGPoint(x: x, y: lane.minY))
            ctx.addLine(to: CGPoint(x: x, y: lane.minY + 8))
            ctx.strokePath()
        }

        // Hover: a subtle lift on the reel band under the cursor. Never while
        // a drag is in flight — the drag feedback owns the frame.
        if dragging == nil, let hovered = hoveredReel, let rect = reelBandRect(hovered) {
            ctx.saveGState()
            ctx.clip(to: CGRect(x: Self.headerWidth, y: 0, width: bounds.width - Self.headerWidth,
                                height: bounds.height))
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.07).cgColor)
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 2, cornerHeight: 2, transform: nil))
            ctx.fillPath()
            ctx.restoreGState()
        }

        // Pool-asset drop target: the reel segment that would take the asset,
        // in the lane being aimed at. Only ever drawn for an accepted drop.
        if let target = dropTarget {
            let lane = laneRect(target.lane)
            let ranges = reelRanges()
            let rect: CGRect
            if ranges.indices.contains(target.reelIndex) {
                let r = ranges[target.reelIndex]
                let x0 = max(Self.headerWidth, xForTime(r.start))
                let x1 = min(bounds.width, xForTime(r.end))
                rect = CGRect(x: x0 + 1, y: lane.minY + 3,
                              width: max(0, x1 - x0 - 2), height: lane.height - 6)
            } else {
                // "Append" aim (past the last reel): a stub right of the end.
                let x0 = max(Self.headerWidth, xForTime(ranges.last?.end ?? 0))
                rect = CGRect(x: x0 + 2, y: lane.minY + 3,
                              width: 28, height: lane.height - 6)
            }
            let path = CGPath(roundedRect: rect, cornerWidth: 3, cornerHeight: 3, transform: nil)
            ctx.setFillColor(accentNS.withAlphaComponent(0.25).cgColor)
            ctx.addPath(path)
            ctx.fillPath()
            ctx.setStrokeColor(accentNS.cgColor)
            ctx.setLineWidth(1.5)
            ctx.addPath(path)
            ctx.strokePath()
        }

        // Reorder feedback: a ghost of the dragged segment plus the live
        // insertion-point indicator.
        if case .reel(let index)? = dragging, reelDragDidMove {
            let ranges = reelRanges()
            guard ranges.indices.contains(index) else { return }
            let r = ranges[index]
            let lane = laneRect(.reels)
            let widthPx = CGFloat(r.end - r.start) / CGFloat(effVisibleDuration) * timelineWidth
            let cursorX = xForTime(reelDragCursorTime)
            let gx = max(Self.headerWidth, min(bounds.width - widthPx, cursorX - widthPx / 2))
            let ghostRect = CGRect(x: gx, y: lane.minY + 3,
                                   width: widthPx, height: lane.height - 6)
            let ghost = CGPath(roundedRect: ghostRect, cornerWidth: 2, cornerHeight: 2, transform: nil)
            ctx.setFillColor(accentNS.withAlphaComponent(0.25).cgColor)
            ctx.addPath(ghost)
            ctx.fillPath()
            ctx.setStrokeColor(accentNS.cgColor)
            ctx.setLineWidth(1)
            ctx.addPath(ghost)
            ctx.strokePath()

            if let insertion = reelInsertionIndex {
                let it: Double = insertion < ranges.count ? ranges[insertion].start : (ranges.last?.end ?? 0)
                let x = max(Self.headerWidth, min(bounds.width, xForTime(it)))
                ctx.setStrokeColor(accentNS.cgColor)
                ctx.setLineWidth(2)
                ctx.move(to: CGPoint(x: x, y: lane.minY))
                ctx.addLine(to: CGPoint(x: x, y: lane.maxY))
                ctx.strokePath()
            }
        }
    }

    // MARK: Playhead (full-height line, its timecode on a flag in the ruler)

    /// The playhead's time for the next draw, when the timer has asked for a
    /// repaint of the playhead alone: the draw must put it where the repaint
    /// was asked for, even if the clock has moved on since.
    private var pinnedPlayheadTime: Double?
    /// What the last draw painted for the playhead, in view coordinates: the
    /// area to repaint when it moves.
    private var lastPlayheadRect: CGRect?

    /// The playhead line's x at `time` (unsnapped; flipped space = view space
    /// horizontally); nil when it is out of view.
    private func playheadX(at time: Double) -> CGFloat? {
        guard totalDuration > 1e-6 else { return nil }
        let x = xForTime(time)
        guard x >= Self.headerWidth, x <= bounds.width else { return nil }
        return x
    }

    /// The view-coordinate area a playhead drawn at `x` covers: its line and
    /// the triangle on top, with a little slack.
    private func dirtyRect(forPlayheadAt x: CGFloat) -> CGRect {
        let ruler = track(.ruler)
        let reach = TimelinePlayhead.triangleSize.width / 2 + 3
        let area = CGRect(x: x - reach, y: ruler.minY, width: reach * 2, height: bounds.height - ruler.minY)
        // Whole points: a repaint clipped mid-pixel would blend the edge
        // column of the cache with what was there.
        return flipped(area).integral
    }

    /// The timer's repaint for a playhead that moved and nothing else: where
    /// it was, and where it will be drawn.
    private func invalidatePlayhead(at time: Double) {
        guard totalDuration > 1e-6, !stripTiles.isEmpty else {
            needsDisplay = true
            return
        }
        pinnedPlayheadTime = time
        if let old = lastPlayheadRect { setNeedsDisplay(old) }
        if let new = playheadX(at: time) { setNeedsDisplay(dirtyRect(forPlayheadAt: new)) }
    }

    private func drawPlayhead(in c: CGContext, x: CGFloat?) {
        guard let x else { return }
        let ruler = track(.ruler)
        c.saveGState()
        c.clip(to: CGRect(x: Self.headerWidth, y: 0, width: bounds.width - Self.headerWidth, height: bounds.height))
        TimelinePlayhead.draw(in: c, x: x, rect: CGRect(x: 0, y: ruler.minY, width: 0, height: bounds.height - ruler.minY),
                              top: ruler.minY, style: style)
        c.restoreGState()
    }

    // MARK: Benchmark and test hooks

    private var forceStripRender = false

    /// Re-renders every strip tile on the next draw.
    func invalidateStrip() {
        forceStripRender = true
        needsDisplay = true
    }

    /// Renders the tile just right of the view afresh, as a prefetch would.
    func renderTileAheadForBenchmark() {
        guard let geometry = stripGeometry else { return }
        let next = visibleTileRange(scale: geometry.layout.scale).upperBound + 1
        stripTiles[next] = renderTile(next, layout: geometry.layout)
    }

    /// The area the timer would repaint for the playhead at `time`.
    func playheadDirtyRect(at time: Double) -> CGRect? {
        playheadX(at: time).map { dirtyRect(forPlayheadAt: $0) }
    }
}

/// A display link holds its target strongly. The view stops its link when it
/// leaves its window; this target holds it only weakly besides, so a view
/// freed some other way never keeps a link ticking.
@MainActor
private final class FrameLinkTarget: NSObject {
    private let tick: @MainActor () -> Bool

    init(_ tick: @escaping @MainActor () -> Bool) {
        self.tick = tick
    }

    @objc func step(_ link: CADisplayLink) {
        if !tick() { link.invalidate() }
    }
}
