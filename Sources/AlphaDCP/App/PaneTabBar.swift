import SwiftUI

// MARK: - The pane tab chip
//
// Both side panes are tabbed — Compositions/Assets on the left, Metadata/
// Subtitles/Markers on the right — and they should look identical, because
// they are the same gesture in the same kind of place.
//
// A segmented `Picker` was used on the left and hand-built chips on the right,
// which is how they came to differ. The chips are the ones that had to stay:
// a segment cannot be individually disabled, and the inspector needs a torn-off
// tab to read as unavailable rather than merely unselected. So the chip lives
// here once and both panes use it.

struct PaneTabChip: View {
    let title: String
    let isSelected: Bool
    /// Greyed and unclickable — used for a tab whose panel is in its own window.
    var isDisabled: Bool = false
    var help: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            // The title is the tab's English name, which is also its key in
            // the catalog. As a plain String it was drawn verbatim, so every
            // pane tab stayed in English in a French interface.
            //
            // The console's tab: uppercase and tracked, the active one in
            // text-1 with the accent underline; a torn-off one faded.
            ConsoleTabLabel(title: Text(LocalizedStringKey(title)),
                            isActive: isSelected, isDisabled: isDisabled)
                // The whole chip is the target, not only its letters, as
                // before the console look.
                .padding(.horizontal, 6)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .help(Text(LocalizedStringKey(help ?? title)))
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}

/// One tab of a pane, as data.
///
/// The bar used to be handed finished chips. It now also lists the tabs in a
/// menu when they do not all fit, and a menu built from a second list is a
/// menu that one day disagrees with the chips — so a pane describes each tab
/// once and the bar draws both from it.
struct PaneTab {
    /// The tab's English name, which is also its key in the catalog.
    let title: String
    let isSelected: Bool
    /// Greyed and unclickable — a tab whose panel is in its own window.
    var isDisabled: Bool = false
    var help: String?
    let action: () -> Void
}

/// The row a tabbed pane puts at its top: the chips, then whatever trailing
/// control that pane owns (the inspector's tear-off button, for instance).
///
/// While the chips fit, the row is laid out exactly as it always was.
///
/// When they do not — the inspector has five tabs since Reformat, and at its
/// ordinary 320 pt five chips and two buttons do not fit even in English — a
/// plain `HStack` squeezed every title into an ellipsis at once, so the chips
/// scroll sideways instead. Scrolling alone hid whole tabs: at 320 pt Markers
/// was off the edge with nothing to say it existed, the cut could fall exactly
/// between two chips, and a wheel mouse cannot scroll sideways. So the
/// scrolling row always ends in a chevron that lists every tab: it is the sign
/// that there are more, and the way to any of them without scrolling.
struct PaneTabBar<Trailing: View>: View {
    let tabs: [PaneTab]
    /// Optional control pinned before the chips. Type-erased rather than a
    /// second generic parameter so the call sites keep the trailing-closure
    /// syntax and simply do not pass one.
    var leading: AnyView? = nil
    @ViewBuilder var trailing: Trailing

    /// Where the chip row is inside the scrolling strip, and how wide the
    /// strip is. Only to know at which ends chips are hidden — see
    /// `ScrollEdgeFade`.
    @State private var rowFrame: CGRect = .zero
    @State private var stripWidth: CGFloat = 0
    /// Each chip's width, so a tab brought into view never leaves the one
    /// at the leading edge cut in half (see `reveal`).
    @State private var chipWidths: [Int: CGFloat] = [:]

    private static var stripSpace: String { "PaneTabBar.strip" }

    var body: some View {
        HStack(spacing: 6) {
            if let leading { leading }
            ViewThatFits(in: .horizontal) {
                chipRow
                scrollingChips
            }
            // Offered the row's width before the spacer is. Without it the
            // stack splits the free space between the two, the chips are
            // shown half of what there is, and they scroll in a pane that
            // has room for them.
            .layoutPriority(1)
            Spacer(minLength: 4)
            trailing
        }
        // The console's 28 pt panel header: the header grey, a top highlight
        // and the hairline under it, which the active tab's underline sits on.
        .padding(.horizontal, 8)
        .frame(height: Theme.Metrics.panelHeaderHeight)
        .background { ConsoleHeaderBackground() }
    }

    private var chipRow: some View {
        // 0: each chip carries 6 pt either side, 12 pt between tab titles.
        HStack(spacing: 0) {
            ForEach(tabs.indices, id: \.self) { index in
                let tab = tabs[index]
                PaneTabChip(title: tab.title, isSelected: tab.isSelected,
                            isDisabled: tab.isDisabled, help: tab.help, action: tab.action)
                    .background {
                        GeometryReader { chip in
                            Color.clear.preference(key: PaneTabChipWidthsKey.self,
                                                   value: [index: chip.size.width])
                        }
                    }
                    .id(index)
            }
        }
    }

    /// The selected chip, kept in view while the chips scroll: a tab chosen
    /// for the operator (a click in the Assets opens Inspect) or from the
    /// chevron must not end up selected and out of sight.
    private var selectedIndex: Int? { tabs.firstIndex { $0.isSelected } }

    private var scrollingChips: some View {
        HStack(spacing: 2) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    chipRow.background {
                        GeometryReader { row in
                            Color.clear.preference(key: PaneTabRowFrameKey.self,
                                                   value: row.frame(in: .named(Self.stripSpace)))
                        }
                    }
                }
                .coordinateSpace(name: Self.stripSpace)
                .background {
                    GeometryReader { strip in
                        Color.clear.preference(key: PaneTabStripWidthKey.self, value: strip.size.width)
                    }
                }
                .onPreferenceChange(PaneTabRowFrameKey.self) { rowFrame = $0 }
                .onPreferenceChange(PaneTabStripWidthKey.self) { stripWidth = $0 }
                .onPreferenceChange(PaneTabChipWidthsKey.self) { chipWidths = $0 }
                .mask { ScrollEdgeFade(rowFrame: rowFrame, stripWidth: stripWidth) }
                .onAppear { reveal(selectedIndex, with: proxy) }
                .onChange(of: selectedIndex) { _, index in
                    withAnimation(.easeOut(duration: 0.15)) { reveal(index, with: proxy) }
                }
            }
            allTabsMenu
        }
    }

    /// Every tab by name, the selected one ticked. Only drawn with the
    /// scrolling row, so a bar whose chips fit does not grow a control.
    private var allTabsMenu: some View {
        Menu {
            ForEach(tabs.indices, id: \.self) { index in
                let tab = tabs[index]
                Toggle(isOn: Binding(get: { tab.isSelected },
                                     set: { _ in tab.action() })) {
                    Text(LocalizedStringKey(tab.title))
                }
                .disabled(tab.isDisabled)
            }
        } label: {
            // The toolbar's own overflow glyph: "there is more than fits".
            Label("All Tabs", systemImage: "chevron.right.2")
                .labelStyle(.iconOnly)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("All Tabs")
    }

    private func reveal(_ index: Int?, with proxy: ScrollViewProxy) {
        guard let index, tabs.indices.contains(index) else { return }
        // Scrolled only as far as it takes, and to a chip's edge: scrolled
        // just far enough to show a tab beyond the trailing end, the strip
        // left the one at its leading end cut mid-word ("IÉTADONNÉES").
        switch PaneTabReveal.target(of: index, widths: tabs.indices.map { chipWidths[$0] ?? 0 },
                                    rowMinX: rowFrame.minX, stripWidth: stripWidth) {
        case .none: break
        case .leading(let first): proxy.scrollTo(first, anchor: .leading)
        case .unmeasured: proxy.scrollTo(index)
        }
    }
}

/// Where a scrolling tab bar scrolls to show a tab (`PaneTabBar.reveal`).
enum PaneTabReveal {
    enum RevealTarget: Equatable {
        /// Already wholly in view.
        case none
        /// Scroll this chip to the leading edge.
        case leading(Int)
        /// Widths not known yet: scroll as little as it takes.
        case unmeasured
    }

    /// Where to scroll to show chip `index` whole: nowhere if it already
    /// is; it at the leading edge if it is cut there; else the first chip
    /// from which every chip up to it fits, at the leading edge — so the
    /// chip at that edge is whole too.
    static func target(of index: Int, widths: [CGFloat], rowMinX: CGFloat,
                       stripWidth: CGFloat) -> RevealTarget {
        guard widths.indices.contains(index), stripWidth > 0,
              !widths.contains(where: { $0 <= 0 }) else { return .unmeasured }
        let minX = rowMinX + widths[..<index].reduce(0, +)
        let maxX = minX + widths[index]
        if minX >= -0.5, maxX <= stripWidth + 0.5 { return .none }
        if minX < -0.5 { return .leading(index) }
        var first = index
        var used = widths[index]
        while first > 0, used + widths[first - 1] <= stripWidth + 0.5 {
            first -= 1
            used += widths[first]
        }
        return .leading(first)
    }
}

/// Each chip's width in a pane tab bar, by index.
struct PaneTabChipWidthsKey: PreferenceKey {
    static var defaultValue: [Int: CGFloat] { [:] }
    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        value.merge(nextValue()) { $1 }
    }
}

/// The mask of a sideways-scrolling row of tabs — the pane tab bars' and the
/// CPL tabs'.
///
/// The strip fades out at an end that hides tabs, and only there. A tab cut
/// mid-word reads as a broken title; faded, it reads as a row that goes on.
/// An end with nothing beyond it is left sharp — a fade there would promise
/// more tabs where there are none, and soften the edge of a selected tab
/// resting against it.
struct ScrollEdgeFade: View {
    /// The row's frame in the scrolling strip's coordinates.
    let rowFrame: CGRect
    let stripWidth: CGFloat

    /// How far the scrolling row fades out at an end that hides tabs.
    static var fade: CGFloat { 12 }

    var body: some View {
        // Half a point of slack: the row rests on fractional offsets.
        let hidesLeading = rowFrame.minX < -0.5
        let hidesTrailing = rowFrame.maxX > stripWidth + 0.5
        return HStack(spacing: 0) {
            LinearGradient(colors: [hidesLeading ? .clear : .black, .black],
                           startPoint: .leading, endPoint: .trailing)
                .frame(width: Self.fade)
            Color.black
            LinearGradient(colors: [.black, hidesTrailing ? .clear : .black],
                           startPoint: .leading, endPoint: .trailing)
                .frame(width: Self.fade)
        }
    }
}

/// The tab row's frame inside a scrolling strip.
struct PaneTabRowFrameKey: PreferenceKey {
    static var defaultValue: CGRect { .zero }
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

/// The width of a scrolling strip.
struct PaneTabStripWidthKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}
