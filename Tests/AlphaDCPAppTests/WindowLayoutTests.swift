import XCTest
import AppKit
import SwiftUI
@testable import AlphaDCPApp

/// The window layout per Mac (GitHub issue cobaltfilms/AlphaDCP#26): what the
/// store keeps, how a remembered size is fitted into a smaller window, what
/// Reset Layout clears — and, in an off-screen window that is never ordered
/// in, that the anchor really drives SwiftUI's split views. Every test uses a
/// private defaults suite and its own notification centre.
@MainActor
final class WindowLayoutTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var center: NotificationCenter!
    private var store: WindowLayoutStore!

    override func setUp() async throws {
        suiteName = "WindowLayoutTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        center = NotificationCenter()
        store = WindowLayoutStore(defaults: defaults, notifications: center)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    // MARK: Store

    func testSizesTabsAndTheDrawerComeBackFromTheSameDefaults() {
        store.setExtent(301.4, for: .navigatorWidth)
        store.setExtent(355, for: .inspectorWidth)
        store.setExtent(240, for: .timelineHeight)
        store.setTab(.navigator, AlphaDCPContentView.NavigatorTab.qualityControl,
                     default: AlphaDCPContentView.NavigatorTab.assets)
        store.setTab(.centre, AlphaDCPContentView.CentreTab.reels, default: AlphaDCPContentView.CentreTab.timeline)
        store.setFindingsDrawerOpen(true)

        let again = WindowLayoutStore(defaults: defaults, notifications: center)
        XCTAssertEqual(again.extent(.navigatorWidth), 301, "rounded to the point")
        XCTAssertEqual(again.extent(.inspectorWidth), 355)
        XCTAssertEqual(again.extent(.timelineHeight), 240)
        XCTAssertEqual(again.tab(.navigator, default: AlphaDCPContentView.NavigatorTab.assets), .qualityControl)
        XCTAssertEqual(again.tab(.centre, default: AlphaDCPContentView.CentreTab.timeline), .reels)
        XCTAssertTrue(again.findingsDrawerOpen)
        XCTAssertNotNil(defaults.dictionary(forKey: WindowLayoutStore.key), "one key holds all of it")
    }

    /// A layout saved when the navigator still had its Compositions tab
    /// opens on the Assets; Assets as saved stays Assets.
    func testARetiredNavigatorTabRestoresAsAssets() {
        typealias Tab = AlphaDCPContentView.NavigatorTab
        XCTAssertEqual(Tab.restored(stored: Tab.retiredCompositions), .assets)
        XCTAssertEqual(Tab.restored(stored: "Compositions"), .assets, "the spelling earlier builds stored")
        XCTAssertEqual(Tab.restored(stored: "Assets"), .assets)
        XCTAssertEqual(Tab.restored(stored: nil), .assets, "a station that never chose")
        XCTAssertEqual(Tab.restored(stored: "No Such Tab"), .assets)

        defaults.set(["tabs": ["navigator": "Compositions"]], forKey: WindowLayoutStore.key)
        XCTAssertEqual(Tab.restored(stored: store.layout.tabs[.navigator]), .assets,
                       "read from the stored layout as the window reads it")
        XCTAssertFalse(Tab.allCases.map(\.rawValue).contains("Compositions"), "the tab is gone")
    }

    /// Quality Control left the pane under the viewer for the navigator. A
    /// layout saved with it under the viewer opens that pane on
    /// Composition; the navigator's own Quality Control is kept.
    func testARetiredCentreTabRestoresAsComposition() {
        typealias Centre = AlphaDCPContentView.CentreTab
        XCTAssertEqual(Centre.restored(stored: "Quality Control"), .reels, "the spelling earlier builds stored")
        XCTAssertEqual(Centre.restored(stored: Centre.retiredQualityControl), .reels)
        XCTAssertEqual(Centre.restored(stored: "Composition"), .reels)
        XCTAssertEqual(Centre.restored(stored: "Timeline"), .timeline)
        XCTAssertEqual(Centre.restored(stored: nil), .timeline, "a station that never chose")
        XCTAssertEqual(Centre.restored(stored: "No Such Tab"), .timeline)
        XCTAssertFalse(Centre.allCases.map(\.rawValue).contains("Quality Control"), "the tab is gone")

        typealias Navigator = AlphaDCPContentView.NavigatorTab
        XCTAssertEqual(Navigator.restored(stored: "Quality Control"), .qualityControl)
        XCTAssertEqual(Navigator.allCases, [.assets, .qualityControl], "Quality Control next to Assets")

        defaults.set(["tabs": ["navigator": "Compositions", "centre": "Quality Control"]],
                     forKey: WindowLayoutStore.key)
        XCTAssertEqual(Navigator.restored(stored: store.layout.tabs[.navigator]), .assets)
        XCTAssertEqual(Centre.restored(stored: store.layout.tabs[.centre]), .reels)
    }

    /// The navigator turns to Quality Control, unfolding if it was folded,
    /// only when the operator asks; a check finishing on its own leaves it.
    func testOnlyTheOperatorTurnsTheNavigatorToQualityControl() {
        for start in [NavigatorPaneState(tab: .assets, isCollapsed: false),
                      NavigatorPaneState(tab: .assets, isCollapsed: true),
                      NavigatorPaneState(tab: .qualityControl, isCollapsed: true)] {
            XCTAssertEqual(QualityControlReveal.apply(.operatorAction, to: start).navigator,
                           NavigatorPaneState(tab: .qualityControl, isCollapsed: false))
            XCTAssertFalse(QualityControlReveal.apply(.operatorAction, to: start).bringsWindowForward)
            XCTAssertEqual(QualityControlReveal.apply(.background, to: start),
                           QualityControlReveal.Outcome(navigator: start),
                           "a check that merely finishes moves nothing")
        }
    }

    /// Quality Control torn off: the operator's request (the status bar's
    /// readout) brings its window forward, and the navigator keeps the
    /// Assets rather than showing "in its own window".
    func testATornOffQualityControlIsBroughtForwardNotDocked() {
        for start in [NavigatorPaneState(tab: .assets, isCollapsed: false),
                      NavigatorPaneState(tab: .assets, isCollapsed: true)] {
            XCTAssertEqual(QualityControlReveal.apply(.operatorAction, to: start, tornOff: true),
                           QualityControlReveal.Outcome(navigator: start, bringsWindowForward: true))
            XCTAssertEqual(QualityControlReveal.apply(.background, to: start, tornOff: true),
                           QualityControlReveal.Outcome(navigator: start),
                           "a check that merely finishes brings nothing forward")
        }
    }

    func testChoosingTheDefaultTabStoresNothing() {
        store.setTab(.centre, AlphaDCPContentView.CentreTab.reels, default: AlphaDCPContentView.CentreTab.timeline)
        store.setTab(.centre, AlphaDCPContentView.CentreTab.timeline, default: AlphaDCPContentView.CentreTab.timeline)
        XCTAssertNil(defaults.object(forKey: WindowLayoutStore.key),
                     "a station on the defaults keeps no value, so a later default reaches it")
    }

    func testUnreadableValuesAreDroppedNotTrusted() {
        defaults.set(["extents": ["navigatorWidth": -40, "inspectorWidth": 1e9, "timelineHeight": "tall",
                                  "somethingNew": 300],
                      "tabs": ["centre": "No Such Tab", "inspector": 12],
                      "findingsDrawerOpen": "yes"], forKey: WindowLayoutStore.key)
        XCTAssertNil(store.extent(.navigatorWidth))
        XCTAssertNil(store.extent(.inspectorWidth))
        XCTAssertNil(store.extent(.timelineHeight))
        XCTAssertEqual(store.tab(.centre, default: AlphaDCPContentView.CentreTab.timeline), .timeline)
        XCTAssertFalse(store.findingsDrawerOpen)
    }

    /// The Composition pane's list toggle is kept with the rest of the
    /// layout, nothing stored for the tabs (the default), cleared by Reset.
    func testTheCompositionListIsRememberedAndReset() {
        XCTAssertFalse(store.compositionListShown)
        store.setCompositionListShown(true)
        XCTAssertTrue(WindowLayoutStore(defaults: defaults, notifications: center).compositionListShown)
        store.setCompositionListShown(false)
        XCTAssertNil(defaults.object(forKey: WindowLayoutStore.key), "the default is stored as nothing")
        store.setCompositionListShown(true)
        store.reset()
        XCTAssertFalse(store.compositionListShown)
    }

    func testResetClearsEveryLayoutKeyAndNothingElse() {
        store.setExtent(300, for: .navigatorWidth)
        for key in WindowLayoutStore.separateKeys { defaults.set(true, forKey: key) }
        defaults.set("{0 0 600 400}", forKey: WindowLayoutStore.panelFramePrefix + "Markers")
        defaults.set("{0 0 600 400}", forKey: "NSWindow Frame SomethingElse")
        defaults.set("keep", forKey: "dcp.scopeConfiguration")
        defaults.set(true, forKey: "alphadcp.timeline.soundExpanded")

        var order: [String] = []
        let will = center.addObserver(forName: WindowLayoutStore.willReset, object: store, queue: nil) { _ in
            order.append(self.defaults.object(forKey: WindowLayoutStore.key) == nil ? "will:cleared" : "will:present")
        }
        let did = center.addObserver(forName: WindowLayoutStore.didReset, object: store, queue: nil) { _ in
            order.append(self.defaults.object(forKey: WindowLayoutStore.key) == nil ? "did:cleared" : "did:present")
        }
        defer { center.removeObserver(will); center.removeObserver(did) }

        store.reset()

        XCTAssertEqual(order, ["will:present", "did:cleared"],
                       "panels are docked before their frames go, panes resized after")
        XCTAssertNil(defaults.object(forKey: WindowLayoutStore.key))
        for key in WindowLayoutStore.separateKeys { XCTAssertNil(defaults.object(forKey: key), key) }
        XCTAssertNil(defaults.object(forKey: WindowLayoutStore.panelFramePrefix + "Markers"))
        XCTAssertNotNil(defaults.object(forKey: "NSWindow Frame SomethingElse"))
        XCTAssertEqual(defaults.string(forKey: "dcp.scopeConfiguration"), "keep")
        XCTAssertTrue(defaults.bool(forKey: "alphadcp.timeline.soundExpanded"))
    }

    /// The store owns the fold keys the panes already used, under their
    /// existing spelling: a station's folds survive this change.
    func testTheFoldAndInstrumentKeysKeepTheirSpelling() {
        XCTAssertEqual(Set(WindowLayoutStore.separateKeys), [
            "alphadcp.navigatorCollapsed", "alphadcp.centreCollapsed", "alphadcp.inspectorCollapsed",
            "dcp.showAudioMeters", "dcp.showVideoScopes", "dcp.audioMetersPlacement",
        ])
    }

    // MARK: Fitting

    private let threePanes: (CGFloat?, CGFloat?) -> [SplitFit.Pane] = { navigator, inspector in
        [.sized(target: navigator, minimum: 220, current: 300), .flexible(minimum: 420),
         .sized(target: inspector, minimum: 280, current: 300)]
    }

    func testRememberedWidthsThatFitAreUsedAsTheyAre() throws {
        let extents = try XCTUnwrap(SplitFit.fit(total: 1440, divider: 1, panes: threePanes(260, 340)))
        XCTAssertEqual(extents, [260, 838, 340])
        XCTAssertEqual(SplitFit.dividerPositions(for: extents, divider: 1), [260, 1099])
    }

    func testWidthsFromABiggerScreenAreShrunkAndTheCentreKeepsItsMinimum() throws {
        let extents = try XCTUnwrap(SplitFit.fit(total: 1024, divider: 1, panes: threePanes(900, 900)))
        XCTAssertEqual(extents[1], 420, accuracy: 0.001, "the centre is never squeezed")
        XCTAssertGreaterThanOrEqual(extents[0], 220)
        XCTAssertGreaterThanOrEqual(extents[2], 280)
        XCTAssertEqual(extents.reduce(0, +) + 2, 1024, accuracy: 0.001)
    }

    func testAWidthUnderItsMinimumIsRaisedToIt() throws {
        let extents = try XCTUnwrap(SplitFit.fit(total: 1440, divider: 1, panes: threePanes(40, nil)))
        XCTAssertEqual(extents[0], 220)
        XCTAssertEqual(extents[2], 300, "a pane with nothing remembered keeps its size")
    }

    func testAWindowTooSmallForTheMinimumsIsLeftAlone() {
        XCTAssertNil(SplitFit.fit(total: 800, divider: 1, panes: threePanes(260, 320)))
    }

    func testNothingRememberedChangesNothing() {
        XCTAssertNil(SplitFit.fit(total: 1440, divider: 1, panes: threePanes(nil, nil)),
                     "the default layout is SwiftUI's, untouched")
    }

    func testAFoldedRailIsNotNegotiable() throws {
        let extents = try XCTUnwrap(SplitFit.fit(total: 1000, divider: 1, panes: [
            .fixed(28), .flexible(minimum: 420), .sized(target: 2000, minimum: 280, current: 300)]))
        XCTAssertEqual(extents[0], 28)
        XCTAssertEqual(extents[1], 420)
        XCTAssertEqual(extents[2], 1000 - 2 - 28 - 420)
    }

    func testOnlyAPressOnThisSplitViewsOwnDividerStartsADrag() {
        typealias Anchor = SplitLayoutAnchorView
        let bounds = NSRect(x: 0, y: 0, width: 1000, height: 600)
        let columns = [NSRect(x: 0, y: 0, width: 300, height: 600),
                       NSRect(x: 301, y: 0, width: 499, height: 600),
                       NSRect(x: 801, y: 0, width: 199, height: 600)]
        XCTAssertEqual(Anchor.divider(at: NSPoint(x: 300.5, y: 300), frames: columns, isVertical: true,
                                      bounds: bounds), 0)
        XCTAssertEqual(Anchor.divider(at: NSPoint(x: 802, y: 10), frames: columns, isVertical: true,
                                      bounds: bounds), 1)
        XCTAssertNil(Anchor.divider(at: NSPoint(x: 550, y: 300), frames: columns, isVertical: true, bounds: bounds),
                     "a button in a pane")
        XCTAssertNil(Anchor.divider(at: NSPoint(x: 310, y: 300), frames: columns, isVertical: true, bounds: bounds))
        // The nested split view, in its own coordinates: the outer divider
        // beside it is outside its bounds, so no press there is its drag.
        let rows = [NSRect(x: 0, y: 0, width: 499, height: 400), NSRect(x: 0, y: 401, width: 499, height: 199)]
        let inner = NSRect(x: 0, y: 0, width: 499, height: 600)
        XCTAssertEqual(Anchor.divider(at: NSPoint(x: 250, y: 400.5), frames: rows, isVertical: false,
                                      bounds: inner), 0)
        XCTAssertNil(Anchor.divider(at: NSPoint(x: -0.5, y: 400.5), frames: rows, isVertical: false, bounds: inner))
        XCTAssertNil(Anchor.divider(at: NSPoint(x: 250, y: 200), frames: rows, isVertical: false, bounds: inner))
    }

    /// A click on a button (the meters, the scopes), then a resize AppKit
    /// reports with a divider index: nothing is recorded, and the re-apply
    /// still brings the remembered size back.
    func testAClickThatIsNoDragRecordsNothingAndBlocksNoReapply() async throws {
        store.setExtent(350, for: .timelineHeight)
        let (window, anchors) = try await host(CGSize(width: 1280, height: 800))
        let anchor = try vertical(anchors)
        let split = try XCTUnwrap(anchor.splitView)
        XCTAssertEqual(anchor.currentExtents()[1], 350, accuracy: 1)
        let player = split.arrangedSubviews[0].frame
        anchor.mouseWentDown(at: NSPoint(x: player.midX, y: player.midY))
        XCTAssertNil(anchor.grabbedDivider)
        anchor.isDragging = { true }   // even if the event looked like a drag
        NotificationCenter.default.post(name: NSSplitView.didResizeSubviewsNotification, object: split,
                                        userInfo: ["NSSplitViewDividerIndex": 0])
        try await resize(window, to: CGSize(width: 1280, height: 420))
        NotificationCenter.default.post(name: NSSplitView.didResizeSubviewsNotification, object: split,
                                        userInfo: ["NSSplitViewDividerIndex": 0])
        try await settle(SplitLayoutAnchorView.settleDelay + 0.3)
        XCTAssertEqual(store.extent(.timelineHeight), 350, "the squeezed height is nobody's choice")
        try await resize(window, to: CGSize(width: 1280, height: 800))
        XCTAssertEqual(anchor.currentExtents()[1], 350, accuracy: 1)
        _ = window
    }

    /// The remembered inspector tab is shown at launch and when a project is
    /// opened (the host), never later: a tab appearing while the operator
    /// works in another one does not take the pane over.
    func testAPaneOnlyStandsInForATabThatWentNeverJumpsBack() {
        enum Tab: String { case metadata, subtitles, markers }
        store.setTab(.inspector, Tab.markers, default: Tab.metadata)
        // Markers just became available (Bv2.1 switched on) while the
        // operator is in Metadata: the pane stays where they are.
        XCTAssertEqual(LayoutTab.standIn(for: Tab.metadata, available: [.metadata, .subtitles, .markers],
                                         fallback: .metadata), .metadata)
        // Their tab went away: the first one there stands in.
        XCTAssertEqual(LayoutTab.standIn(for: Tab.markers, available: [.subtitles, .metadata],
                                         fallback: .metadata), .subtitles)
        XCTAssertEqual(LayoutTab.standIn(for: Tab.markers, available: [], fallback: .metadata), .metadata)
        XCTAssertEqual(store.tab(.inspector, default: Tab.metadata), .markers,
                       "the choice is kept for the next project opened")
    }

    /// Markers remembered, a project without Markers opened: the pane shows
    /// a tab the project has, and Markers stays remembered for the next.
    func testOpeningAProjectRestoresOnlyATabItHas() {
        enum Tab: String { case metadata, subtitles, markers }
        store.setTab(.inspector, Tab.markers, default: Tab.metadata)
        let remembered = store.tab(.inspector, default: Tab.metadata)
        XCTAssertEqual(LayoutTab.restored(remembered, available: [.metadata, .subtitles], fallback: .metadata),
                       .metadata)
        XCTAssertEqual(LayoutTab.restored(remembered, available: [.metadata, .markers], fallback: .metadata),
                       .markers)
        XCTAssertEqual(store.tab(.inspector, default: Tab.metadata), .markers)
    }

    /// The operator's left button down on `divider` of `anchor`'s split
    /// view, and dragging.
    private func pressMouse(on anchor: SplitLayoutAnchorView, divider: Int = 0) {
        guard let split = anchor.splitView else { return XCTFail("not attached") }
        let pane = split.arrangedSubviews[divider].frame
        anchor.mouseWentDown(at: split.isVertical ? NSPoint(x: pane.maxX + 0.5, y: pane.midY)
                                                  : NSPoint(x: pane.midX, y: pane.maxY + 0.5))
        XCTAssertEqual(anchor.grabbedDivider, divider)
        anchor.isDragging = { true }
    }

    // MARK: In a real split view

    /// The main window's split structure, with plain colours for content and
    /// the anchors where the window puts them.
    private struct Mimic: View {
        let store: WindowLayoutStore
        var navigatorFolded = false
        var anchored = true

        var body: some View {
            HSplitView {
                Group {
                    if navigatorFolded {
                        Color.gray.frame(minWidth: 28, idealWidth: 28, maxWidth: 28)
                    } else {
                        Color.red.frame(minWidth: 220, idealWidth: 260)
                    }
                }
                VSplitView {
                    Color.blue.frame(idealHeight: 320)
                    Color.green.frame(minHeight: 180, idealHeight: 260)
                        .background(anchor([
                            .flexible(minimum: 200),
                            .remembered(.timelineHeight, collapsed: false),
                        ]))
                }
                .frame(minWidth: 420)
                .background(anchor([
                    .remembered(.navigatorWidth, collapsed: navigatorFolded),
                    .flexible(minimum: 420),
                    .remembered(.inspectorWidth, collapsed: false),
                ]))
                Color.yellow.frame(minWidth: 280, idealWidth: 320)
            }
        }

        @ViewBuilder
        private func anchor(_ panes: [SplitPaneSpec]) -> some View {
            if anchored {
                SplitLayoutAnchor(panes: panes, store: store).frame(width: 0, height: 0)
            } else {
                Color.clear.frame(width: 0, height: 0)
            }
        }
    }

    private var hosting: NSHostingView<AnyView>?

    private func host(_ size: CGSize, folded: Bool = false,
                      anchored: Bool = true) async throws -> (NSWindow, [SplitLayoutAnchorView]) {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: AnyView(Mimic(store: store, navigatorFolded: folded, anchored: anchored)
            .frame(width: size.width, height: size.height)))
        self.hosting = hosting
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        try await settle(0.3)
        func anchors(in view: NSView) -> [SplitLayoutAnchorView] {
            ((view as? SplitLayoutAnchorView).map { [$0] } ?? []) + view.subviews.flatMap(anchors)
        }
        let found = anchors(in: hosting)
        XCTAssertEqual(found.count, anchored ? 2 : 0)
        return (window, found)
    }

    /// The window made larger or smaller, as a zoom or the end of a resize
    /// leaves it.
    private func resize(_ window: NSWindow, to size: CGSize) async throws {
        hosting?.rootView = AnyView(Mimic(store: store).frame(width: size.width, height: size.height))
        window.setContentSize(size)
        hosting?.frame = NSRect(origin: .zero, size: size)
        hosting?.layoutSubtreeIfNeeded()
        try await settle(SplitLayoutAnchorView.reapplyDelay + 0.3)
    }

    private func settle(_ seconds: Double) async throws {
        try await Task.sleep(for: .seconds(seconds))
    }

    private func horizontal(_ anchors: [SplitLayoutAnchorView]) throws -> SplitLayoutAnchorView {
        try XCTUnwrap(anchors.first { $0.splitView?.isVertical == true })
    }

    private func vertical(_ anchors: [SplitLayoutAnchorView]) throws -> SplitLayoutAnchorView {
        try XCTUnwrap(anchors.first { $0.splitView?.isVertical == false })
    }

    func testWithNothingStoredTheDefaultLayoutIsUntouched() async throws {
        let size = CGSize(width: 1440, height: 900)
        let (plainWindow, _) = try await host(size, anchored: false)
        let plainSplit = try XCTUnwrap(findSplit(in: plainWindow.contentView!))
        let untouched = plainSplit.arrangedSubviews.map(\.frame.width)

        let (window, anchors) = try await host(size)
        let anchor = try horizontal(anchors)
        XCTAssertEqual(anchor.currentExtents(), untouched)
        XCTAssertNil(defaults.object(forKey: WindowLayoutStore.key), "opening writes nothing")
        _ = window
    }

    func testRememberedSizesAreRestoredAndClampedToTheWindow() async throws {
        store.setExtent(300, for: .navigatorWidth)
        store.setExtent(5_000, for: .inspectorWidth)   // from a far bigger screen
        store.setExtent(350, for: .timelineHeight)
        let (window, anchors) = try await host(CGSize(width: 1280, height: 800))
        let widths = try horizontal(anchors).currentExtents()
        XCTAssertGreaterThanOrEqual(widths[1], 419.5, "the centre keeps its minimum")
        XCTAssertGreaterThanOrEqual(widths[0], 220)
        XCTAssertEqual(widths.reduce(0, +) + 2, 1280, accuracy: 1)
        let heights = try vertical(anchors).currentExtents()
        XCTAssertEqual(heights[1], 350, accuracy: 1)
        // Past the time a drag would have been written.
        try await settle(SplitLayoutAnchorView.settleDelay + 0.3)
        XCTAssertEqual(store.extent(.inspectorWidth), 5_000, "fitting does not overwrite the choice")
        XCTAssertEqual(store.extent(.navigatorWidth), 300)
        _ = window
    }

    /// A window that settles larger after launch, or comes back from full
    /// screen, gets what was chosen — not what fitted the smaller one.
    func testTheRememberedSizeComesBackWhenTheWindowGrows() async throws {
        store.setExtent(900, for: .inspectorWidth)
        let (window, anchors) = try await host(CGSize(width: 1280, height: 800))
        let anchor = try horizontal(anchors)
        XCTAssertLessThan(anchor.currentExtents()[2], 900, "fitted to the small window")
        try await resize(window, to: CGSize(width: 2000, height: 900))
        XCTAssertEqual(anchor.currentExtents()[2], 900, accuracy: 1)
        XCTAssertEqual(store.extent(.inspectorWidth), 900)
        _ = window
    }

    /// The app fitting a pane — even if AppKit reports the move as a divider
    /// change — is never recorded as the operator's choice.
    func testASizeTheAppSetIsNotRecorded() async throws {
        store.setExtent(5_000, for: .inspectorWidth)
        let (window, anchors) = try await host(CGSize(width: 1280, height: 800))
        let split = try XCTUnwrap(try horizontal(anchors).splitView)
        NotificationCenter.default.post(name: NSSplitView.didResizeSubviewsNotification, object: split,
                                        userInfo: ["NSSplitViewDividerIndex": 1])
        try await resize(window, to: CGSize(width: 1200, height: 800))
        NotificationCenter.default.post(name: NSSplitView.didResizeSubviewsNotification, object: split,
                                        userInfo: ["NSSplitViewDividerIndex": 1])
        try await settle(SplitLayoutAnchorView.settleDelay + 0.3)
        XCTAssertEqual(store.extent(.inspectorWidth), 5_000)
        XCTAssertNil(store.extent(.navigatorWidth))

        // Even with the button down in the split view, a notification that
        // arrives late for a size the app itself just set records nothing.
        let anchor = try horizontal(anchors)
        pressMouse(on: anchor, divider: 1)
        anchor.applyStored(only: nil)
        NotificationCenter.default.post(name: NSSplitView.didResizeSubviewsNotification, object: split,
                                        userInfo: ["NSSplitViewDividerIndex": 1])
        try await settle(SplitLayoutAnchorView.settleDelay + 0.3)
        XCTAssertEqual(store.extent(.inspectorWidth), 5_000)
        _ = window
    }

    /// SwiftUI hands the anchor its panes again several times a second while
    /// an export reports progress; a drag in between is still recorded.
    func testADragIsRecordedWhileTheWindowKeepsUpdating() async throws {
        let (window, anchors) = try await host(CGSize(width: 1440, height: 900))
        let anchor = try horizontal(anchors)
        let split = try XCTUnwrap(anchor.splitView)
        pressMouse(on: anchor)
        let panes = anchor.panes
        for position in stride(from: CGFloat(300), through: 360, by: 20) {
            NotificationCenter.default.post(name: NSSplitView.didResizeSubviewsNotification, object: split,
                                            userInfo: ["NSSplitViewDividerIndex": 0])
            split.setPosition(position, ofDividerAt: 0)
            anchor.update(panes: panes)
        }
        try await settle(SplitLayoutAnchorView.settleDelay + 0.3)
        XCTAssertEqual(store.extent(.navigatorWidth), 360)
        _ = window
    }

    func testADragIsWrittenOnceItHasSettledAndOnlyForThePaneItMoved() async throws {
        let (window, anchors) = try await host(CGSize(width: 1440, height: 900))
        let anchor = try horizontal(anchors)
        let split = try XCTUnwrap(anchor.splitView)
        pressMouse(on: anchor)

        // The operator drags the first divider: AppKit names it in the
        // notifications it posts while the divider moves.
        for position in stride(from: CGFloat(300), through: 340, by: 10) {
            NotificationCenter.default.post(name: NSSplitView.didResizeSubviewsNotification, object: split,
                                            userInfo: ["NSSplitViewDividerIndex": 0])
            split.setPosition(position, ofDividerAt: 0)
        }
        XCTAssertNil(store.extent(.navigatorWidth), "nothing is written while the divider moves")
        try await settle(SplitLayoutAnchorView.settleDelay + 0.3)
        XCTAssertEqual(store.extent(.navigatorWidth), 340)
        XCTAssertNil(store.extent(.inspectorWidth), "the inspector did not move")
        _ = window
    }

    func testResetReturnsThePanesToTheSizesTheWindowOpenedWith() async throws {
        let (window, anchors) = try await host(CGSize(width: 1440, height: 900))
        let anchor = try horizontal(anchors)
        let opened = anchor.currentExtents()

        store.setExtent(400, for: .navigatorWidth)
        anchor.applyStored(only: nil)
        XCTAssertEqual(anchor.currentExtents()[0], 400, accuracy: 1)

        store.reset()
        try await settle(0.4)
        XCTAssertNil(store.extent(.navigatorWidth))
        for (now, then) in zip(anchor.currentExtents(), opened) {
            XCTAssertEqual(now, then, accuracy: 1)
        }
        _ = window
    }

    func testAPaneBroughtBackFromItsRailTakesItsRememberedWidth() async throws {
        store.setExtent(330, for: .navigatorWidth)
        let size = CGSize(width: 1440, height: 900)
        let (window, anchors) = try await host(size, folded: true)
        let anchor = try horizontal(anchors)
        XCTAssertEqual(anchor.currentExtents()[0], 28, accuracy: 1, "a folded pane stays a rail")

        hosting?.rootView = AnyView(Mimic(store: store, navigatorFolded: false)
            .frame(width: size.width, height: size.height))
        hosting?.layoutSubtreeIfNeeded()
        try await settle(0.3)
        XCTAssertEqual(anchor.currentExtents()[0], 330, accuracy: 1)
        _ = window
    }

    private func findSplit(in view: NSView) -> NSSplitView? {
        if let split = view as? NSSplitView, split.isVertical { return split }
        for child in view.subviews { if let found = findSplit(in: child) { return found } }
        return nil
    }
}
