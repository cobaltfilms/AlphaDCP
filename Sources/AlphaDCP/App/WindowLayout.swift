import SwiftUI
import AppKit

// MARK: - The window as the operator left it
//
// A layout is a preference of the Mac, not of the project: nothing here goes
// into an `.alphadcp` file, and opening last month's project on another
// station shows that station's layout. Before this, the folds of the three
// panes and the meters and scopes came back at launch, and everything else —
// the widths of the side panes, the height of the timeline, the tab each pane
// showed, the findings drawer — was back to its default every time
// (GitHub issue cobaltfilms/AlphaDCP#26).
//
// One store, one defaults key, for what had no key yet. The folds and the
// meters/scopes keep their own keys, because `@AppStorage` reads them in the
// player, the menu and the key monitor; the store owns their list so Reset
// Layout clears them too. The frames of torn-off panels are AppKit's own
// autosave (`DetachedPanelController`), cleared by prefix.

/// Defaults keys of the player's instrument panels, read by the View menu and
/// by the player. One spelling, for the reason `PaneFoldKey` gives.
enum PanelVisibilityKey {
    static let audioMeters = "dcp.showAudioMeters"
    static let videoScopes = "dcp.showVideoScopes"
    /// Where the audio meters sit (`AudioMeterPlacement`). Its own key for
    /// the reason the meters' visibility has one: the player, the inspector
    /// and the View menu each read it through `@AppStorage`.
    static let audioMetersPlacement = "dcp.audioMetersPlacement"
}

/// Where the audio meters are shown in the main window (#24, #27).
///
/// Beside the viewer, vertical, is where they have always been and stays the
/// default: a station that never chooses sees nothing move. The bottom of the
/// inspector, horizontal, gives the picture its width back.
enum AudioMeterPlacement: String, CaseIterable {
    case viewer
    case inspector

    static let `default` = AudioMeterPlacement.viewer

    /// Where the meters are actually drawn. The bottom of a FOLDED inspector
    /// is nowhere, so the meters are then beside the viewer: a lit toggle
    /// always has meters on screen, whether the inspector was folded by hand,
    /// at launch, or by Reset Layout.
    static func effective(chosen: AudioMeterPlacement, inspectorFolded: Bool) -> AudioMeterPlacement {
        chosen == .inspector && inspectorFolded ? .viewer : chosen
    }
}

/// The inspector's fold, as the meters ask for it (#24).
///
/// With the bottom of the inspector chosen and the inspector folded, turning
/// the meters on — or choosing that place while they are on — unfolds it,
/// and remembers having done so. Turning the meters off, or choosing beside
/// the viewer again, folds it back as it was found. Folding or unfolding it
/// by hand in between makes it the operator's again: nothing is folded
/// behind their back. Pure, so the rule is tested without a window.
struct InspectorMeterFold: Equatable {
    /// The inspector was unfolded for the meters and not touched since.
    private(set) var unfoldedForMeters = false
    /// The fold this rule last asked for, to tell its own change from the
    /// operator's when the fold is reported back.
    private var requested: Bool?

    /// The meters' visibility or place changed. Returns the fold the
    /// inspector must take, or nil to leave it as it is.
    mutating func metersChanged(shown: Bool, placement: AudioMeterPlacement,
                                inspectorFolded: Bool) -> Bool? {
        if shown, placement == .inspector {
            guard inspectorFolded else { return nil }
            unfoldedForMeters = true
            requested = false
            return false
        }
        guard unfoldedForMeters else { return nil }
        unfoldedForMeters = false
        guard !inspectorFolded else { return nil }
        requested = true
        return true
    }

    /// The inspector's fold changed, by this rule or by hand.
    mutating func inspectorFoldChanged(to folded: Bool) {
        if requested == folded {
            requested = nil
            return
        }
        requested = nil
        unfoldedForMeters = false
    }
}

/// A pane size the store remembers, with the bounds the window declares for it.
enum LayoutExtent: String, CaseIterable {
    case navigatorWidth, inspectorWidth, timelineHeight

    /// The pane's own minimum, as its `.frame` declares it.
    var minimum: CGFloat {
        switch self {
        case .navigatorWidth: return 220
        case .inspectorWidth: return 280
        case .timelineHeight: return 180
        }
    }

    /// The ideal its `.frame` declares — used by Reset Layout only for a pane
    /// that was folded when the window opened, whose default size was never
    /// seen.
    var ideal: CGFloat {
        switch self {
        case .navigatorWidth: return 260
        case .inspectorWidth: return 320
        case .timelineHeight: return 260
        }
    }
}

/// The main window's size the first time it opens on a Mac — no frame saved
/// yet, a fresh preferences domain. None was declared, so SwiftUI opened it
/// at the content's minimum, 900 × 560: narrower than the three panes'
/// minimums side by side (220 + 420 + 280), and the navigator's and the
/// timeline's texts were cut. Large enough for the panes at their ideal
/// sizes; SwiftUI fits it to a smaller screen.
enum MainWindowSize {
    static let initial = CGSize(width: 1280, height: 800)
}

/// The tabbed panes whose selected tab is remembered.
enum LayoutTab: String, CaseIterable {
    case navigator, centre, inspector

    /// The tab a pane shows when the tabs it offers change: `current` if it
    /// is still there, else the first that is. Never a jump back to the
    /// remembered tab — that is shown at launch and when a project is
    /// opened, not when it reappears while the operator works in another.
    static func standIn<Tab: Equatable>(for current: Tab, available: [Tab], fallback: Tab) -> Tab {
        available.contains(current) ? current : (available.first ?? fallback)
    }

    /// The tab shown when a project is opened: the remembered one if this
    /// project has it, else the first it has. The remembered choice itself
    /// is left as it is, for the next project.
    static func restored<Tab: Equatable>(_ remembered: Tab, available: [Tab], fallback: Tab) -> Tab {
        standIn(for: remembered, available: available, fallback: fallback)
    }
}

/// What the store holds, as plain values. Anything unreadable in the stored
/// dictionary — a hand-edited plist, a key from a later build — is dropped
/// rather than trusted.
struct WindowLayout: Equatable {
    var extents: [LayoutExtent: Double] = [:]
    var tabs: [LayoutTab: String] = [:]
    var findingsDrawerOpen: Bool?
    /// The Composition pane under the viewer shows its CPLs as a list rather
    /// than as tabs. Nil is the tabs, the default.
    var compositionListShown: Bool?

    /// Sizes no screen has: a corrupt value must not reach a split view.
    static let largestExtent: Double = 20_000

    init() {}

    init(dictionary: [String: Any]) {
        if let sizes = dictionary["extents"] as? [String: Any] {
            for (key, value) in sizes {
                guard let extent = LayoutExtent(rawValue: key),
                      let number = (value as? NSNumber)?.doubleValue,
                      number.isFinite, number > 0, number <= Self.largestExtent else { continue }
                extents[extent] = number
            }
        }
        if let names = dictionary["tabs"] as? [String: Any] {
            for (key, value) in names {
                guard let tab = LayoutTab(rawValue: key), let name = value as? String else { continue }
                tabs[tab] = name
            }
        }
        findingsDrawerOpen = dictionary["findingsDrawerOpen"] as? Bool
        compositionListShown = dictionary["compositionListShown"] as? Bool
    }

    var dictionary: [String: Any] {
        var result: [String: Any] = [:]
        if !extents.isEmpty {
            result["extents"] = Dictionary(uniqueKeysWithValues: extents.map { ($0.key.rawValue, $0.value) })
        }
        if !tabs.isEmpty {
            result["tabs"] = Dictionary(uniqueKeysWithValues: tabs.map { ($0.key.rawValue, $0.value) })
        }
        if let findingsDrawerOpen { result["findingsDrawerOpen"] = findingsDrawerOpen }
        if let compositionListShown { result["compositionListShown"] = compositionListShown }
        return result
    }
}

@MainActor
final class WindowLayoutStore {
    static let shared = WindowLayoutStore()

    /// The one key for everything that had none.
    static let key = "alphadcp.windowLayout"
    /// `NSWindow` frame autosave keys of torn-off panels. The panel controller
    /// names its windows `AlphaDCP.panel.<id>`; AppKit stores each frame under
    /// "NSWindow Frame " + that name.
    static let panelFramePrefix = "NSWindow Frame AlphaDCP.panel."
    /// Layout keys that keep their own spelling (see the header).
    static let separateKeys = [PaneFoldKey.navigator, PaneFoldKey.centre, PaneFoldKey.inspector,
                               PanelVisibilityKey.audioMeters, PanelVisibilityKey.videoScopes,
                               PanelVisibilityKey.audioMetersPlacement]

    /// Posted before the keys go: torn-off panels are docked then, so their
    /// windows cannot save a frame after it was cleared.
    static let willReset = Notification.Name("AlphaDCPWindowLayoutWillReset")
    /// Posted once the defaults are back: panes resize, tabs return to theirs.
    static let didReset = Notification.Name("AlphaDCPWindowLayoutDidReset")

    let defaults: UserDefaults
    let notifications: NotificationCenter

    init(defaults: UserDefaults = .standard, notifications: NotificationCenter = .default) {
        self.defaults = defaults
        self.notifications = notifications
    }

    var layout: WindowLayout {
        WindowLayout(dictionary: defaults.dictionary(forKey: Self.key) ?? [:])
    }

    private func update(_ change: (inout WindowLayout) -> Void) {
        var value = layout
        let before = value
        change(&value)
        guard value != before else { return }
        let dictionary = value.dictionary
        if dictionary.isEmpty {
            defaults.removeObject(forKey: Self.key)
        } else {
            defaults.set(dictionary, forKey: Self.key)
        }
    }

    // MARK: Sizes

    func extent(_ extent: LayoutExtent) -> CGFloat? {
        layout.extents[extent].map { CGFloat($0) }
    }

    /// Rounded to the point: a drag ends on fractional values, and storing
    /// them only makes the plist noisy.
    func setExtent(_ value: CGFloat, for extent: LayoutExtent) {
        guard value.isFinite, value > 0 else { return }
        let rounded = min(Double(value.rounded()), WindowLayout.largestExtent)
        update { $0.extents[extent] = rounded }
    }

    // MARK: Tabs

    func tab<Tab: RawRepresentable>(_ pane: LayoutTab, default fallback: Tab) -> Tab where Tab.RawValue == String {
        layout.tabs[pane].flatMap(Tab.init(rawValue:)) ?? fallback
    }

    /// The default is stored as no value, so a later change of default
    /// reaches a station that never chose.
    func setTab<Tab: RawRepresentable>(_ pane: LayoutTab, _ value: Tab, default fallback: Tab)
        where Tab.RawValue == String {
        update { $0.tabs[pane] = value.rawValue == fallback.rawValue ? nil : value.rawValue }
    }

    // MARK: Findings drawer

    var findingsDrawerOpen: Bool { layout.findingsDrawerOpen ?? false }

    func setFindingsDrawerOpen(_ open: Bool) {
        update { $0.findingsDrawerOpen = open ? true : nil }
    }

    // MARK: The Composition pane's list

    var compositionListShown: Bool { layout.compositionListShown ?? false }

    func setCompositionListShown(_ shown: Bool) {
        update { $0.compositionListShown = shown ? true : nil }
    }

    // MARK: Reset

    /// View ▸ Reset Layout: every pane unfolded at its default size, the
    /// default tabs, the findings drawer closed, the Composition pane's CPLs
    /// as tabs, the meters and scopes off
    /// (the meters back beside the viewer),
    /// no panel torn off and no remembered panel frame.
    func reset() {
        notifications.post(name: Self.willReset, object: self)
        defaults.removeObject(forKey: Self.key)
        for key in Self.separateKeys { defaults.removeObject(forKey: key) }
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(Self.panelFramePrefix) {
            defaults.removeObject(forKey: key)
        }
        notifications.post(name: Self.didReset, object: self)
    }
}

// MARK: - Fitting remembered sizes into the window there is now

/// Pure arithmetic, so the clamping is tested without a window.
enum SplitFit {
    enum Pane: Equatable {
        /// Takes what is left; never below its minimum.
        case flexible(minimum: CGFloat)
        /// A folded pane's rail: its size is not negotiable.
        case fixed(CGFloat)
        /// A pane with a remembered size. `target` nil keeps `current`.
        case sized(target: CGFloat?, minimum: CGFloat, current: CGFloat)
    }

    /// The extent of every pane once the targets are fitted into `total`,
    /// dividers included; or nil when there is nothing to apply, or when the
    /// window cannot even hold every pane at its minimum — then the split
    /// view's own layout is left alone rather than forced into a worse one.
    ///
    /// A target that no longer fits (a smaller screen, a narrower window) is
    /// shrunk, never past its minimum and never at the cost of the flexible
    /// pane's minimum. Remembered panes give way first, the others after.
    static func fit(total: CGFloat, divider: CGFloat, panes: [Pane]) -> [CGFloat]? {
        guard total.isFinite, total > 0,
              panes.contains(where: { if case .sized(.some, _, _) = $0 { return true } else { return false } })
        else { return nil }
        let budget = total - divider * CGFloat(max(0, panes.count - 1))

        var extents = [CGFloat](repeating: 0, count: panes.count)
        var minimums = [CGFloat](repeating: 0, count: panes.count)
        var restored: [Int] = [], kept: [Int] = [], flexible: [Int] = []
        var fixedTotal: CGFloat = 0
        for (index, pane) in panes.enumerated() {
            switch pane {
            case .fixed(let extent):
                extents[index] = extent
                fixedTotal += extent
            case .flexible(let minimum):
                minimums[index] = minimum
                flexible.append(index)
            case .sized(let target, let minimum, let current):
                minimums[index] = minimum
                let wanted = target ?? current
                extents[index] = max(minimum, wanted.isFinite ? wanted : minimum)
                if target != nil { restored.append(index) } else { kept.append(index) }
            }
        }
        let flexibleMinimum = flexible.reduce(CGFloat(0)) { $0 + minimums[$1] }
        let sizedMinimum = (restored + kept).reduce(CGFloat(0)) { $0 + minimums[$1] }
        guard fixedTotal + flexibleMinimum + sizedMinimum <= budget else { return nil }

        let room = budget - fixedTotal - flexibleMinimum
        var excess = (restored + kept).reduce(CGFloat(0)) { $0 + extents[$1] } - room
        for group in [restored, kept] where excess > 0 {
            let give = group.reduce(CGFloat(0)) { $0 + (extents[$1] - minimums[$1]) }
            guard give > 0 else { continue }
            let share = min(1, excess / give)
            for index in group {
                let cut = (extents[index] - minimums[index]) * share
                extents[index] -= cut
                excess -= cut
            }
        }

        let left = budget - fixedTotal - (restored + kept).reduce(CGFloat(0)) { $0 + extents[$1] }
        if !flexible.isEmpty {
            let spare = max(0, left - flexibleMinimum) / CGFloat(flexible.count)
            for index in flexible { extents[index] = minimums[index] + spare }
        }
        return extents
    }

    /// Divider positions for `extents`, as `NSSplitView.setPosition` takes them.
    static func dividerPositions(for extents: [CGFloat], divider: CGFloat) -> [CGFloat] {
        guard extents.count > 1 else { return [] }
        var positions: [CGFloat] = []
        var edge: CGFloat = 0
        for (index, extent) in extents.dropLast().enumerated() {
            edge += extent
            positions.append(edge + divider * CGFloat(index))
        }
        return positions
    }
}

// MARK: - Reading and restoring a SwiftUI split view

/// One arranged subview of a split view, as the anchor sees it.
struct SplitPaneSpec: Equatable {
    enum Role: Equatable {
        case flexible
        case remembered(LayoutExtent)
    }
    var role: Role
    var minimum: CGFloat
    var isCollapsed: Bool = false

    static func flexible(minimum: CGFloat) -> SplitPaneSpec {
        SplitPaneSpec(role: .flexible, minimum: minimum)
    }

    static func remembered(_ extent: LayoutExtent, collapsed: Bool) -> SplitPaneSpec {
        SplitPaneSpec(role: .remembered(extent), minimum: extent.minimum, isCollapsed: collapsed)
    }
}

/// Placed (as a zero-size background) inside a pane of an `HSplitView` or
/// `VSplitView`, it finds the `NSSplitView` SwiftUI built, restores the
/// remembered sizes once it is laid out, and records a size when the
/// operator has dragged a divider — once the drag has settled, never on each
/// frame of it.
///
/// `panes` describes every arranged subview of that split view, in order.
/// Nothing is applied for a pane with no remembered size, so a station that
/// never dragged anything keeps SwiftUI's default layout exactly.
struct SplitLayoutAnchor: NSViewRepresentable {
    let panes: [SplitPaneSpec]
    var store: WindowLayoutStore = .shared

    func makeNSView(context: Context) -> SplitLayoutAnchorView {
        SplitLayoutAnchorView(panes: panes, store: store)
    }

    func updateNSView(_ view: SplitLayoutAnchorView, context: Context) {
        view.update(panes: panes)
    }
}

final class SplitLayoutAnchorView: NSView {
    private(set) var panes: [SplitPaneSpec]
    let store: WindowLayoutStore
    private(set) weak var splitView: NSSplitView?

    /// The sizes SwiftUI chose before anything was restored: what Reset
    /// Layout returns to in this session.
    private var defaultExtents: [LayoutExtent: CGFloat] = [:]
    /// The sizes before the drag being recorded, to tell what it changed.
    private var lastExtents: [CGFloat] = []
    /// What the app itself last set each pane to. A size equal to it is
    /// never recorded, however the notification for it arrives: a fit to a
    /// smaller window must not overwrite the size the operator chose.
    private var appliedExtents: [CGFloat?] = []
    /// The dividers the operator moved during the drag being recorded.
    private var draggedDividers: Set<Int> = []
    private var isApplying = false
    private var pendingRecord: DispatchWorkItem?
    private var pendingReapply: DispatchWorkItem?
    private var attachAttempts = 0
    private var resetObserver: NSObjectProtocol?
    private var resizeObserver: NSObjectProtocol?
    private var frameObserver: NSObjectProtocol?
    private var windowObservers: [NSObjectProtocol] = []
    private var mouseMonitor: Any?
    /// The divider of this split view the left button went down on, until
    /// the button goes up or down elsewhere.
    private(set) var grabbedDivider: Int?

    /// How long a drag must have been still before its result is written.
    static let settleDelay: TimeInterval = 0.4
    /// How long the split view's size must have been still before the
    /// remembered sizes are fitted to it again.
    static let reapplyDelay: TimeInterval = 0.3

    init(panes: [SplitPaneSpec], store: WindowLayoutStore) {
        self.panes = panes
        self.store = store
        super.init(frame: .zero)
        resetObserver = store.notifications.addObserver(
            forName: WindowLayoutStore.didReset, object: store, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleReset() }
            }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    deinit {
        pendingRecord?.cancel()
        pendingReapply?.cancel()
        if let resetObserver { store.notifications.removeObserver(resetObserver) }
        for observer in [resizeObserver, frameObserver].compactMap({ $0 }) + windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
    }

    override var intrinsicContentSize: NSSize { .zero }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers = []
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
        guard let window else { return }
        // Where the left button goes down decides whether what follows is a
        // drag of one of this split view's own dividers. The button going up
        // inside the split view's tracking loop is not seen here; the next
        // press, and `isDragging`, cover it.
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, let split = self.splitView, event.window === split.window else { return }
                if event.type == .leftMouseDown {
                    self.mouseWentDown(at: split.convert(event.locationInWindow, from: nil))
                } else {
                    self.grabbedDivider = nil
                }
            }
            return event
        }
        // A window that has finished resizing, or come out of (or gone into)
        // full screen, gets the remembered sizes fitted to it again.
        for name in [NSWindow.didEndLiveResizeNotification, NSWindow.didExitFullScreenNotification,
                     NSWindow.didEnterFullScreenNotification] {
            windowObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.scheduleReapply() }
                })
        }
        attachAttempts = 0
        scheduleAttach()
    }

    /// SwiftUI hands the panes over on every update of the window — several
    /// a second while an export reports progress. Nothing is reset here: a
    /// drag in progress keeps the baseline it started from.
    func update(panes new: [SplitPaneSpec]) {
        let old = panes
        panes = new
        guard splitView != nil, old.count == new.count else { return }
        // A pane brought back from its rail takes its remembered size, once
        // SwiftUI has put its content in the split view.
        let reopened = Set(zip(old, new).compactMap { before, after -> LayoutExtent? in
            guard before.isCollapsed, !after.isCollapsed,
                  case .remembered(let extent) = after.role else { return nil }
            return extent
        })
        guard !reopened.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            DispatchQueue.main.async { self?.applyStored(only: reopened) }
        }
    }

    // MARK: Attaching

    private func scheduleAttach() {
        DispatchQueue.main.async { [weak self] in self?.attach() }
    }

    private func attach() {
        guard window != nil else { return }
        guard let split = enclosingSplitView(), split.arrangedSubviews.count == panes.count,
              length(of: split) > 0 else {
            // Not laid out yet: try again shortly, for a second at most. The
            // split view's own size changes re-apply after that.
            attachAttempts += 1
            if attachAttempts < 20 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.attach() }
            }
            return
        }
        guard split !== splitView else { return }
        splitView = split
        let extents = currentExtents()
        lastExtents = extents
        appliedExtents = Array(repeating: nil, count: panes.count)
        defaultExtents = [:]
        for (index, pane) in panes.enumerated() where !pane.isCollapsed {
            if case .remembered(let extent) = pane.role { defaultExtents[extent] = extents[index] }
        }
        let center = NotificationCenter.default
        if let resizeObserver { center.removeObserver(resizeObserver) }
        if let frameObserver { center.removeObserver(frameObserver) }
        resizeObserver = center.addObserver(
            forName: NSSplitView.didResizeSubviewsNotification, object: split, queue: .main) { [weak self] note in
                MainActor.assumeIsolated { self?.splitViewDidResize(note) }
            }
        // The window settling at launch, a zoom, the findings drawer: the
        // split view's own size changed, so the remembered sizes are fitted
        // to the new one.
        split.postsFrameChangedNotifications = true
        frameObserver = center.addObserver(
            forName: NSView.frameDidChangeNotification, object: split, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleReapply() }
            }
        applyStored(only: nil)
    }

    /// The nearest split view above this anchor: the one whose pane holds it.
    private func enclosingSplitView() -> NSSplitView? {
        var view = superview
        while let current = view {
            if let split = current as? NSSplitView { return split }
            view = current.superview
        }
        return nil
    }

    private func length(of split: NSSplitView) -> CGFloat {
        split.isVertical ? split.bounds.width : split.bounds.height
    }

    func currentExtents() -> [CGFloat] {
        guard let split = splitView else { return [] }
        return split.arrangedSubviews.map { split.isVertical ? $0.frame.width : $0.frame.height }
    }

    // MARK: Restoring

    /// Apply the remembered sizes (of `only`, or all), fitted to the window.
    /// Always from the stored values, never from a previous fit: a window
    /// that grows back gets back what was chosen.
    func applyStored(only: Set<LayoutExtent>?) {
        apply { extent in
            guard only?.contains(extent) ?? true else { return nil }
            return self.store.extent(extent)
        }
    }

    private func scheduleReapply() {
        guard splitView != nil else { return }
        pendingReapply?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let split = self.splitView else { return }
            // Never under the operator's hands: try again once they let go.
            if split.window?.inLiveResize ?? false || (self.grabbedDivider != nil && self.isDragging()) {
                self.scheduleReapply()
                return
            }
            // A drag waiting to be written is written first, so it is what
            // is applied; nothing pending ever cancels the re-apply.
            if let pending = self.pendingRecord {
                pending.cancel()
                self.recordDraggedExtents()
            }
            self.applyStored(only: nil)
        }
        pendingReapply = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.reapplyDelay, execute: work)
    }

    private func scheduleReset() {
        // After SwiftUI has unfolded the panes the reset just reopened.
        pendingRecord?.cancel()
        pendingRecord = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            self.apply { self.defaultExtents[$0] ?? $0.ideal }
        }
    }

    private func apply(target: (LayoutExtent) -> CGFloat?) {
        guard let split = splitView, split.arrangedSubviews.count == panes.count else { return }
        let current = currentExtents()
        var targets = [CGFloat?](repeating: nil, count: panes.count)
        let specs: [SplitFit.Pane] = panes.enumerated().map { index, pane in
            if pane.isCollapsed { return .fixed(current[index]) }
            switch pane.role {
            case .flexible:
                return .flexible(minimum: pane.minimum)
            case .remembered(let extent):
                targets[index] = target(extent)
                return .sized(target: targets[index], minimum: pane.minimum, current: current[index])
            }
        }
        guard let extents = SplitFit.fit(total: length(of: split), divider: split.dividerThickness,
                                         panes: specs) else { return }
        let positions = SplitFit.dividerPositions(for: extents, divider: split.dividerThickness)
        isApplying = true
        // Twice: moving one divider can push its neighbour, and the second
        // pass puts the neighbour back where the fit wants it.
        for _ in 0..<2 {
            for (index, position) in positions.enumerated() {
                split.setPosition(position, ofDividerAt: index)
            }
        }
        isApplying = false
        let now = currentExtents()
        if appliedExtents.count != panes.count { appliedExtents = Array(repeating: nil, count: panes.count) }
        for index in panes.indices where targets[index] != nil { appliedExtents[index] = now[index] }
        if pendingRecord == nil { lastExtents = now }
    }

    // MARK: Recording

    /// Whether the event being handled is a drag with the left button held;
    /// replaced by the tests, which cannot drag a real divider. A click that
    /// is over leaves `NSApp.currentEvent` as its mouse-up, which is no drag.
    var isDragging: () -> Bool = {
        NSApp.currentEvent?.type == .leftMouseDragged && NSEvent.pressedMouseButtons & 1 != 0
    }

    /// The left button went down at `point`, in the split view's coordinates.
    func mouseWentDown(at point: NSPoint) {
        guard let split = splitView else { grabbedDivider = nil; return }
        grabbedDivider = Self.divider(at: point, frames: split.arrangedSubviews.map(\.frame),
                                      isVertical: split.isVertical, bounds: split.bounds)
    }

    /// The divider of a split view under `point`: the gap between two of its
    /// panes, widened by `slop` across the divider only, and inside the split
    /// view. A point in a pane — on a nested split view's divider, on a
    /// button — is none; so is the outer split view's divider seen from a
    /// split view nested beside it, which lies outside its bounds.
    nonisolated static func divider(at point: NSPoint, frames: [NSRect], isVertical: Bool,
                                    bounds: NSRect, slop: CGFloat = 3) -> Int? {
        guard frames.count > 1, bounds.contains(point) else { return nil }
        for index in 0..<(frames.count - 1) {
            let (a, b) = (frames[index], frames[index + 1])
            // Along the split axis; either order, as a flipped view stacks
            // its panes downwards.
            let (low, high) = isVertical
                ? (min(a.maxX, b.maxX) == a.maxX ? (a.maxX, b.minX) : (b.maxX, a.minX))
                : (min(a.maxY, b.maxY) == a.maxY ? (a.maxY, b.minY) : (b.maxY, a.minY))
            let along = isVertical ? point.x : point.y
            if along >= low - slop && along <= max(high, low) + slop { return index }
        }
        return nil
    }

    private func splitViewDidResize(_ note: Notification) {
        guard !isApplying, let split = splitView else { return }
        // A drag of this split view's own divider: AppKit names a divider
        // for programmatic moves and window resizes too (seen in the
        // tests), so the button must have gone down on one of our dividers
        // and be dragging now.
        if note.userInfo?["NSSplitViewDividerIndex"] != nil, let grabbed = grabbedDivider,
           isDragging(), !(split.window?.inLiveResize ?? false) {
            draggedDividers.insert(grabbed)
            pendingRecord?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.recordDraggedExtents() }
            pendingRecord = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDelay, execute: work)
        } else if pendingRecord == nil {
            lastExtents = currentExtents()
        }
    }

    /// Write the size of each open, remembered pane beside a divider the
    /// operator moved, if the drag changed it and it is not a size the app
    /// set itself.
    func recordDraggedExtents() {
        pendingRecord = nil
        let dividers = draggedDividers
        draggedDividers = []
        let current = currentExtents()
        guard current.count == panes.count else { return }
        for (index, pane) in panes.enumerated() where !pane.isCollapsed {
            guard case .remembered(let extent) = pane.role,
                  dividers.contains(index) || dividers.contains(index - 1) else { continue }
            let before = lastExtents.indices.contains(index) ? lastExtents[index] : -1
            guard abs(current[index] - before) > 0.5 else { continue }
            if appliedExtents.indices.contains(index), let applied = appliedExtents[index],
               abs(current[index] - applied) <= 0.5 { continue }
            store.setExtent(current[index], for: extent)
            if appliedExtents.indices.contains(index) { appliedExtents[index] = nil }
        }
        lastExtents = current
    }
}
