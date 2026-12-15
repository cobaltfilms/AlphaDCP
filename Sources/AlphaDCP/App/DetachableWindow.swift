import SwiftUI
import AppKit
import Combine

// MARK: - Panels that can leave the window
//
// A 14-inch screen cannot hold a navigator, a player, a timeline, an inspector
// AND a subtitle table side by side. Wedging one more column in does not make
// it fit; it clips every column so nothing is usable, which is exactly what
// happened to the subtitle inspector.
//
// So panels tear off. A detached panel is a real `NSWindow`: resizable,
// movable, its own place in the window menu, and its frame remembered between
// launches. Inline it is a tab. Both come from the same view — nothing is
// written twice, so the two can never drift apart.
//
// AppKit rather than a SwiftUI `WindowGroup`: this app deliberately uses a
// single `Window` scene (a `WindowGroup` opens a duplicate main window per
// document, which is wrong for a one-project-at-a-time tool), and secondary
// SwiftUI scenes cannot be opened programmatically from within it without
// bringing that whole model along.
//
// Two failure modes shaped the implementation below:
//
// 1. Layout. The first version set a bare `NSHostingView` as the window's
//    `contentView` and gave the window `.fullSizeContentView`. The content
//    extended under the transparent title bar (the inspector's own header
//    landed under the traffic-light buttons), and the hosting view had no
//    sizing anchor, so the content did not track window resizes. The window
//    now hosts an `NSHostingController` as its `contentViewController` — the
//    arrangement AppKit actually manages — and the style mask keeps a normal
//    title bar, so the content rect starts below it by construction.
//
// 2. Stale content. The content builder used to be invoked exactly once, at
//    detach time; the resulting view tree was a snapshot. After the project
//    was closed and another opened, a detached panel still showed (and
//    edited) the dead store. The builder is now retained and re-invoked
//    whenever the caller's `invalidation` publisher fires, with `.id` forcing
//    a fresh view tree so no `@State` survives from the previous context.
//    Callers must therefore resolve their store *inside* the builder (read
//    `model.store` at invocation time), not capture it. A controller-wide
//    `invalidateContents()` rebuilds every panel at once.

@MainActor
final class DetachedPanelController: ObservableObject {

    /// Identifiers of panels currently torn off.
    @Published private(set) var detached: Set<String> = []

    private var windows: [String: NSWindow] = [:]
    private var observers: [String: NSObjectProtocol] = [:]
    private var coordinators: [String: PanelRebuildCoordinator] = [:]

    /// Tear a panel off into its own window, or bring it forward if it is
    /// already out.
    ///
    /// - Parameter onClose: Called once when the window closes, however it
    ///   is closed — for what must not outlive it (a meter's display timer),
    ///   rather than trusting the view's `onDisappear`.
    /// - Parameter invalidation: Fires when the context the content was built
    ///   against has been replaced — typically the project's store. On each
    ///   fire the panel's view tree is rebuilt from `content`, so `content`
    ///   must resolve its data at invocation time rather than closing over a
    ///   store instance. `nil` means the content is built once and never
    ///   rebuilt, which is only correct for truly static panels.
    func detach<Content: View>(id: String,
                               title: String,
                               defaultSize: CGSize = CGSize(width: 720, height: 520),
                               invalidation: AnyPublisher<Void, Never>? = nil,
                               onClose: (() -> Void)? = nil,
                               @ViewBuilder content: @escaping () -> Content) {
        if let existing = windows[id] {
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let coordinator = PanelRebuildCoordinator(invalidation: invalidation)
        let hostingController = NSHostingController(
            rootView: PanelRootView(coordinator: coordinator, builder: content))

        let window = Self.makePanelWindow(title: title, size: defaultSize)
        window.contentViewController = hostingController
        // The hosting controller may propose its own fitting size when it is
        // installed; `defaultSize` is what the caller asked for, so restate
        // it after the install.
        window.setContentSize(defaultSize)
        window.contentMinSize = NSSize(width: 440, height: 280)

        // Remember where the user put it. `setFrameAutosaveName` restores the
        // frame only if it has been saved before, so the first open still
        // honours `defaultSize` and centres.
        let autosave = "AlphaDCP.panel.\(id)"
        if !window.setFrameAutosaveName(autosave) {
            window.center()
        }

        // Closing the window re-docks the panel rather than losing it. Without
        // this the tab would stay hidden with no way to bring it back.
        observers[id] = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    onClose?()
                    self?.forget(id)
                }
            }

        windows[id] = window
        coordinators[id] = coordinator
        detached.insert(id)
        window.makeKeyAndOrderFront(nil)
    }

    /// The window a panel is torn off into.
    ///
    /// A floating panel, not a document window: an ordinary window went behind
    /// the main one at the first click there, and a panel lost behind a
    /// full-screen-sized window is a panel nobody finds again (#25). Floating
    /// keeps it above every window of this app; hiding on deactivation keeps it
    /// from floating over other applications as well.
    ///
    /// A normal title bar, deliberately: with `.fullSizeContentView` the
    /// content rect covers the title-bar area and the panel's own header
    /// slides under the traffic-light buttons.
    static func makePanelWindow(title: String, size: CGSize) -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false)
        panel.title = title
        panel.isReleasedWhenClosed = false      // we hold it; AppKit must not free it
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = true
        // Its text fields and tables take the keyboard like any window's.
        panel.becomesKeyOnlyIfNeeded = false
        return panel
    }

    /// Bring a panel back into the main window.
    func reattach(id: String) {
        windows[id]?.close()     // the close observer does the bookkeeping
    }

    /// Rebuild every detached panel from its retained content builder.
    ///
    /// Call this when the project is closed or replaced: builders that resolve
    /// the store lazily rebind to the new one, and no panel keeps showing — or
    /// worse, editing — a store the document no longer owns. Panels detached
    /// without an `invalidation` publisher are rebuilt here too.
    func invalidateContents() {
        for coordinator in coordinators.values {
            coordinator.bump()
        }
    }

    func isDetached(_ id: String) -> Bool { detached.contains(id) }

    /// Bring a torn-off panel's window forward, out of the Dock if it was
    /// minimised; nothing if it is docked.
    func bringForward(id: String) {
        guard let window = windows[id] else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    private func forget(_ id: String) {
        if let observer = observers.removeValue(forKey: id) {
            NotificationCenter.default.removeObserver(observer)
        }
        coordinators.removeValue(forKey: id)
        windows.removeValue(forKey: id)
        detached.remove(id)
    }
}

// MARK: - Rebuild plumbing

/// Per-panel rebuild trigger. Bumping `generation` makes `PanelRootView`
/// re-invoke the retained content builder and swap the whole view tree.
@MainActor
private final class PanelRebuildCoordinator: ObservableObject {
    @Published private(set) var generation = 0
    private var cancellable: AnyCancellable?

    init(invalidation: AnyPublisher<Void, Never>?) {
        cancellable = invalidation?.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.bump() }
        }
    }

    func bump() {
        generation += 1
    }
}

/// The detached window's root view: whatever the retained builder produces,
/// keyed by the rebuild generation.
///
/// The `.id` is the important part. Without it SwiftUI would diff the new
/// content against the old tree and carry `@State` across a rebuild — state
/// that belonged to the previous project and must not leak into the next.
private struct PanelRootView<Content: View>: View {
    @ObservedObject var coordinator: PanelRebuildCoordinator
    let builder: () -> Content

    var body: some View {
        builder().id(coordinator.generation)
    }
}

// MARK: - The tear-off control

/// The small button that sends a panel to its own window.
///
/// Deliberately always visible rather than appearing on hover: a control you
/// have to discover by accident is one most people never find, and on a small
/// screen this is the affordance that makes the app usable at all.
struct DetachButton: View {
    let isDetached: Bool
    /// When set, the button answers in a square this wide around its glyph,
    /// not on the glyph alone — beside the scope strip's settings button,
    /// which answers in its 20 pt box.
    var hitSide: CGFloat? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            // Out uses the same glyph AlphaSub's detachable video player does,
            // so the gesture reads the same across both apps; in is its
            // mirror. A different icon for the same action in two apps of one
            // suite is a small thing that makes them feel unrelated.
            if let hitSide {
                glyph
                    .frame(width: hitSide, height: hitSide)
                    .contentShape(Rectangle())
            } else {
                glyph
            }
        }
        .buttonStyle(.borderless)
        .help(isDetached ? "Bring back into the main window" : "Open in a separate window")
    }

    private var glyph: some View {
        Image(systemName: isDetached ? "rectangle.on.rectangle" : "macwindow.on.rectangle")
    }
}
