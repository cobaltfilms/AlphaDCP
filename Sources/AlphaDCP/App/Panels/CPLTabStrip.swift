import SwiftUI
import AlphaDCPKit

// MARK: - The CPL tabs of the Composition pane
//
// One tab per CPL over the page it edits (title, edit rate, reels). Drawn as
// folder tabs: the selected one is the page's own colour and opens into it,
// the others sit behind, darker, on the page's top edge (GitHub issue
// cobaltfilms/AlphaDCP#44: the old row of outlined chips did not read as tabs,
// and its move-left/move-right arrows were noise beside every selected tab).
//
// Reordering is a drag: the tabs make room as the dragged one passes them, and
// the drop is one move, one undo step. Nothing is written while dragging — the
// strip only offsets the tabs it draws, so a drag let go away from the strip,
// or on its own place, changes nothing (a short drag let go on its own place
// is a click, and selects the tab). The tab's menu keeps Move Left / Move
// Right for reordering without a drag. The selection is the CPL's id, so the
// selected CPL stays selected wherever it lands.
//
// The strip holds no CPLs of its own: it is handed ids and labels on every
// draw, and every change goes back through the callbacks (the reel editor's
// model, which commits drafts first and reorders through the store).

struct CPLTabStrip: View {

    struct Tab: Identifiable {
        let id: UUID
        let label: CPLTabLabel.Label
    }

    let tabs: [Tab]
    let selectedID: UUID?
    let onSelect: (Int) -> Void
    /// Called once per drop, with the tab's index before and after.
    let onMove: (_ from: Int, _ to: Int) -> Void
    let onMoveBy: (_ index: Int, _ delta: Int) -> Void
    let onDuplicate: (Int) -> Void
    let onRemove: (Int) -> Void
    let onDuplicateSelected: () -> Void
    let onAddEmpty: () -> Void

    /// The page the tabs open into. The reel editor fills its CPL page with
    /// it, so the selected tab and its page are one surface.
    static let pageFill = Theme.header
    static let edge = Theme.divider
    /// How far the strip is laid over the top edge of the page under it: the
    /// page's caller pads the strip's bottom by minus this.
    static let pageOverlap = Theme.Metrics.hairline
    private static let tabFill = Theme.base
    /// Under the pointer: between the tabs behind and the page, in either
    /// appearance (`control` is white in light, brighter than the page).
    private static let hoverFill = Theme.Tokens.header.mixed(0.5, over: Theme.Tokens.base).color
    private static let tabHeight: CGFloat = 24
    private static let radius: CGFloat = 5
    private static let space = "CPLTabStrip"
    private static let viewport = "CPLTabStrip.viewport"

    @Environment(\.consoleAccent) private var accent

    /// Each tab's laid-out frame in the row, which a drag does not move.
    @State private var frames: [UUID: CGRect] = [:]
    @State private var hovered: UUID?
    /// Where the row is inside the scrolling viewport, and how wide that is:
    /// for the edge fade and for scrolling while dragging at an edge.
    @State private var rowFrame: CGRect = .zero
    @State private var viewportWidth: CGFloat = 0

    /// The drag in progress. Gesture state, so a drag the system cancels (the
    /// tab removed under it, the strip switching to scrolling) ends here too.
    @GestureState(resetTransaction: Transaction(animation: .easeOut(duration: 0.15)))
    private var gestureDrag: Drag?
    /// Counts changes to the list of tabs. A drag started before one is
    /// stale: its tabs are drawn back in place and its drop is abandoned,
    /// because the index it started from may now be another CPL's.
    @State private var generation = 0
    /// The tab being dragged and the list it was started on, for the drop.
    @State private var dragOrigin: DragOrigin?

    private struct Drag: Equatable {
        let id: UUID
        let generation: Int
        var translation: CGSize
    }

    private struct DragOrigin: Equatable {
        let id: UUID
        let generation: Int
    }

    /// The drag, if it is still about the tabs on screen.
    private var drag: Drag? {
        guard let gestureDrag, gestureDrag.generation == generation else { return nil }
        return gestureDrag
    }

    private var orderedFrames: [CGRect] { tabs.map { frames[$0.id] ?? .zero } }

    var body: some View {
        HStack(alignment: .bottom, spacing: CPLTabDragLayout.spacing) {
            // The tabs at their own width while they fit; scrolling sideways
            // when they do not, rather than squeezed to nothing.
            ViewThatFits(in: .horizontal) {
                tabRow(scrolling: nil)
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        tabRow(scrolling: proxy)
                            .background {
                                GeometryReader { row in
                                    Color.clear.preference(key: PaneTabRowFrameKey.self,
                                                           value: row.frame(in: .named(Self.viewport)))
                                }
                            }
                    }
                    .coordinateSpace(name: Self.viewport)
                    .background {
                        GeometryReader { strip in
                            Color.clear.preference(key: PaneTabStripWidthKey.self, value: strip.size.width)
                        }
                    }
                    .onPreferenceChange(PaneTabRowFrameKey.self) { rowFrame = $0 }
                    .onPreferenceChange(PaneTabStripWidthKey.self) { viewportWidth = $0 }
                    // The same fade as the pane tab bars: an end that hides
                    // tabs fades out, so the row reads as going on.
                    .mask { ScrollEdgeFade(rowFrame: rowFrame, stripWidth: viewportWidth) }
                    .onAppear { reveal(selectedID, with: proxy) }
                    .onChange(of: selectedID) { _, id in
                        withAnimation(.easeOut(duration: 0.15)) { reveal(id, with: proxy) }
                    }
                }
            }
            .layoutPriority(1)
            addButton
            Spacer(minLength: 0)
        }
        .frame(height: Self.tabHeight, alignment: .bottom)
        .onChange(of: tabs.map(\.id)) { _, _ in
            generation += 1
            dragOrigin = nil
        }
    }

    // MARK: Tabs

    private func tabRow(scrolling proxy: ScrollViewProxy?) -> some View {
        HStack(alignment: .bottom, spacing: CPLTabDragLayout.spacing) {
            ForEach(Array(tabs.enumerated()), id: \.element.id) { index, tab in
                tabView(tab, index: index, scrolling: proxy)
                    .id(tab.id)
            }
        }
        .coordinateSpace(name: Self.space)
        .onPreferenceChange(CPLTabFramesKey.self) { frames = $0 }
    }

    private func tabView(_ tab: Tab, index: Int, scrolling proxy: ScrollViewProxy?) -> some View {
        let isSelected = tab.id == selectedID
        let isDragged = drag?.id == tab.id
        let isHovered = hovered == tab.id
        let isOutside = isDragged && CPLTabDragLayout.isOutside(drag?.translation.height ?? 0)
        return HStack(spacing: 4) {
            // The number, dimmed, so "CPL 2" in an export warning is found at
            // a glance; not when the text is already "CPL n".
            if tab.label.showsOrdinal {
                Text(verbatim: "\(tab.label.ordinal)")
                    .font(Theme.mono(10, weight: .medium))
                    .foregroundStyle(Theme.text3)
                    .fixedSize()
            }
            // Laid out at its semibold width whether or not it is selected,
            // so selecting a tab does not push the ones after it.
            ZStack(alignment: .leading) {
                tabText(tab.label.text, weight: .semibold).hidden()
                tabText(tab.label.text, weight: isSelected ? .semibold : .regular)
                    .foregroundStyle(isSelected || isHovered ? Theme.text1 : Theme.text2)
            }
            if tabs.count > 1 {
                // Shown on the selected tab and under the pointer, but its
                // room is always kept: a tab that grew on hover would push
                // every tab after it.
                let showsRemove = isSelected || isHovered
                Button { onRemove(index) } label: {
                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                }
                .buttonStyle(ConsoleIconButtonStyle())
                .help(String(localized: "Remove this CPL"))
                .opacity(showsRemove ? 1 : 0)
                .allowsHitTesting(showsRemove)
            }
        }
        .padding(.horizontal, 10)
        .frame(minWidth: 52, maxWidth: 240)
        .frame(height: Self.tabHeight - (isSelected ? 0 : 3))
        .background { tabBackground(isSelected: isSelected, isHovered: isHovered || isDragged) }
        // The strip overlaps the page's top edge by one point (see
        // `pageOverlap`). The selected tab reaches the bottom of the strip,
        // over that edge, which is what joins it to the page; the others stop
        // one point higher, on the edge.
        .padding(.bottom, isSelected ? 0 : Self.pageOverlap)
        .contentShape(Rectangle())
        .offset(x: offset(of: index))
        // Measured after the offset: a background of an offset view stays
        // where the view was laid out, so these are the tabs' places, which
        // a drag does not change.
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: CPLTabFramesKey.self,
                                       value: [tab.id: proxy.frame(in: .named(Self.space))])
            }
        }
        .zIndex(isDragged ? 2 : (isSelected ? 1 : 0))
        .shadow(color: .black.opacity(isDragged ? 0.35 : 0), radius: 4, y: 1)
        .opacity(isOutside ? 0.6 : 1)
        .animation(.easeOut(duration: 0.15), value: dragTarget)
        .onHover { inside in
            if inside { hovered = tab.id } else if hovered == tab.id { hovered = nil }
        }
        .onTapGesture { onSelect(index) }
        .gesture(dragGesture(tab.id, scrolling: proxy))
        .help(Text(verbatim: tab.label.help))
        .contextMenu {
            CPLMenuItems(index: index, count: tabs.count, layout: .tabs,
                         onDuplicate: onDuplicate, onMoveBy: onMoveBy, onRemove: onRemove)
        }
        // Reachable from the keyboard (Full Keyboard Access) and chosen with
        // Space or Return, as the buttons the tabs used to be were.
        .focusable(interactions: .activate)
        .onKeyPress(keys: [.space, .return]) { _ in
            onSelect(index)
            return .handled
        }
        // One element to VoiceOver, named by the whole CPL name, not the
        // short text and the close glyph.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: tab.label.help))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
        .accessibilityAction { onSelect(index) }
        .accessibilityAction(named: Text("Move Left")) { onMoveBy(index, -1) }
        .accessibilityAction(named: Text("Move Right")) { onMoveBy(index, 1) }
        .accessibilityAction(named: Text("Remove CPL")) { onRemove(index) }
    }

    private func tabText(_ text: String, weight: Font.Weight) -> some View {
        Text(verbatim: text)
            .font(Theme.ui(11, weight: weight))
            .lineLimit(1)
            // Both ends of "EN-FR · 7.1" say something; the middle goes.
            .truncationMode(.middle)
    }

    /// The tab's shape: rounded on top, open at the bottom. The selected one
    /// is the page's colour with an accent line along its top; the others
    /// are the darker surface behind the page.
    private func tabBackground(isSelected: Bool, isHovered: Bool) -> some View {
        let shape = UnevenRoundedRectangle(topLeadingRadius: Self.radius,
                                           topTrailingRadius: Self.radius)
        return ZStack(alignment: .top) {
            shape.fill(isSelected ? Self.pageFill : (isHovered ? Self.hoverFill : Self.tabFill))
            OpenBottomTabOutline(radius: Self.radius)
                .stroke(Self.edge, lineWidth: Theme.Metrics.hairline)
            if isSelected {
                accent.color
                    .frame(height: Theme.Metrics.tabUnderline)
                    .clipShape(shape)
            }
        }
    }

    // MARK: Adding

    /// A menu, not a bare "+": the strip's plus duplicated the current CPL,
    /// which is the common case but not the only one. A click duplicates; the
    /// menu also offers an empty CPL. Drawn as the next tab to be, so it reads
    /// as "another tab" rather than as a stray glyph.
    private var addButton: some View {
        Menu {
            CPLAddMenuItems(onDuplicateSelected: onDuplicateSelected, onAddEmpty: onAddEmpty)
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 11, weight: .semibold))
        } primaryAction: {
            onDuplicateSelected()
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        // Not fixed-size: the menu fills the whole tab-shaped frame, so the
        // whole of it answers a click, not only the glyph.
        .frame(width: 30, height: Self.tabHeight - 3)
        .contentShape(Rectangle())
        .background {
            UnevenRoundedRectangle(topLeadingRadius: Self.radius, topTrailingRadius: Self.radius)
                .fill(Self.tabFill)
            OpenBottomTabOutline(radius: Self.radius)
                .stroke(Self.edge, lineWidth: Theme.Metrics.hairline)
        }
        .padding(.bottom, Self.pageOverlap)
        .help(String(localized: "Duplicate the current CPL — reels, media, subtitles and markers are kept. Modify the copy before exporting: two CPLs cannot share a name or content."))
    }

    // MARK: Dragging

    /// Where the tab being dragged would land, nil when nothing is dragged.
    private var dragTarget: Int? {
        guard let drag, let source = tabs.firstIndex(where: { $0.id == drag.id }) else { return nil }
        return CPLTabDragLayout.target(dragged: source, frames: orderedFrames,
                                       translation: drag.translation)
    }

    private func dragGesture(_ id: UUID, scrolling proxy: ScrollViewProxy?) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.space))
            .updating($gestureDrag) { value, state, _ in
                if state?.id != id {
                    state = Drag(id: id, generation: generation, translation: .zero)
                }
                state?.translation = value.translation
            }
            .onChanged { value in
                if dragOrigin?.id != id {
                    dragOrigin = DragOrigin(id: id, generation: generation)
                }
                scrollAtEdge(pointerX: value.location.x, with: proxy)
            }
            .onEnded { value in
                let origin = dragOrigin
                dragOrigin = nil
                // Abandoned when the list changed under the drag, or the tab
                // is gone: the index it started from means nothing now.
                guard let origin, origin.id == id, origin.generation == generation,
                      let source = tabs.firstIndex(where: { $0.id == id }) else { return }
                // Let go away from the strip: nothing.
                guard !CPLTabDragLayout.isOutside(value.translation.height) else { return }
                let target = CPLTabDragLayout.target(dragged: source, frames: orderedFrames,
                                                     translation: value.translation)
                // One transaction for the move and the end of the drag, so the
                // dragged tab glides into its new place and the others, already
                // stepped aside, do not move again.
                withAnimation(.easeOut(duration: 0.15)) {
                    if target != source {
                        onMove(source, target)
                    } else {
                        // Let go on its own place: a click that travelled.
                        onSelect(source)
                    }
                }
            }
    }

    /// While a tab is dragged against an edge of a scrolling strip, bring the
    /// next hidden tab beyond that edge into view.
    private func scrollAtEdge(pointerX: CGFloat, with proxy: ScrollViewProxy?) {
        guard let proxy,
              let step = CPLTabDragLayout.edgeScroll(pointerX: pointerX + rowFrame.minX,
                                                     viewportWidth: viewportWidth,
                                                     contentOffset: rowFrame.minX,
                                                     frames: orderedFrames),
              tabs.indices.contains(step.index) else { return }
        withAnimation(.easeOut(duration: 0.2)) {
            proxy.scrollTo(tabs[step.index].id,
                           anchor: step.edge == .trailing ? .trailing : .leading)
        }
    }

    /// How far a tab is drawn from its place.
    private func offset(of index: Int) -> CGFloat {
        guard let drag, let source = tabs.firstIndex(where: { $0.id == drag.id }),
              let target = dragTarget else { return 0 }
        if index == source {
            return CPLTabDragLayout.isOutside(drag.translation.height) ? 0 : drag.translation.width
        }
        let frames = orderedFrames
        return CPLTabDragLayout.shift(of: index, dragged: source, target: target,
                                      draggedWidth: frames.indices.contains(source) ? frames[source].width : 0)
    }

    private func reveal(_ id: UUID?, with proxy: ScrollViewProxy) {
        guard let id, tabs.contains(where: { $0.id == id }) else { return }
        // No anchor: scrolled only as far as it takes.
        proxy.scrollTo(id)
    }
}

// MARK: - The menus of a CPL

/// The menu of one CPL: on its tab, and on its line in the Composition pane's
/// list. One builder, so the two never offer different things.
struct CPLMenuItems: View {
    /// Where the CPLs are drawn: side by side (tabs), or one under the other
    /// (the list). It only names the moves.
    enum Layout { case tabs, list }

    let index: Int
    let count: Int
    var layout: Layout = .tabs
    let onDuplicate: (Int) -> Void
    let onMoveBy: (_ index: Int, _ delta: Int) -> Void
    let onRemove: (Int) -> Void

    var body: some View {
        // The "+" at the end of the strip duplicates the SELECTED CPL;
        // right-clicking a tab duplicates the one you actually clicked.
        Button(String(localized: "Duplicate CPL")) { onDuplicate(index) }
        Divider()
        Button(layout == .tabs ? String(localized: "Move Left") : String(localized: "Move Up")) {
            onMoveBy(index, -1)
        }
        .disabled(index == 0)
        Button(layout == .tabs ? String(localized: "Move Right") : String(localized: "Move Down")) {
            onMoveBy(index, 1)
        }
        .disabled(index >= count - 1)
        Divider()
        Button(String(localized: "Remove CPL"), role: .destructive) { onRemove(index) }
            .disabled(count <= 1)
    }
}

/// What the strip's "+" offers, and the list's.
struct CPLAddMenuItems: View {
    /// False with no CPL to duplicate (the list of a project with none).
    var canDuplicate = true
    let onDuplicateSelected: () -> Void
    let onAddEmpty: () -> Void

    var body: some View {
        Button(String(localized: "Duplicate This CPL")) { onDuplicateSelected() }
            .disabled(!canDuplicate)
        Button(String(localized: "New Empty CPL")) { onAddEmpty() }
    }
}

// MARK: - The arithmetic of a drag

/// Where a dragged tab lands and how the others make room, apart from the
/// view so it can be tested. Frames are the tabs' laid-out frames in tab
/// order, in the row's own coordinates; widths may differ (labels do).
enum CPLTabDragLayout {

    /// The gap between two tabs.
    static let spacing: CGFloat = 2
    /// How far above or below the strip a tab may be let go and still count.
    /// Beyond it the drop is cancelled, as a drag out of a browser's tab row is.
    static let dropReach: CGFloat = 40
    /// How close to a scrolling strip's edge the pointer scrolls it.
    static let edgeZone: CGFloat = 24

    static func isOutside(_ verticalTranslation: CGFloat) -> Bool {
        abs(verticalTranslation) > dropReach
    }

    /// The index the dragged tab would land on: after every other tab whose
    /// middle its own middle has passed. Its own index when the drag is
    /// outside the strip.
    static func target(dragged: Int, frames: [CGRect], translation: CGSize) -> Int {
        guard frames.indices.contains(dragged), !isOutside(translation.height) else { return dragged }
        let middle = frames[dragged].midX + translation.width
        return frames.indices.filter { $0 != dragged && frames[$0].midX < middle }.count
    }

    /// How far another tab steps aside: the dragged tab's width and a gap,
    /// towards the place the dragged tab left, for the tabs it has passed.
    static func shift(of index: Int, dragged: Int, target: Int, draggedWidth: CGFloat) -> CGFloat {
        let step = draggedWidth + spacing
        if dragged < target, index > dragged, index <= target { return -step }
        if target < dragged, index >= target, index < dragged { return step }
        return 0
    }

    enum Edge { case leading, trailing }

    /// While dragging against an edge of a scrolling strip: the first tab
    /// hidden beyond that edge, to scroll into view. Nil away from the edges
    /// or when nothing is hidden there.
    ///
    /// - Parameters:
    ///   - pointerX: the pointer in the viewport's coordinates.
    ///   - contentOffset: where the row's origin is in the viewport (zero or
    ///     negative once scrolled).
    static func edgeScroll(pointerX: CGFloat, viewportWidth: CGFloat, contentOffset: CGFloat,
                           frames: [CGRect]) -> (index: Int, edge: Edge)? {
        guard viewportWidth > 0 else { return nil }
        if pointerX > viewportWidth - edgeZone,
           let index = frames.indices.first(where: { frames[$0].maxX + contentOffset > viewportWidth + 0.5 }) {
            return (index, .trailing)
        }
        if pointerX < edgeZone,
           let index = frames.indices.last(where: { frames[$0].minX + contentOffset < -0.5 }) {
            return (index, .leading)
        }
        return nil
    }
}

/// A tab's outline without its bottom edge: the left side, the rounded top,
/// the right side.
private struct OpenBottomTabOutline: Shape {
    let radius: CGFloat

    func path(in rect: CGRect) -> Path {
        let r = min(radius, rect.width / 2, rect.height)
        // Half a point in, so the hairline lands on whole pixels.
        let rect = rect.insetBy(dx: 0.5, dy: 0.5)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY + 0.5))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        path.addArc(center: CGPoint(x: rect.minX + r, y: rect.minY + r), radius: r,
                    startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        path.addArc(center: CGPoint(x: rect.maxX - r, y: rect.minY + r), radius: r,
                    startAngle: .degrees(270), endAngle: .degrees(0), clockwise: false)
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY + 0.5))
        return path
    }
}

/// Each tab's frame inside the strip.
private struct CPLTabFramesKey: PreferenceKey {
    static var defaultValue: [UUID: CGRect] { [:] }
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}
