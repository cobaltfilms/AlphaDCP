import Combine
import SwiftUI
import AlphaSubCore
import AlphaSubUI
import AlphaSubVideo
import AlphaSubDCPPlayback
import AlphaSubDCPRead
import AlphaSubWaveform
import AlphaSubScopes
import AlphaDCPKit

// MARK: - The player
//
// The capability that separates AlphaDCP from easyDCP: you can watch the
// package you are assembling, decoded for real, before you generate it.
//
// Follower architecture, adopted unchanged from AlphaSub because it is correct:
// `PlaybackEngine` playing the DCP's extracted WAV is the single master clock,
// and `DCPPlayer` reads that clock through `externalClock`. Everything the
// transport does — scrub, JKL, frame step, seek by timecode — therefore drives
// picture for free, and there is exactly one playhead in the app.

struct PlayerArea: View {
    @ObservedObject var model: AlphaDCPModel
    /// Observed explicitly. The subtitle overlay reads `engine.currentTime`,
    /// and `AlphaDCPModel` does not republish the engine's changes — so
    /// without this the overlay was evaluated once at time zero and never
    /// again, and no subtitle ever appeared over the picture. The transport
    /// bar observes it separately, which is why the timecode kept moving while
    /// the overlay stayed frozen and the bug looked like "subtitles are
    /// broken" rather than "this view never redraws".
    @ObservedObject private var engine: PlaybackEngine
    /// Also observed explicitly, and for the same reason as the engine: the
    /// model owns the controller but does not republish it, so the statistics
    /// panel would never learn that output had started or stopped.
    @ObservedObject private var deckLink: DeckLinkOutputController
    /// And again for the same reason — with one addition: these change twice a
    /// second, so they are deliberately NOT on the model. This view is the only
    /// one that observes them.
    @ObservedObject private var playbackStats: PlaybackStatsBox
    /// Viewer background and guides — shared with AlphaSUB through UserDefaults.
    @ObservedObject private var viewerGuides = ViewerGuideSettings.shared
    /// Written by the centre pane's fold chevron. Read here rather than passed
    /// in, for the reason the sound lane's expansion is a preference too: one
    /// key, so the pane and the player can never disagree about whether the
    /// timeline is on screen.
    @AppStorage(PaneFoldKey.centre) private var timelineFolded = false
    /// The audio meters, source and output: the model's one bank (so the
    /// inspector and a torn-off window show the same), attached by this view.
    ///
    /// Held, NOT observed. The meter and scope views observe their own
    /// monitor; this view only holds them. Observed here, every meter tick
    /// re-ran this whole body — picture, scopes, two transport bars — and
    /// re-measured the window's minimum size through both `ViewThatFits`,
    /// rebuilding their scroll views and AppKit labels thirty times a second,
    /// at rest as much as in playback (2026-11-13: ~60% CPU on an idle M1 Max
    /// with the meters and scopes up).
    private var meters: AudioMeterBridge { model.audioMeters }
    /// The one fact about the meters this view lays out by.
    @State private var meterShape = AudioMeterBridge.Shape(sources: 0, outputs: 0)
    /// Waveform / parade / vectorscope. Owned here for the same reason the
    /// meters are, and held unobserved for the same reason too.
    @State private var scopes = ScopeMonitor()
    @AppStorage(PanelVisibilityKey.audioMeters) private var showAudioMeters = false
    /// Beside the viewer, or at the bottom of the inspector (#24).
    @AppStorage(PanelVisibilityKey.audioMetersPlacement) private var meterPlacement: AudioMeterPlacement = .default
    /// A folded inspector shows no meters: they are then here.
    @AppStorage(PaneFoldKey.inspector) private var inspectorFolded = false
    /// The picture's row, measured, so the meters never take more than
    /// 40 % of it.
    @State private var playerRowWidth: CGFloat = 0
    @AppStorage(PanelVisibilityKey.videoScopes) private var showVideoScopes = false
    @Environment(\.openWindow) private var openWindow
    // The scopes' own settings — brightness, graticule, which are shown —
    // are kept between launches by `ScopeSettingsStorage`, NOT through an
    // @AppStorage here: see there for why.
    let composition: DCPComposition?
    /// Subtitles to draw over the picture, already flattened onto composition
    /// time by `SubtitleTimebase` — the same values the timeline's cue bars
    /// come from, so the two can never disagree.
    var subtitleLayers: [SubtitleTimebase.Layer] = []

    /// Window controller for detach / fullscreen / second-display. Optional so
    /// PlayerArea still works standalone; wired by the host (ContentView).
    /// When nil, no window controls are shown.
    var playerWindows: DCPPlayerWindows? = nil

    /// Per-channel analysis of the package, when it has been made. The meters
    /// prefer it over the live tap: playback runs on the stereo monitoring
    /// fold, so a tap can only ever show two bars for a 5.1 package.
    var packagePeaks: MultiChannelPeaks? = nil
    /// Tear-off controller, shared with the inspector panes. The scopes and
    /// the meters are instruments an operator wants BESIDE the picture on a
    /// second display, not squeezed under it — and the machinery to do that
    /// already existed for the inspector.
    var panels: DetachedPanelController? = nil

    init(model: AlphaDCPModel,
         composition: DCPComposition?,
         subtitleLayers: [SubtitleTimebase.Layer] = [],
         packagePeaks: MultiChannelPeaks? = nil,
         panels: DetachedPanelController? = nil,
         playerWindows: DCPPlayerWindows? = nil) {
        self.model = model
        self.engine = model.playbackEngine
        self.deckLink = model.deckLink
        self.playbackStats = model.playbackStatsBox
        self.composition = composition
        self.subtitleLayers = subtitleLayers
        self.packagePeaks = packagePeaks
        self.panels = panels
        self.playerWindows = playerWindows
    }

    private var deckLinkStreaming: Bool { deckLink.isStreaming }

    /// The CPL's stored and active picture areas.
    ///
    /// A projector maps the ACTIVE area, so subtitles are placed against it
    /// rather than against whatever the window happens to be — a cue at
    /// Vposition 7 has to sit 7% up the picture a cinema shows, not 7% up a
    /// pillarboxed frame. Nil when the CPL does not declare them, and the
    /// overlay falls back to the aspect it can see.
    private var pictureAreas: (stored: CGSize, active: CGSize)? {
        guard composition != nil else { return nil }
        return model.pictureAreas(for: composition)
    }

    /// The picture's shape when the CPL does not declare both areas.
    ///
    /// Without it the overlay had nothing to letterbox to and treated the
    /// whole pane as the picture: cues landed in the black bar under the
    /// image, and the type was sized against the pane rather than the picture,
    /// so it did not scale with what you were watching. `declaredPictureSize`
    /// falls back through active → stored → the picture asset's own declared
    /// ScreenAspectRatio, which covers every CPL that states anything at all.
    private var pictureAspect: CGFloat? {
        guard let size = composition?.declaredPictureSize,
              size.width > 0, size.height > 0 else { return nil }
        return CGFloat(size.width / size.height)
    }

    /// Whether THIS host keeps showing the picture while a player window
    /// (fullscreen / second display / floating) is up. Drives the
    /// keep-playing-in-main switch: when the user turns mirroring off, the
    /// host view below is dismantled, which is what actually detaches its
    /// AVSampleBufferDisplayLayer from the display loop (removeLayer in
    /// DCPPictureHostView.dismantleNSView) — one frame push fewer per frame.
    /// When no player window is active the answer is always true, so "off"
    /// plus a closed window can never leave the picture nowhere.
    private var mirrorsHere: Bool {
        guard let playerWindows else { return true }
        return playerWindows.mirrorsInMainWindow || !playerWindows.anyPlayerWindowActive
    }

    /// Picture (180) + transport bar, plus whatever else is showing.
    private var minimumHeight: CGFloat {
        var height: CGFloat = 180 + 48
        if showVideoScopes, !isDetached(Self.scopesPanelID) { height += 181 }
        if timelineFolded { height += 56 }
        return height
    }

    var body: some View {
        // Leading, not centred: the transport bar cannot shrink below its
        // buttons, so in a narrow window this stack is wider than the pane,
        // and a centred scope strip (which IS pane-wide) sat shifted right
        // with its settings and tear-off buttons past the clipped edge.
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                picture
                if showAudioMeters,
                   AudioMeterPlacement.effective(chosen: meterPlacement, inspectorFolded: inspectorFolded) == .viewer,
                   !isDetached(Self.metersPanelID) {
                    Hairline(axis: .vertical)
                    AudioMeterPanel(bridge: meters, solo: model.monitorSolo, axis: .vertical,
                                    openRouting: openRouting,
                                    onDetach: AudioMeterPanel.detachAction(panels: panels, model: model,
                                                                           openRouting: openRouting),
                                    readAllChannels: { model.readAllChannels() })
                        .frame(width: AudioMeterPanel.verticalWidth(for: meterShape,
                                                                    playerWidth: playerRowWidth))
                        .padding(.vertical, 6)
                        .padding(.horizontal, 4)
                        .background(Theme.panel)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            // Width only, and only when it changes: a window resize, not a
            // meter tick.
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { playerRowWidth = $0 }
            if showVideoScopes, !isDetached(Self.scopesPanelID) {
                Hairline()
                // The tear-off button goes into the strip's title row, next
                // to its settings button: beside the strip it took a column
                // of the instruments' width for itself.
                VideoScopesView(monitor: scopes) {
                    // The strip's buttons share one 20 pt box (AlphaShared's
                    // `ScopeControls.buttonSide`); this one answers in all of
                    // it, as the settings button does.
                    detachControl(Self.scopesPanelID,
                                  title: String(localized: "Video Scopes"), hitSide: 20) {
                        VideoScopesView(monitor: scopes)
                    }
                }
                .frame(height: 180)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            // Folding the timeline away takes every means of *positioning*
            // with it: the transport bar plays, pauses and steps a frame, but
            // nothing in it jumps to a time. So the player grows the chrome
            // the fullscreen and floating windows already carry, for the same
            // reason — they have no timeline either.
            if timelineFolded {
                Hairline()
                foldedTimelineChrome
            }
            // The bar cannot shrink below its buttons. Left as it was, it
            // made this whole stack wider than a narrow pane, and a stack
            // stretches its flexible rows to its widest one: the scope strip
            // grew with it and its settings and tear-off buttons landed just
            // past the clipped edge. So in a pane too narrow for it the bar
            // scrolls sideways, and nothing here is wider than the pane.
            //
            // In between, a compact row (smaller master timecode, narrower
            // keys, no captions) keeps every control in view first.
            ViewThatFits(in: .horizontal) {
                TransportBar(model: model, playerWindows: playerWindows)
                TransportBar(model: model, playerWindows: playerWindows, compact: true)
                ScrollView(.horizontal, showsIndicators: false) {
                    TransportBar(model: model, playerWindows: playerWindows, compact: true)
                }
            }
        }
        // What the pane really needs, said to the split view that sizes it.
        // The host only knew "200": with the scopes up the content is the
        // picture's 180 + the scopes' 180 + the transport, so it overflowed
        // downwards and painted over the Timeline | Composition bar of the
        // pane below — which then looked gone, and stayed gone after the
        // scopes were hidden because the divider had been pushed there.
        .frame(minHeight: minimumHeight)
        // Anchored to the leading edge before it is clipped. A row that is
        // wider than the pane is centred on it by default, so it was cut on
        // BOTH sides: the first transport buttons went with the last ones.
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .clipped()
        // The console's well under everything; also makes the whole area a
        // drop/click target, as the near-transparent fill before it did.
        .background(Theme.well)
        // The tap's sink is attached whatever the toggle says: it costs a
        // per-buffer scan of already-resident samples. The display timer and
        // the pull of the output's peaks run only while a meter panel is on
        // screen — it registers itself (AudioMeterBridge.addViewer).
        .onAppear {
            meters.attach(to: engine)
            meters.packagePeaks = packagePeaks
        }
        .onChange(of: packagePeaks?.channelCount) { _, _ in
            meters.packagePeaks = packagePeaks
        }
        .onDisappear { meters.detach(); detachScopes() }
        // Attached only while the panel is up, unlike the meters. A scope
        // costs a raster over a quarter-million samples several times a
        // second; a meter costs a scan of samples the tap already has.
        .onAppear {
            if let saved = ScopeSettingsStorage.load() {
                scopes.configuration = saved
            }
            updateScopeAttachment()
        }
        .onReceive(meters.$shape.removeDuplicates()) { shape in
            if shape != meterShape { meterShape = shape }
        }
        .onReceive(scopes.$configuration.dropFirst()) { configuration in
            ScopeSettingsStorage.save(configuration)
        }
        .onChange(of: showVideoScopes) { _, _ in updateScopeAttachment() }
        // On every new player, not only when there was none in between: a
        // composition opened again can hand over its player before the gap is
        // drawn, and the scopes stayed on the one that had gone.
        .onChange(of: model.dcpPicture.map(ObjectIdentifier.init)) { _, _ in updateScopeAttachment() }
        .onAppear { publishMeasuredLayout() }
        .onChange(of: subtitleLayers.map(\.id)) { _, _ in publishMeasuredLayout() }
        // The layers keep their ids when their cues are rewritten in place — a
        // position reformat, its undo, a correction saved in AlphaSUB — and
        // the guides went on offering the numbers the file used to have.
        // `contentRevision` moves with every change to cue content.
        .onChange(of: model.store?.contentRevision) { _, _ in publishMeasuredLayout() }
    }

    // MARK: Tearing an instrument off

    static let scopesPanelID = "player.scopes"
    static let metersPanelID = "player.meters"

    private func isDetached(_ id: String) -> Bool {
        panels?.isDetached(id) ?? false
    }

    /// The same button the inspector panes use, so the gesture reads the same
    /// everywhere. The detached window shows the SAME observable object, not a
    /// copy: a second meter bank fed by its own tap would drift against the
    /// first, and two instruments disagreeing is worse than one.
    @ViewBuilder
    private func detachControl<Content: View>(_ id: String, title: String, hitSide: CGFloat? = nil,
                                              @ViewBuilder content: @escaping () -> Content) -> some View {
        if let panels {
            DetachButton(isDetached: panels.isDetached(id), hitSide: hitSide) {
                if panels.isDetached(id) {
                    panels.reattach(id: id)
                } else {
                    panels.detach(id: id, title: title,
                                  defaultSize: CGSize(width: 620, height: 260),
                                  content: content)
                }
            }
            .help(String(localized: "Open in its own window"))
        }
    }

    // MARK: Scopes

    private func updateScopeAttachment() {
        guard showVideoScopes, let player = model.dcpPicture else {
            detachScopes()
            return
        }
        let monitor = scopes
        player.setFrameObserver({ buffer in monitor.submit(buffer) },
                                for: DCPPlayer.scopesObserverKey)
        scopes.start()
    }

    private func detachScopes() {
        model.dcpPicture?.setFrameObserver(nil, for: DCPPlayer.scopesObserverKey)
        scopes.stop()
    }

    /// The meters' control for the Audio Routing window (#27).
    private func openRouting() {
        AudioMeterCommands.openRouting { openWindow(id: $0) }
    }

    /// The scrub bar and mini timeline, borrowed verbatim from the player
    /// windows. No timecode row: the transport bar directly below already
    /// prints composition and reel time, and MiniTimeline dropped its own
    /// readouts for exactly this reason — three readouts of two facts is
    /// something to reconcile, not read.
    private var foldedTimelineChrome: some View {
        VStack(spacing: 4) {
            DCPPlayerProgressBar(model: model, engine: engine, compact: true)
            MiniTimeline(composition: composition,
                         cueSpans: cueSpans,
                         currentTime: engine.currentTime,
                         duration: engine.duration,
                         frameRate: engine.frameRate,
                         onSeek: { model.seek(to: $0) })
                .padding(.horizontal, 12)
        }
        .padding(.vertical, 6)
        .background(Color.black)
    }

    /// The same flattening `DCPPlayerWindows.cueSpans` does — the layers are
    /// already on composition time, so the bars here, the bars in the main
    /// timeline and the overlay cannot disagree.
    private var cueSpans: [(start: Double, end: Double)] {
        subtitleLayers.flatMap { layer in
            layer.cues.map {
                (start: $0.startTime.seconds + layer.timeOffset,
                 end: $0.endTime.seconds + layer.timeOffset)
            }
        }
    }

    /// Tell the viewer guides what the loaded subtitles actually do, so the
    /// guide settings can offer the file's own numbers instead of leaving the
    /// operator to guess them. Read-only: it never moves a guide by itself.
    private func publishMeasuredLayout() {
        let cues = subtitleLayers.flatMap(\.cues)
        guard !cues.isEmpty else {
            viewerGuides.measured = nil
            return
        }
        let positions = LayoutConsensus.projectPositions(of: cues)
        let measured = ViewerGuideSettings.MeasuredLayout(
            firstLinePercent: positions.verticalPercent,
            lineHeightPercent: positions.lineSpacingPercent)
        viewerGuides.measured = measured.isEmpty ? nil : measured
    }

    // MARK: Picture

    // MARK: Picture (the console's viewer)
    //
    // The picture at its own aspect ratio, 14 pt in (less in a short pane),
    // in a well of the viewer setting's shade — dark grey being the
    // window's panel surface (`surround(for:)`). The setting's shade is the
    // picture's letterbox. On black only, a soft shadow sets the picture off; on grey
    // nothing is drawn at its edge, since a dark line there would read as
    // blanking. Everything drawn over the picture (cues, guides, statistics)
    // is drawn over it still, measured against the same frame.

    /// A decoded frame drawn in place of the picture layer, for off-screen
    /// renders (tests): the window server composites the sample-buffer
    /// layer, which a render cannot capture. Nil in the app.
    nonisolated(unsafe) static var snapshotStill: CGImage?

    /// The picture's frame in a well of `size`: aspect-fitted, `margin` in.
    /// With no known aspect, the well inset by the margin (the picture layer
    /// then letterboxes inside it on the same viewer background).
    static func pictureRect(in size: CGSize, aspect: CGFloat?, margin: CGFloat = 14) -> CGRect {
        let room = CGSize(width: max(0, size.width - margin * 2), height: max(0, size.height - margin * 2))
        guard room.width > 0, room.height > 0 else { return .zero }
        guard let aspect, aspect.isFinite, aspect > 0 else {
            return CGRect(x: margin, y: margin, width: room.width, height: room.height)
        }
        var width = room.width, height = width / aspect
        if height > room.height { height = room.height; width = height * aspect }
        width = width.rounded(.down); height = height.rounded(.down)
        return CGRect(x: ((size.width - width) / 2).rounded(), y: ((size.height - height) / 2).rounded(),
                      width: width, height: height)
    }

    /// The shape of the decoded frame: the stored area when the CPL says it
    /// (the frame is that size; the active area sits inside it and the
    /// overlay finds it there), else the declared picture size.
    private var frameAspect: CGFloat? {
        if let stored = pictureAreas?.stored, stored.width > 0, stored.height > 0 {
            return stored.width / stored.height
        }
        return pictureAspect
    }

    /// Around the picture, before a picture opens too (`surround(for:)`).
    private var wellColor: Color {
        Self.surround(for: viewerGuides.background)
    }

    /// What the player paints around the picture's frame.
    ///
    /// "Dark grey" is the panel surface, as every other pane of the window
    /// (#20): it painted a lighter grey (#2E2E2E) than the panels round it.
    /// "Black" stays true black — chosen to see the picture as a dark
    /// auditorium does — and "Mid grey" keeps its light surround, chosen to
    /// judge the frame's edge against something light. The letterbox inside
    /// the frame is the chosen shade, as before (`DCPPictureHostView`).
    static func surround(for background: ViewerBackground) -> Color {
        background == .darkGrey ? Theme.panel : background.color
    }

    @ViewBuilder
    private var picture: some View {
        ZStack {
            GeometryReader { proxy in
                // The margin shrinks with a short pane, so a small player
                // keeps as much picture as before the restyle.
                let rect = Self.pictureRect(in: proxy.size, aspect: frameAspect,
                                            margin: min(14, (proxy.size.height * 0.04).rounded(.down)))
                ZStack(alignment: .topLeading) {
                    wellColor
                    if let player = model.dcpPicture {
                        if mirrorsHere {
                            if rect.width > 0, rect.height > 0 {
                                ZStack {
                                    if viewerGuides.background == .black {
                                        Color.black
                                            .shadow(color: Color.black.opacity(0.6), radius: 20, x: 0, y: 10)
                                    }
                                    pictureWithOverlays(player)
                                }
                                .frame(width: rect.width, height: rect.height)
                                .offset(x: rect.minX, y: rect.minY)
                            }
                        } else {
                            mirroredElsewhere
                                .frame(width: proxy.size.width, height: proxy.size.height)
                        }
                    } else {
                        placeholder
                            .frame(width: proxy.size.width, height: proxy.size.height)
                    }
                }
            }

            // Over a picture, at the top: the window's own messages, the
            // picture diagnostics among them, come up from the bottom. With no
            // picture the placeholder says it instead.
            if model.showsSoundReadingNotice, model.dcpPicture != nil {
                VStack {
                    soundReadingNotice
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.top, 16)
                    Spacer()
                }
            }

            if model.isOpeningPicture {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("Opening picture…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(20)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            }

            // Nothing floats over the picture: detach and full screen are in
            // the transport row, with the other switches (owner, 2026-11-17).

            if model.showPlaybackStats {
                VStack {
                    Spacer()
                    HStack {
                        PlaybackStatsOverlay(stats: playbackStats.stats,
                                             outputActive: deckLinkStreaming)
                        Spacer()
                    }
                }
                .padding(12)
            }
        }
        .frame(minHeight: 180)
        .background(wellColor)
        .clipped()
        .onAppear { model.resumePlaybackStatsIfEnabled() }
    }

    /// The picture layer with the cues and the viewer guides over it, at the
    /// picture's own frame.
    @ViewBuilder
    private func pictureWithOverlays(_ player: DCPPlayer) -> some View {
        Group {
            if let still = Self.snapshotStill {
                Image(decorative: still, scale: 1).resizable().aspectRatio(contentMode: .fit)
            } else {
                // The host follows its player (AlphaShared 1.8.4): a
                // composition opened again — a reel deleted, an asset
                // swapped — hands over a new player, and the view takes a
                // layer of it instead of going on showing the old reels.
                DCPPictureHostView(player: player, engine: model.playbackEngine)
            }
        }
        .overlay {
            ForEach(subtitleLayers) { layer in
                DCPRenderedSubtitleOverlay(cues: layer.cues,
                                   currentTime: reelOverlayTime(engine.subtitleClock, editRate: engine.frameRate.value),
                                   track: layer.track,
                                   style: AlphaDCPModel.overlayStyle(from: layer.style),
                                   timeOffset: layer.timeOffset,
                                   videoAspect: pictureAspect,
                                   storedPictureSize: pictureAreas?.stored,
                                   activePictureSize: pictureAreas?.active)
            }
        }
        // Over the cues, not under them: a safe line the
        // subtitles hide is a line nobody can use.
        .overlay {
            ViewerGuidesOverlay(settings: viewerGuides,
                                storedPictureSize: pictureAreas?.stored,
                                activePictureSize: pictureAreas?.active,
                                videoAspect: pictureAspect)
        }
    }


    /// Shown in place of the picture when the user switched mirroring off:
    /// the picture is live in a player window and this host's layer is
    /// detached. One click brings it back (that is the same switch, seen from
    /// the other side).
    @ViewBuilder
    private var mirroredElsewhere: some View {
        VStack(spacing: 10) {
            Image(systemName: "rectangle.on.rectangle.slash")
                .font(.system(size: 28, weight: .thin))
                .foregroundStyle(.secondary)
            Text("Picture is playing in the player window")
                .font(.callout)
                .foregroundStyle(.secondary)
            Button("Show Here Too") {
                playerWindows?.mirrorsInMainWindow = true
            }
            .buttonStyle(.console)
        }
    }

    /// The transport is waiting for the composition's sound, and says so for
    /// as long as it lasts.
    private var soundReadingNotice: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Reading this composition's sound. The picture can be played as soon as the sound is ready.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var placeholder: some View {
        VStack(spacing: 12) {
            Image(systemName: "film.stack")
                .font(.system(size: 40, weight: .thin))
                .foregroundStyle(DCPPalette.picture.opacity(0.5))

            if let composition, composition.reels.contains(where: { $0.picture != nil }) {
                Text("Picture not open")
                    .foregroundStyle(.secondary)
                Button("Play This CPL") {
                    model.startDCPPlayback(composition: composition)
                }
                .buttonStyle(.console(.primary, height: 24))
            } else {
                Text("No picture in this composition")
                    .foregroundStyle(.secondary)
                Text("Import a DCP, or place a picture MXF on a reel.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            // A sound-only composition, or one whose picture did not open,
            // still waits for its sound before the transport works.
            if model.showsSoundReadingNotice {
                soundReadingNotice
            }
        }
    }

}

// MARK: - Transport

private struct TransportBar: View {
    @ObservedObject var model: AlphaDCPModel
    @ObservedObject private var engine: PlaybackEngine

    /// Window controller for the second-display switch. Nil in a host that
    /// has none (a detached player is not where output gets switched).
    let playerWindows: DCPPlayerWindows?
    /// The narrow pane's row: the same controls, smaller.
    let compact: Bool

    init(model: AlphaDCPModel, playerWindows: DCPPlayerWindows? = nil, compact: Bool = false) {
        self.compact = compact
        self.model = model
        self.engine = model.playbackEngine
        self.playerWindows = playerWindows
    }

    var body: some View {
        // The console's transport row (`.k-tp`): the master timecode in its
        // recessed box, the reel-local time, the transport keys, the speed,
        // then the viewer and output switches. The same buttons, help and
        // shortcuts as before; only how they look changed.
        HStack(spacing: compact ? 6 : 12) {
            Group {
                timecodes
                Spacer(minLength: 4)
                jkl
                frameStep
            }
            // Only the transport itself goes dead without media — and while
            // the sound of the composition on screen is still being read.
            .disabled(!engine.isVideoLoaded || model.isWaitingForSound)

            Spacer(minLength: 4)
            speedPill
            // Every switch of the player in one place, by what it is for:
            // the instruments shown, how the picture is viewed, where it is
            // sent, and the player's own window. Nothing floats over the
            // picture any more.
            HStack(spacing: compact ? 6 : 10) {
                // A narrow pane keeps the viewer and output switches in view
                // and gathers the rest under one menu.
                if compact {
                    moreMenu
                } else {
                    instrumentToggles
                }
                groupDivider
                // Viewer settings live here rather than in Preferences: they
                // are judged by looking at the picture, and a setting you have
                // to leave the picture to change is one you change once and
                // stop using.
                ViewerSettingsButton(activeColor: accent.color)
                // Second display and SDI are in the Video Output menu, not
                // here (owner, 2026-11-17).
                if !compact, let playerWindows, model.dcpPicture != nil {
                    groupDivider
                    windowButtons(playerWindows)
                }
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, compact ? 8 : 12)
        .frame(height: 44)
        .background { TransportRowBackground() }
    }

    @Environment(\.consoleAccent) private var accent

    private var keyWidth: CGFloat { compact ? 22 : 30 }

    // J / K / L, the shuttle idiom every subtitler and colourist already has in
    // their fingers. Each press of J or L increases the speed.
    private var jkl: some View {
        ConsoleKeyGroup {
            Button { model.shuttleReverse() } label: {
                Image(systemName: "backward.fill")
            }
            .buttonStyle(ConsoleKeyStyle(isOn: engine.direction != .paused && engine.rate < 0, width: keyWidth))
            .help("Shuttle reverse (J)")

            Button { model.togglePlayPause() } label: {
                Image(systemName: engine.direction == .paused ? "play.fill" : "pause.fill")
            }
            .buttonStyle(ConsoleKeyStyle(isOn: engine.direction != .paused, width: keyWidth + 4))
            .help("Play / pause (K or space)")

            Button { model.shuttleForward() } label: {
                Image(systemName: "forward.fill")
            }
            .buttonStyle(ConsoleKeyStyle(isOn: engine.direction != .paused && engine.rate > 1.01, width: keyWidth))
            .help("Shuttle forward (L)")
        }
    }

    private var frameStep: some View {
        ConsoleKeyGroup {
            Button { model.stepBackward() } label: {
                Image(systemName: "arrowtriangle.left.fill")
            }
            .buttonStyle(ConsoleKeyStyle(width: keyWidth))
            .help("Previous frame (←)")

            Button { model.stepForward() } label: {
                Image(systemName: "arrowtriangle.right.fill")
            }
            .buttonStyle(ConsoleKeyStyle(width: keyWidth))
            .help("Next frame (→)")
        }
    }

    /// Composition timecode, plus the reel-local time. Both matter: a lab
    /// reports a fault as "reel 3 at 00:04:11", and a CPL is authored in
    /// composition time. Showing only one forces mental arithmetic that is
    /// exactly where mistakes get made.
    private var timecodes: some View {
        HStack(spacing: compact ? 6 : 12) {
            // Dashes rather than 00:00:00:00 when nothing is loaded. A
            // resting transport showing a real-looking timecode invites the
            // reading that the position means something, and this app is one
            // where a misread position becomes a wrongly cut reel.
            // Not a `Text` bound to the engine's published timecode: under
            // main-thread load AVPlayer's periodic observer coalesces, so the
            // readout skipped and caught up while the picture beside it stayed
            // smooth. `SmoothTimecodeLabel` reads the live player clock off-main
            // and only sets a string — the fix AlphaSUB landed in July 2026,
            // now in the shared layer.
            //
            // The console's master timecode: a recessed box, 19 pt medium.
            SmoothTimecodeLabel(
                engine: engine,
                font: Theme.NSFonts.mono(compact ? 13 : 19, weight: .medium),
                color: engine.isVideoLoaded ? Theme.Tokens.timecodeDigits.nsColor : Theme.NS.text3)
                .fixedSize()
                .padding(.horizontal, compact ? 6 : 10)
                .frame(height: compact ? 24 : 30)
                .consoleRecessed(cornerRadius: 5, shadow: 0.7)

            if engine.isVideoLoaded, engine.reelLocalTimecodeString != nil {
                // The reel-local time takes the colour of the reel it names,
                // matching the timeline's rail and badge for that reel. It
                // used to be a fixed picture-green, which said "this is a
                // picture thing" rather than "this is reel 2" — the one fact
                // it exists to convey.
                let colour = DCPPalette.reel(currentReelIndex)
                let reelTime = HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(colour)
                        .frame(width: 3, height: 11)
                    // Same live clock as the composition readout beside
                    // it, so the two can never show different instants.
                    SmoothTimecodeLabel(
                        engine: engine,
                        placeholder: "",
                        font: Theme.NSFonts.mono(compact ? 10.5 : 11.5, weight: .medium),
                        color: NSColor(colour),
                        reelLocal: true)
                        .fixedSize()
                }
                Group {
                    if compact {
                        reelTime
                    } else {
                        ConsoleReadout(label: "Reel") { reelTime }
                    }
                }
                .help("Reel-local timecode")
            }

            // A composition with no sound of its own plays on a silent
            // transport: said here, quietly and for as long as it is open —
            // not as a warning, it is not a fault.
            if engine.isVideoLoaded, let silence = model.silentTransport {
                Group {
                    if compact {
                        Image(systemName: "speaker.slash")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.text3)
                    } else {
                        ConsoleReadout(label: "Sound",
                                       value: silence == .noSoundTrack
                                           ? String(localized: "No track")
                                           : String(localized: "Not in this package"),
                                       valueColor: Theme.text3)
                    }
                }
                .help(silence == .noSoundTrack
                      ? String(localized: "This composition has no sound track. It plays in silence.")
                      : String(localized: "This composition's sound track is referenced but not in this package, as in a Version File, whose sound is in its Original Version. It plays in silence. Open the package that holds it, or place that package beside this one."))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(silence == .noSoundTrack
                                    ? Text("No sound in this composition")
                                    : Text("Sound not in this package"))
            }
        }
    }

    /// The reel the playhead is in, derived from the SAME boundaries
    /// `reelLocalTimecodeString` uses — so the number in the badge and the
    /// colour of the badge can never name different reels.
    private var currentReelIndex: Int {
        let now = engine.currentTime
        let boundaries = engine.reelBoundaries
        guard !boundaries.isEmpty else { return 0 }
        return boundaries.lastIndex { now >= $0.start - 1e-6 } ?? 0
    }

    private var speedPill: some View {
        // Always in the layout, and never on two lines. It used to exist only
        // while playing: in a tight bar its text wrapped ("×1" / ".0"), the
        // bar grew by a line and everything above it — the scope strip —
        // jumped 13 pt on every play and pause. Shown while playing only, as
        // before; the caption gives way first when the row is short.
        let value = String(format: "×%.1f", abs(engine.direction == .paused ? 1 : engine.rate))
        return ViewThatFits(in: .horizontal) {
            if !compact {
                ConsoleReadout(label: "Speed", value: value, valueColor: pillColour)
            }
            Text(verbatim: value)
                .font(Theme.mono(11.5, weight: .medium))
                .foregroundStyle(pillColour)
                .lineLimit(1)
                .fixedSize()
        }
        .fixedSize(horizontal: false, vertical: true)
        .opacity(engine.direction == .paused ? 0 : 1)
        .accessibilityHidden(engine.direction == .paused)
    }

    /// Direction is colour-coded, but the sign is also in the glyph next to it,
    /// so colour is never the only signal.
    private var pillColour: Color {
        engine.rate < 0 ? DCPPalette.marker : DCPPalette.sound
    }

    @AppStorage(PanelVisibilityKey.videoScopes) private var showVideoScopes = false
    @AppStorage(PanelVisibilityKey.audioMeters) private var showAudioMeters = false

    /// A thin rule between groups of switches; none in the narrow row,
    /// where the menu does the grouping and every point counts.
    @ViewBuilder
    private var groupDivider: some View {
        if !compact { Theme.divider.frame(width: 1, height: 16) }
    }

    /// The scopes and the meters, shown or not (the View menu says the same).
    /// Off, the strip is gone and the picture takes its room.
    private var instrumentToggles: some View {
        HStack(spacing: compact ? 6 : 10) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) { showVideoScopes.toggle() }
            } label: {
                Label("Video Scopes", systemImage: "waveform.path.ecg.rectangle")
                    .labelStyle(.iconOnly)
                    .foregroundStyle(showVideoScopes ? accent.color : .secondary)
            }
            .help(showVideoScopes ? String(localized: "Hide the video scopes")
                                  : String(localized: "Show the video scopes"))
            .accessibilityLabel(Text("Video Scopes"))
            .accessibilityValue(Text(showVideoScopes ? "On" : "Off"))
            AudioMetersToggle(solo: model.monitorSolo, isOn: $showAudioMeters, accent: accent.color)
        }
    }

    /// The narrow row's menu: the instruments and the player's window.
    private var moreMenu: some View {
        Menu {
            Toggle("Show Video Scopes", isOn: $showVideoScopes)
            Toggle("Show Audio Meters", isOn: $showAudioMeters)
            if let playerWindows, model.dcpPicture != nil {
                Divider()
                if !playerWindows.isDetached {
                    Button("Detach Player") { playerWindows.detach() }
                }
                Button(playerWindows.isMainFullscreen ? "Exit full screen" : "Enter full screen (⌘F)") {
                    playerWindows.toggleFullscreen()
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .foregroundStyle(showVideoScopes || showAudioMeters ? accent.color : .secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "Scopes, meters and the player window"))
    }

    /// The player's own window: detach it, or go full screen. They used to
    /// float over the picture's top corners.
    private func windowButtons(_ windows: DCPPlayerWindows) -> some View {
        PlayerWindowButtons(windows: windows)
    }

}

/// The meters' switch. Its own view, observing the solo alone: the transport
/// bar must not redraw for it. While a solo is on the glyph is lit in the
/// solo's amber whether the meters are shown or not — a solo left on behind
/// closed meters is exactly the one nobody finds (#27).
private struct AudioMetersToggle: View {
    @ObservedObject var solo: MonitorSolo
    @Binding var isOn: Bool
    let accent: Color

    var body: some View {
        Button {
            withAnimation(.easeOut(duration: 0.15)) { isOn.toggle() }
        } label: {
            // #28: a meter's glyph, not one that reads as statistics or a
            // phone's signal bars.
            Label("Audio Meters", systemImage: "chart.bar.xaxis")
                .labelStyle(.iconOnly)
                .foregroundStyle(colour)
        }
        .help(help)
        .accessibilityLabel(Text("Audio Meters"))
        .accessibilityValue(Text(isOn ? "On" : "Off"))
    }

    /// The solo's amber while it is heard; the bright text colour while one
    /// is set but not applied (shuttle, reverse, no routed output) — the
    /// panel's own two colours for the same two states.
    private var colour: Color {
        guard solo.isActive else { return isOn ? accent : .secondary }
        return solo.listening.isApplied ? Theme.warning : Theme.text1
    }

    private var help: String {
        if solo.isActive {
            return solo.listening.isApplied
                ? String(localized: "A solo is on — only the soloed channels are heard. Clear it from the meters.")
                : String(localized: "A solo is set but not applied now — the full mix is heard. Clear it from the meters.")
        }
        return isOn ? String(localized: "Hide the audio meters") : String(localized: "Show the audio meters")
    }
}

/// The transport row's fill (`.k-tp`): a dark two-stop gradient between
/// hairlines, with the 1 px highlight under the top one.
private struct TransportRowBackground: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(.sRGB, white: 0x20 / 255.0, opacity: 1),
                                    Color(.sRGB, white: 0x1B / 255.0, opacity: 1)],
                           startPoint: .top, endPoint: .bottom)
            VStack(spacing: 0) {
                Theme.hairline.frame(height: 1)
                Theme.highlight.frame(height: 1)
                Spacer(minLength: 0)
            }
        }
    }
}

/// Detach and full screen, in the transport row. Observes the window
/// controller itself, so the icons follow a window detached or made full
/// screen from the menu or the keyboard.
private struct PlayerWindowButtons: View {
    @ObservedObject var windows: DCPPlayerWindows

    var body: some View {
        if !windows.isDetached {
            Button { windows.detach() } label: {
                Label("Detach Player", systemImage: "macwindow.on.rectangle")
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.secondary)
            }
            .help("Detach video player")
        }
        Button { windows.toggleFullscreen() } label: {
            Label("Full Screen", systemImage: windows.isMainFullscreen
                  ? "arrow.down.right.and.arrow.up.left"
                  : "arrow.up.left.and.arrow.down.right")
                .labelStyle(.iconOnly)
                .foregroundStyle(.secondary)
        }
        .help(windows.isMainFullscreen ? "Exit full screen" : "Enter full screen (⌘F)")
    }
}

// MARK: - Scope settings, kept between launches

/// Where the scope settings are kept: one preference, written straight to
/// UserDefaults.
///
/// It was an `@AppStorage` on `PlayerArea`, and a view re-renders when its
/// `@AppStorage` changes. Every step of a brightness or graticule slider
/// rewrote it, so every step re-ran the whole player — picture, transport
/// bars measured three times over by their `ViewThatFits` — the cost that
/// holding the meters and the scopes unobserved was there to avoid
/// (2026-11-13). A drag re-ran it dozens of times a second, the main thread
/// fell behind, and the scopes, which observe their monitor and redraw from
/// it, were not redrawn until the slider was let go (#23). The player only
/// owns the monitor; it must not observe what the monitor publishes, and a
/// preference bound to the view is a way of observing it.
enum ScopeSettingsStorage {
    static let key = "dcp.scopeConfiguration"

    static func load(from defaults: UserDefaults = .standard) -> ScopeMonitor.Configuration? {
        defaults.string(forKey: key).flatMap(ScopeMonitor.Configuration.init(encoded:))
    }

    static func save(_ configuration: ScopeMonitor.Configuration, to defaults: UserDefaults = .standard) {
        // Compared as values: the encoding's key order is not fixed (JSON
        // without sorted keys), so one configuration can encode two ways and
        // a string comparison wrote it again.
        guard load(from: defaults) != configuration else { return }
        defaults.set(configuration.encoded, forKey: key)
    }
}
