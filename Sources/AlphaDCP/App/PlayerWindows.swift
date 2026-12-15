import Combine
import SwiftUI
import AppKit
import AlphaSubCore
import AlphaSubVideo
import AlphaSubDCPPlayback
import AlphaSubDCPRead
import AlphaSubUI
import AlphaDCPKit

// MARK: - Player windows (detach / fullscreen / second display)
//
// Ported from AlphaSub's SubtitleDocumentViewModel+Playback.swift,
// DetachedVideoWindow.swift and FullscreenVideoPlayer.swift (those live in the
// AlphaSub app target and are not importable).
//
// THREE decisions here are deliberate and load-bearing:
//
// 1. ONE player, ONE display loop, one layer PER HOST — never two loops.
//    `DCPPlayer.addLayer()` is built for exactly this: every host (main player
//    area, detached window, fullscreen, second display) gets its own
//    AVSampleBufferDisplayLayer, and the single off-main DCPDisplayLoop
//    enqueues the same frame into all of them
//    (Sources/AlphaSub/DCPPlayback/DCPDisplayLoop.swift:20 and :147-150,
//     DCPPlayer.swift:68-70). So a window never moves or duplicates a layer —
//    it just hosts a DCPPictureHostView, which calls addLayer()/removeLayer().
//    This is also what makes `mirrorsInMainWindow` cheap: turning the main
//    window's picture OFF is just its host view dismantling (removeLayer) —
//    the loop simply pushes frames to one layer fewer.
//
// 2. FULL SCREEN IS THE PICTURE, NOT THE APP. `toggleFullscreen()` never calls
//    NSWindow.toggleFullScreen on the main window — that put the whole
//    AlphaDCP UI (navigator, timeline, inspector) into native fullscreen,
//    which is useless for checking a picture. Instead it opens a borderless
//    window covering the screen, showing ONLY the picture (plus subtitles,
//    the mini timeline and an escape affordance), exactly like the
//    second-display output. Escape and ⌘F exit.
//
// 3. EDR is NEVER requested. The "second-display EDR flicker" (brightness and
//    colour pulsing on the external screen) came from setting
//    wantsExtendedDynamicRangeContent unconditionally while feeding two display
//    layers from one player. AlphaSub's surviving fix gates EDR on actual HDR
//    content (VideoPlayerArea.swift:475). DCP picture here is decoded
//    X'Y'Z'→Rec.709 SDR, so the correct gate is "never": no layer created on
//    this path touches wantsExtendedDynamicRangeContent at all, which is the
//    AVSampleBufferDisplayLayer default. Do not "fix" this by adding EDR.

@MainActor
final class DCPPlayerWindows: ObservableObject {

    // MARK: Host wiring

    /// Host-wired: returns the subtitle layers the main picture is currently
    /// showing (AlphaDCPContentView's `subtitleLayers(store)`). Read at view
    /// evaluation time, so detached/second-display windows always draw what
    /// the main picture draws without any sync bookkeeping.
    var subtitleLayerProvider: (() -> [SubtitleTimebase.Layer])?

    /// Host-wired: the composition whose stored/active picture areas position
    /// the subtitles (same value PlayerArea receives).
    var compositionProvider: (() -> DCPComposition?)?
    /// The project's answer for the composition on screen — see
    /// `DCPProject.pictureAreas(for:)`.
    var pictureAreasProvider: (() -> (stored: CGSize, active: CGSize)?)?

    // MARK: Published state (drives the overlay icons)

    @Published private(set) var isDetached = false
    @Published private(set) var isMainFullscreen = false
    @Published private(set) var isSecondDisplayActive = false

    /// When the picture also lives in a fullscreen / second-display / floating
    /// window, should the main window keep decoding and showing it too?
    ///
    /// Default true: the projectionist usually still wants the working picture
    /// in front of them. Set false from any player window's chrome and the
    /// main window's picture host detaches its layer (see decision 1) — the
    /// machine stops pushing frames to a display nobody is watching, which is
    /// the entire point of the switch.
    /// Initialised from — and written back to — the Preferences value, so a
    /// projectionist who turns mirroring off once does not have to turn it off
    /// again every session. The window chrome and the preference are the same
    /// setting seen from two places, not two settings that can disagree.
    @Published var mirrorsInMainWindow = DCPMonitoringSettings.shared.keepMainPlayerLive {
        didSet { DCPMonitoringSettings.shared.keepMainPlayerLive = mirrorsInMainWindow }
    }

    /// True while any picture-only window is on screen. When none is, the main
    /// window always shows the picture regardless of `mirrorsInMainWindow` —
    /// otherwise "off" plus a closed window would leave the picture nowhere.
    var anyPlayerWindowActive: Bool {
        isDetached || isMainFullscreen || isSecondDisplayActive
    }

    private let model: AlphaDCPModel
    private var engine: PlaybackEngine { model.playbackEngine }

    private var detachedWindow: NSWindow?
    private var isReattaching = false

    private var fullscreenWindow: NSWindow?
    private var secondDisplayWindow: NSWindow?

    /// One delegate instance per open window (weakly held by its NSWindow).
    private var windowDelegates: [ObjectIdentifier: PlayerWindowDelegate] = [:]

    private var keyMonitor: Any?

    init(model: AlphaDCPModel) {
        self.model = model
        installKeyMonitor()
    }

    deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    }

    // MARK: Derived content for the hosted windows

    var subtitleLayers: [SubtitleTimebase.Layer] {
        subtitleLayerProvider?() ?? []
    }

    /// The CPL's stored and active picture areas — same computation as
    /// PlayerArea's, so a cue lands at the same spot on every output.
    var pictureAreas: (stored: CGSize, active: CGSize)? {
        pictureAreasProvider?()
    }

    /// The picture's shape when the CPL declares no areas — same fallback the
    /// main window's player uses, so a detached or fullscreen window places and
    /// scales its subtitles identically.
    var pictureAspect: CGFloat? {
        guard let size = compositionProvider?()?.declaredPictureSize,
              size.width > 0, size.height > 0 else { return nil }
        return CGFloat(size.width / size.height)
    }

    /// Cue spans in composition seconds for the mini timeline, flattened from
    /// the same subtitle layers the overlay draws — the exact arithmetic of
    /// `SubtitleTimebase.spans`, so the bars here, the bars in the main
    /// timeline and the overlay can never disagree.
    var cueSpans: [(start: Double, end: Double)] {
        subtitleLayers.flatMap { layer in
            layer.cues.map {
                (start: $0.startTime.seconds + layer.timeOffset,
                 end: $0.endTime.seconds + layer.timeOffset)
            }
        }
    }

    // MARK: Detach / reattach (floating window)

    func detach() {
        if isDetached {
            reattach()
            return
        }
        isDetached = true
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false
        )
        window.title = String(localized: "AlphaDCP — Video Preview")
        window.minSize = NSSize(width: 520, height: 400)
        // BEFORE it is ever shown, not in `reattach()` where it used to be set.
        //
        // An NSWindow created in code releases itself when closed. Clicking the
        // title-bar close button therefore freed the window while this object
        // still held a strong reference to it, and the reattach that follows —
        // posted asynchronously from `windowWillClose`, so it runs after the
        // close has completed — retained a dangling pointer and took the app
        // down with EXC_BAD_ACCESS in objc_retain. Setting it here means the
        // reference stays valid for as long as we hold it.
        window.isReleasedWhenClosed = false
        // The whole point of detaching is to park the picture over other work,
        // so it floats. (AlphaSub's detached window doesn't; this was an
        // explicit user request for AlphaDCP.)
        window.level = .floating
        let view = DetachedDCPPlayerView(windows: self, model: model, engine: engine)
        let hostingView = NSHostingView(rootView: view)
        hostingView.autoresizingMask = [.width, .height]
        window.contentView = hostingView
        window.makeKeyAndOrderFront(nil)
        detachedWindow = window
        watch(window) { [weak self] in
            guard let self, self.isDetached, !self.isReattaching else { return }
            // Closing the floating window's title-bar close button reattaches
            // instead of destroying anything (AlphaSub's DetachedWindowDelegate).
            self.reattach()
        }
    }

    func reattach() {
        guard !isReattaching else { return }
        isReattaching = true
        isDetached = false
        // Taken out of the property FIRST: everything below can re-enter
        // through AppKit (ordering a window out runs delegate callbacks), and
        // a second pass finding the same window half-torn-down is how one
        // close became two.
        let window = detachedWindow
        detachedWindow = nil
        if let window {
            unwatch(window)
            window.delegate = nil
            window.contentView = nil
            window.orderOut(nil)
        }
        isReattaching = false
    }

    // MARK: Fullscreen (picture only — see decision 2)

    func toggleFullscreen() {
        if isMainFullscreen {
            closeFullscreenWindow()
        } else {
            openFullscreenWindow()
        }
    }

    private func openFullscreenWindow() {
        closeFullscreenWindow()
        // Nothing to fill a screen with: refuse rather than open a black wall.
        guard model.dcpPicture != nil else { return }

        // The screen the user is working on — the key window's if we can see
        // it, the main window's otherwise (NOT "the other screen": that is
        // what toggleSecondDisplay is for).
        let screen = NSApp.keyWindow?.screen
            ?? NSApp.mainWindow?.screen
            ?? NSScreen.main
            ?? NSScreen.screens[0]

        let window = makePictureWindow(on: screen)
        window.contentView = NSHostingView(rootView:
            FullscreenDCPView(windows: self, model: model, engine: engine) { [weak self] in
                self?.closeFullscreenWindow()
            })
        window.makeKeyAndOrderFront(nil)
        // Hide the menu bar and Dock. This window sits at `.normal` level —
        // the same as AlphaSub's — which is fine there because AlphaSub only
        // ever uses it on the SECOND display, where the menu bar is on the
        // other screen. On the main display the menu bar and Dock would sit on
        // top of the picture, which defeats the point of full screen.
        //
        // Both in one assignment: the menu bar may auto-hide only when the
        // Dock does, and inserting them one at a time asked AppKit for the
        // menu bar alone first.
        NSApp.presentationOptions = Self.optionsForFullscreen(NSApp.presentationOptions)
        fullscreenWindow = window
        isMainFullscreen = true
        watch(window) { [weak self] in
            guard let self, window === self.fullscreenWindow else { return }
            self.unwatch(window)
            self.fullscreenWindow = nil
            self.isMainFullscreen = false
            self.restorePresentationOptionsIfIdle()
        }
    }

    func closeFullscreenWindow() {
        // Every way out gives the menu bar back. Escape, ⌘F and the picture's
        // own exit button all come here, and this ordered the window out
        // without restoring the presentation options: only the window's
        // close callback did that, and ordering out never closes it — its
        // delegate was even removed just below. The menu bar then stayed on
        // auto-hide while AlphaDCP was in front (#38).
        defer { restorePresentationOptionsIfIdle() }
        guard let window = fullscreenWindow else { return }
        unwatch(window)
        fullscreenWindow = nil
        window.delegate = nil
        window.contentView = nil
        window.isReleasedWhenClosed = false
        window.orderOut(nil)
        isMainFullscreen = false
    }

    // MARK: Second display fullscreen

    func toggleSecondDisplay() {
        if isSecondDisplayActive {
            closeSecondDisplayWindow()
        } else {
            openSecondDisplayWindow()
        }
    }

    /// Ported from AlphaSub's `openSecondScreenFullscreen()` — including the
    /// "pick a display OTHER than the one the main window is on" logic.
    private func openSecondDisplayWindow() {
        closeSecondDisplayWindow()
        guard NSScreen.screens.count > 1 else {
            let alert = NSAlert()
            alert.messageText = String(localized: "No second display detected")
            alert.informativeText = String(localized: "Connect a second display to use this feature.")
            alert.alertStyle = .informational
            alert.runModal()
            return
        }

        let currentScreen = (NSApp.mainWindow ?? NSApp.keyWindow
            ?? NSApp.windows.first(where: { $0.isVisible && $0 !== secondDisplayWindow }))?.screen
        // A display chosen in Preferences wins — but only while it is actually
        // attached. Display identities change when monitors are re-plugged, and
        // honouring a stale one would send the picture to a screen that is not
        // there, which looks exactly like the feature being broken.
        let preferred = DCPMonitoringSettings.shared.secondDisplayUUID
            .flatMap { uuid in NSScreen.screens.first { Self.identifier(for: $0) == uuid } }
        let targetScreen = preferred
            ?? NSScreen.screens.first(where: { $0 !== currentScreen })
            ?? NSScreen.screens.dropFirst().first!

        // Query the target display's native mode so the log records what the
        // output actually adapts to (resolution + refresh).
        if let info = Self.displayMode(for: targetScreen) {
            NSLog("AlphaDCP: second-display fullscreen → %.0f×%.0f px @ %.3g Hz (%.0f×%.0f pt, scale %.2g)",
                  info.pixelSize.width, info.pixelSize.height, info.refreshHz,
                  targetScreen.frame.width, targetScreen.frame.height, targetScreen.backingScaleFactor)
        }

        let window = makePictureWindow(on: targetScreen)
        window.contentView = NSHostingView(rootView:
            FullscreenDCPView(windows: self, model: model, engine: engine) { [weak self] in
                self?.closeSecondDisplayWindow()
            })
        window.makeKeyAndOrderFront(nil)
        secondDisplayWindow = window
        isSecondDisplayActive = true
        watch(window) { [weak self] in
            guard let self, window === self.secondDisplayWindow else { return }
            self.unwatch(window)
            self.secondDisplayWindow = nil
            self.restorePresentationOptionsIfIdle()
            self.isSecondDisplayActive = false
        }
    }

    func closeSecondDisplayWindow() {
        defer { restorePresentationOptionsIfIdle() }
        guard let window = secondDisplayWindow else { return }
        unwatch(window)
        secondDisplayWindow = nil
        window.delegate = nil
        window.contentView = nil
        window.isReleasedWhenClosed = false
        window.orderOut(nil)
        isSecondDisplayActive = false
    }

    // MARK: Shared window plumbing

    /// A picture-only window covering a WHOLE screen, edge to edge.
    ///
    /// The previous version was a titled window sized to `screen.frame`, and it
    /// did not cover the screen: AppKit's `constrainFrameRect(_:to:)` clamps a
    /// titled window so its title bar stays clear of the menu bar, so the frame
    /// was pushed down and the bottom of the picture fell off the display.
    /// Hiding the title bar does not help — the constraint is applied to any
    /// window carrying `.titled`.
    ///
    /// This is what QuickTime and VLC do instead: a genuinely borderless
    /// window that overrides the constraint and declares itself able to become
    /// key. `.borderless` normally cannot take key status — the reason the
    /// titled version was chosen — but that is fixed by overriding
    /// `canBecomeKey`/`canBecomeMain`, which is the standard remedy, not a
    /// workaround.
    private func makePictureWindow(on screen: NSScreen) -> NSWindow {
        let rect = screen.frame
        let window = PictureWindow(contentRect: rect,
                                   styleMask: [.borderless],
                                   backing: .buffered, defer: false, screen: screen)
        window.setFrame(rect, display: false)
        window.isMovable = false
        window.isOpaque = true
        window.backgroundColor = .black
        window.hasShadow = false
        // Above the menu bar rather than merely full-screen-sized. Combined
        // with the presentation options this is what makes it read as real
        // full screen instead of a very large window.
        window.level = .init(Int(CGWindowLevelForKey(.mainMenuWindow)) + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenDisallowsTiling]
        // Same reason as the floating window's: these are closed from a
        // delegate callback that hops through a Task, so a self-releasing
        // window would be gone by the time the handler ran.
        window.isReleasedWhenClosed = false
        return window
    }

    /// Give the menu bar and Dock back, but only once no picture window still
    /// wants them hidden — closing one of two must not restore chrome over the
    /// other.
    private func restorePresentationOptionsIfIdle() {
        let restored = Self.optionsAfterClosing(NSApp.presentationOptions,
                                                pictureWindowsOpen: fullscreenWindow != nil
                                                    || secondDisplayWindow != nil)
        if restored != NSApp.presentationOptions { NSApp.presentationOptions = restored }
    }

    /// What full screen asks of the menu bar and the Dock: both auto-hide.
    nonisolated static func optionsForFullscreen(
        _ current: NSApplication.PresentationOptions) -> NSApplication.PresentationOptions {
        current.union([.autoHideDock, .autoHideMenuBar])
    }

    /// The options once a picture window has gone: unchanged while another
    /// one is still up, otherwise without the two full screen added — and
    /// nothing else touched.
    nonisolated static func optionsAfterClosing(
        _ current: NSApplication.PresentationOptions,
        pictureWindowsOpen: Bool) -> NSApplication.PresentationOptions {
        pictureWindowsOpen ? current : current.subtracting([.autoHideMenuBar, .autoHideDock])
    }

    private func watch(_ window: NSWindow, onClose: @escaping @MainActor () -> Void) {
        let delegate = PlayerWindowDelegate(onClose: onClose)
        window.delegate = delegate
        windowDelegates[ObjectIdentifier(window)] = delegate
    }

    private func unwatch(_ window: NSWindow) {
        windowDelegates.removeValue(forKey: ObjectIdentifier(window))
    }

    /// Ported from AlphaSub's `displayMode(for:)` — the display's native pixel
    /// size and refresh rate, with the AppKit fallback for panels that report
    /// 0 Hz through CoreGraphics.
    /// Stable-enough identity for a screen, matching what the Preferences
    /// picker stores. `NSScreen` exposes no public UUID, so the CoreGraphics
    /// display ID is used; it survives sleep and relaunch but not necessarily
    /// re-plugging, which is why the caller treats a miss as "not attached"
    /// rather than an error.
    static func identifier(for screen: NSScreen) -> String {
        guard let number = screen.deviceDescription[
            NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        else { return screen.localizedName }
        return "display-\(number.uint32Value)"
    }

    private static func displayMode(for screen: NSScreen) -> (pixelSize: CGSize, refreshHz: Double)? {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let mode = CGDisplayCopyDisplayMode(CGDirectDisplayID(number.uint32Value)) else { return nil }
        var hz = mode.refreshRate
        if hz == 0 { hz = Double(screen.maximumFramesPerSecond) }
        return (CGSize(width: mode.pixelWidth, height: mode.pixelHeight), hz)
    }

    // MARK: Transport keys
    //
    // One local monitor serves every player window (and ⌘F on the main
    // window). A monitor rather than NSView.keyDown because SwiftUI buttons
    // inside the window can hold first responder, which would silently kill
    // the space bar exactly when the user reaches for it.
    //
    // The keys drive the SAME PlaybackEngine as the main window — there is one
    // clock in this app and it stays that way.

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            // Local key events are delivered on the main thread, so no actor
            // crossing actually happens; the box only satisfies the SDK's
            // @Sendable closure requirement (NSEvent is not Sendable). The
            // handler answers Bool rather than NSEvent? for the same reason.
            let boxed = UnsafeSendableBox(event)
            let consumed = MainActor.assumeIsolated { self.handleKeyDown(boxed.value) }
            return consumed ? nil : event
        }
    }

    /// Returns true when the event was consumed (and must not propagate).
    /// True while a text field or text view has the keyboard.
    ///
    /// Without this the space bar would start playback instead of typing a
    /// space into a CPL title. A field editor is an NSTextView owned by the
    /// window, so testing for NSTextView covers both it and a real text view.
    private static func isEditingText(in window: NSWindow) -> Bool {
        guard let responder = window.firstResponder else { return false }
        if let text = responder as? NSTextView { return text.isEditable }
        return responder is NSTextField
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        guard let window = event.window else { return false }
        let isPlayerWindow = window === detachedWindow
            || window === fullscreenWindow
            || window === secondDisplayWindow
        let isMainWindow = window === NSApp.mainWindow
        guard isPlayerWindow || isMainWindow else { return false }

        // ⌘F toggles the PICTURE fullscreen — never the app window (decision 2).
        if event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers == "f" {
            toggleFullscreen()
            return true
        }

        // The transport keys belong to the timeline while the timeline is on
        // screen: it owns space/J/K/L along with ⌘B, M and the tool keys, and
        // taking them from it here would split one keymap across two files.
        //
        // Folded, there is no timeline to own them and the shortcuts simply
        // died — you could see the mini timeline and scrub it with the mouse,
        // but not start playback from the keyboard. So the main window listens
        // for exactly the four transport keys, and only while the pane it
        // would otherwise defer to is folded away.
        if isMainWindow, !isPlayerWindow {
            guard UserDefaults.standard.bool(forKey: PaneFoldKey.centre),
                  !Self.isEditingText(in: window)
            else { return false }
        } else {
            guard isPlayerWindow else { return false }
        }

        // Escape leaves a fullscreen-style window. The floating window keeps
        // its title-bar close button; Esc closing a utility window would
        // surprise.
        if event.keyCode == 53 {
            if window === fullscreenWindow { closeFullscreenWindow(); return true }
            if window === secondDisplayWindow { closeSecondDisplayWindow(); return true }
            return false
        }

        guard !event.modifierFlags.contains(.command), engine.isVideoLoaded else { return false }

        switch event.charactersIgnoringModifiers {
        case " ", "k": model.togglePlayPause(); return true
        case "j": model.shuttleReverse(); return true
        case "l": model.shuttleForward(); return true
        default: break
        }
        switch event.keyCode {
        case 123: model.stepBackward(); return true   // ←
        case 124: model.stepForward(); return true    // →
        default: return false
        }
    }
}

// MARK: - Window delegate

/// Hands a non-Sendable value across a closure the SDK marks @Sendable when
/// no thread crossing actually occurs (see installKeyMonitor).
private struct UnsafeSendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

/// Reports a window-system close (traffic light, ⌘W, window server) back to
/// the controller as a plain closure, so each window kind decides what
/// "closed from the outside" means (reattach vs. simply gone).
/// Borderless, key-capable, and unconstrained.
///
/// Two overrides, each fixing one half of why a plain window cannot go truly
/// full screen:
///
///   * `constrainFrameRect` — AppKit otherwise pushes any window down so it
///     does not sit under the menu bar. Returning the rect unchanged is what
///     lets the frame actually equal `screen.frame`.
///   * `canBecomeKey`/`canBecomeMain` — a `.borderless` window refuses key
///     status by default, which would leave the transport keys dead.
private final class PictureWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

private final class PlayerWindowDelegate: NSObject, NSWindowDelegate {
    private let onClose: @MainActor () -> Void

    init(onClose: @escaping @MainActor () -> Void) {
        self.onClose = onClose
    }

    func windowWillClose(_ notification: Notification) {
        Task { @MainActor [onClose] in onClose() }
    }
}

// MARK: - Shared picture + subtitle content

/// The decoded picture with its subtitle overlays — identical content in
/// every host, extracted so the three window kinds cannot drift apart.
private struct DCPPlayerPictureView: View {
    @ObservedObject var windows: DCPPlayerWindows
    @ObservedObject var model: AlphaDCPModel
    @ObservedObject var engine: PlaybackEngine

    var body: some View {
        if let player = model.dcpPicture {
            DCPPictureHostView(player: player, engine: engine)
                .overlay {
                    ForEach(windows.subtitleLayers) { layer in
                        DCPRenderedSubtitleOverlay(cues: layer.cues,
                                           currentTime: reelOverlayTime(engine.subtitleClock, editRate: engine.frameRate.value),
                                           track: layer.track,
                                           style: AlphaDCPModel.overlayStyle(from: layer.style),
                                           timeOffset: layer.timeOffset,
                                           videoAspect: windows.pictureAspect,
                                           storedPictureSize: windows.pictureAreas?.stored,
                                           activePictureSize: windows.pictureAreas?.active)
                    }
                }
        } else {
            Text("No picture open")
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Mirror-in-main toggle

/// The MAIN switch: whether the main window keeps decoding and showing the
/// picture while a player window is up. Reads as a lit/tripped breaker —
/// accent when the main window is live, dark when the decode is freed.
private struct MirrorInMainToggle: View {
    @ObservedObject var windows: DCPPlayerWindows

    var body: some View {
        Button { windows.mirrorsInMainWindow.toggle() } label: {
            Text("MAIN")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(windows.mirrorsInMainWindow
                            ? Color.accentColor.opacity(0.85)
                            : Color.black.opacity(0.5),
                            in: Capsule())
        }
        .buttonStyle(.plain)
        .help(windows.mirrorsInMainWindow
              ? "Picture also plays in the main window — click to free that decode"
              : "Main window picture is off — click to keep it playing there too")
    }
}

// MARK: - Progress bar

/// Click/drag-to-seek position bar, mirrored from AlphaSub's PlayerProgressBar
/// (AlphaSub app target, not importable): elapsed and total timecode flanking
/// a capsule that grows on hover. Pure presentation — all seek logic is in
/// PlaybackEngine.
/// Internal, not file-private: the main window borrows it whenever the
/// timeline pane is folded away and the player has to carry position on its
/// own. See `PlayerArea.foldedTimelineChrome`.
struct DCPPlayerProgressBar: View {
    /// Seeks go through the model, which refuses them while the sound of the
    /// composition on screen is not in the transport yet.
    let model: AlphaDCPModel
    @ObservedObject var engine: PlaybackEngine
    var compact = true
    /// Lets the fullscreen host keep its auto-hiding controls visible while scrubbing.
    var onScrubActivity: (() -> Void)? = nil

    @State private var isDragging = false
    @State private var isHovering = false

    private var barHeight: CGFloat { (isHovering || isDragging) ? 6 : 4 }

    var body: some View {
        HStack(spacing: 8) {
            // Live clock, not the published timecode — see SmoothTimecodeLabel.
            // This one sits over the picture in fullscreen, where a readout
            // that stutters against a smooth image is most obvious.
            SmoothTimecodeLabel(
                engine: engine,
                font: .monospacedSystemFont(ofSize: compact ? 10 : 13, weight: .regular),
                color: NSColor.white.withAlphaComponent(0.85))
                .fixedSize()

            GeometryReader { geo in
                let frac = PlayerMath.fraction(time: engine.currentTime,
                                               duration: engine.duration)
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.25))
                        .frame(height: barHeight)
                    Capsule().fill(.white.opacity(0.9))
                        .frame(width: geo.size.width * frac, height: barHeight)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())   // full 22 pt hit target
                .gesture(
                    DragGesture(minimumDistance: 0)   // 0 ⇒ plain clicks seek too
                        .onChanged { v in
                            if !isDragging {
                                isDragging = true
                                model.beginScrubbing()
                            }
                            onScrubActivity?()
                            model.scrub(to: PlayerMath.time(atX: v.location.x,
                                                             width: geo.size.width,
                                                             duration: engine.duration))
                        }
                        .onEnded { _ in
                            isDragging = false
                            model.endScrubbing()
                        }
                )
            }
            .frame(height: 22)
            .onHover { isHovering = $0 }

            Text(Timecode.fromSeconds(engine.duration, frameRate: engine.frameRate).smpteString)
                .font(.system(size: compact ? 10 : 13, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.6))
        }
        .disabled(!engine.isVideoLoaded)
    }
}

// MARK: - Reel-local timecode, under the position

/// Sits directly beneath the progress bar's current time, at the same size, so
/// composition time and reel time read as one stacked pair rather than as two
/// unrelated numbers at opposite corners of the screen.
struct DCPReelTimecodeRow: View {
    @ObservedObject var engine: PlaybackEngine
    var compact = false

    /// The reel the playhead is in — derived from the engine's own boundaries
    /// with the same tolerance its reel-local string uses, so the number and
    /// the colour cannot name different reels.
    private var reelIndex: Int {
        let now = engine.currentTime
        guard !engine.reelBoundaries.isEmpty else { return 0 }
        return engine.reelBoundaries.lastIndex { now >= $0.start - 1e-6 } ?? 0
    }

    var body: some View {
        HStack(spacing: 8) {
            if let local = engine.reelLocalTimecodeString {
                Text(local)
                    .font(.system(size: compact ? 10 : 13, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(DCPPalette.reel(reelIndex))
                    .help("Reel-local timecode")
            }
            Spacer()
        }
    }
}

// MARK: - Shared transport buttons

/// J / K / L as on-screen buttons, for the mouse-only moments. The keyboard
/// shuttle is in DCPPlayerWindows.handleKeyDown; these drive the same engine.
private struct DCPTransportButtons: View {
    @ObservedObject var model: AlphaDCPModel
    @ObservedObject var engine: PlaybackEngine
    var large = false

    var body: some View {
        HStack(spacing: large ? 24 : 4) {
            Button { model.shuttleReverse() } label: {
                Image(systemName: "backward.fill")
                    .font(large ? .title2 : .body)
                    .foregroundColor(.white.opacity(0.8))
            }
            .help("Shuttle reverse (J)")

            Button { model.togglePlayPause() } label: {
                Image(systemName: engine.direction == .paused ? "play.fill" : "pause.fill")
                    .font(large ? .title : .body)
                    .foregroundColor(.white)
            }
            .help("Play / pause (K or space)")

            Button { model.shuttleForward() } label: {
                Image(systemName: "forward.fill")
                    .font(large ? .title2 : .body)
                    .foregroundColor(.white.opacity(0.8))
            }
            .help("Shuttle forward (L)")
        }
        .buttonStyle(.plain)
        .disabled(!engine.isVideoLoaded || model.isWaitingForSound)
    }
}

// MARK: - Detached (floating) window content

private struct DetachedDCPPlayerView: View {
    @ObservedObject var windows: DCPPlayerWindows
    @ObservedObject var model: AlphaDCPModel
    @ObservedObject var engine: PlaybackEngine

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                DCPPlayerPictureView(windows: windows, model: model, engine: engine)

                VStack {
                    HStack {
                        Button(action: { windows.reattach() }) {
                            Image(systemName: "arrow.down.right.and.arrow.up.left.rectangle")
                                .foregroundColor(.white.opacity(0.6))
                                .padding(8)
                                .background(Color.black.opacity(0.4))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help("Reattach video player")
                        Spacer()
                        MirrorInMainToggle(windows: windows)
                        Button(action: { windows.toggleFullscreen() }) {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .foregroundColor(.white.opacity(0.6))
                                .padding(8)
                                .background(Color.black.opacity(0.4))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help("Enter full screen (⌘F)")
                    }
                    Spacer()
                }
                .padding(8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            // The AlphaSub-style chrome the floating window was missing: a
            // scrubbable position bar, the mini timeline, and transport.
            VStack(spacing: 4) {
                DCPPlayerProgressBar(model: model, engine: engine, compact: true)
                DCPReelTimecodeRow(engine: engine, compact: true)
                MiniTimeline(composition: windows.compositionProvider?(),
                             cueSpans: windows.cueSpans,
                             currentTime: engine.currentTime,
                             duration: engine.duration,
                             frameRate: engine.frameRate,
                             onSeek: { model.seek(to: $0) })
                    .padding(.horizontal, 12)
                DCPTransportButtons(model: model, engine: engine)
            }
            .padding(.vertical, 6)
            .background(Color.black)
        }
        .background(Color.black)
    }
}

// MARK: - Fullscreen / second-display content

/// Picture-only fullscreen (decision 2), used by BOTH the on-this-screen
/// fullscreen and the second-display output. Lays out like AlphaSub's
/// FullscreenVideoPlayer: auto-hiding controls, the progress bar, the mini
/// timeline and the JKL row. The exit affordance is the ✕ button, Escape,
/// or ⌘F — all three call `onExit`.
private struct FullscreenDCPView: View {
    @ObservedObject var windows: DCPPlayerWindows
    @ObservedObject var model: AlphaDCPModel
    @ObservedObject var engine: PlaybackEngine
    let onExit: () -> Void

    @State private var showControls = true
    @State private var hideTimer: Timer?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                DCPPlayerPictureView(windows: windows, model: model, engine: engine)

                if showControls {
                    controls
                        .transition(.opacity)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .onAppear { currentHeight = geo.size.height }
            .onChange(of: geo.size.height) { _, h in currentHeight = h }
        }
        .background(Color.black)
        .onAppear { scheduleHideControls() }
        // Reveal by where the pointer IS, not merely that it moved. The
        // transport lives at the bottom of the frame, so that is where
        // reaching for it means something: hovering the bottom band shows it
        // and holds it open, and the top band shows the exit and mirror
        // controls that live up there. Moving across the middle of the
        // picture leaves it alone — which is the point, since the picture is
        // what you are looking at.
        .onContinuousHover { phase in
            guard case .active(let point) = phase else {
                scheduleHideControls()
                return
            }
            let height = currentHeight
            guard height > 0 else { return }
            let band = max(80, height * 0.18)
            let nearBottom = point.y >= height - band
            let nearTop = point.y <= band

            if nearBottom || nearTop {
                showControls = true
                hideTimer?.invalidate()      // hold open while the pointer stays
                hideTimer = nil
            } else if showControls {
                scheduleHideControls()
            }
        }
    }

    /// The view's current height, captured from the geometry reader so the
    /// hover bands scale with the screen rather than being a fixed guess.
    @State private var currentHeight: CGFloat = 0

    @ViewBuilder
    private var controls: some View {
        VStack {
            HStack {
                Button(action: onExit) {
                    Image(systemName: "xmark")
                        .foregroundColor(.white.opacity(0.8))
                        .padding(10)
                        .background(Color.black.opacity(0.5))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Exit full screen (Esc or ⌘F)")

                MirrorInMainToggle(windows: windows)

                Spacer()
                // No timecode here: the progress bar carries it, and two
                // readouts of the same number a screen apart is one to
                // cross-check against rather than read.
            }
            .padding(16)

            Spacer()

            VStack(spacing: 8) {
                DCPPlayerProgressBar(model: model, engine: engine,
                                     compact: false,
                                     onScrubActivity: {
                                         showControls = true
                                         scheduleHideControls()
                                     })
                DCPReelTimecodeRow(engine: engine)
                MiniTimeline(composition: windows.compositionProvider?(),
                             cueSpans: windows.cueSpans,
                             currentTime: engine.currentTime,
                             duration: engine.duration,
                             frameRate: engine.frameRate,
                             onSeek: { model.seek(to: $0) })
                    .padding(.horizontal, 12)
                DCPTransportButtons(model: model, engine: engine, large: true)
            }
            .padding(.horizontal, 40)
            .padding(.bottom, 24)
            .background(
                LinearGradient(colors: [.clear, .black.opacity(0.6)],
                               startPoint: .top, endPoint: .bottom)
                    .allowsHitTesting(false)
            )
        }
    }

    private func scheduleHideControls() {
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: false) { _ in
            withAnimation(.easeInOut(duration: 0.5)) {
                showControls = false
            }
        }
    }
}


/// The main window's player windows, for the menus: Video Output ▸ Play on
/// Second Display reaches them here. Forwards their changes, so the menu's
/// checkmark follows the second display however it was started.
@MainActor
final class DCPPlayerWindowsHub: ObservableObject {
    static let shared = DCPPlayerWindowsHub()
    @Published private(set) var windows: DCPPlayerWindows?
    private var forwarding: AnyCancellable?

    func register(_ windows: DCPPlayerWindows) {
        guard self.windows !== windows else { return }
        self.windows = windows
        forwarding = windows.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }
}
