import SwiftUI

// MARK: - Collapsing a pane to its edge
//
// The window is four regions — navigator, player, centre, inspector — and on a
// laptop screen not all four earn their width at the same time. Cutting a reel
// wants the timeline wide; writing metadata wants the inspector wide; neither
// wants both side panes at once.
//
// So each region can fold away to the edge it lives on, leaving a rail with a
// single reversible chevron: it points at the edge while the pane is open
// (fold me away that way) and back into the window while it is closed (bring
// me back). The same control, in the same relative place, in every region —
// which is why this is a generic container over a `PaneEdge` rather than a
// pair of booleans wired into the two panes that need it today. The player and
// the findings strip can adopt it by wrapping themselves the same way.

/// The defaults keys the fold chevrons write.
///
/// Named here rather than spelled out at each `@AppStorage`: the player reads
/// the centre pane's key to know whether the timeline is on screen, and the
/// key monitor reads it again to know whether anything is still listening for
/// the transport keys. Three spellings of one string is one typo away from a
/// pane that folds and a player that never notices.
enum PaneFoldKey {
    static let navigator = "alphadcp.navigatorCollapsed"
    static let centre    = "alphadcp.centreCollapsed"
    static let inspector = "alphadcp.inspectorCollapsed"
}

enum PaneEdge {
    case leading, trailing, top, bottom

    var isHorizontal: Bool { self == .leading || self == .trailing }

    /// The chevron points at the edge the pane folds into, and reverses once
    /// it is folded. One glyph carries both the state and the gesture.
    func chevron(isCollapsed: Bool) -> String {
        switch self {
        case .leading:  return isCollapsed ? "chevron.right" : "chevron.left"
        case .trailing: return isCollapsed ? "chevron.left"  : "chevron.right"
        case .top:      return isCollapsed ? "chevron.down"  : "chevron.up"
        case .bottom:   return isCollapsed ? "chevron.up"    : "chevron.down"
        }
    }
}

/// The chevron itself. Lives in a pane's tab bar while the pane is open, and
/// in its rail once it is closed, so the control never moves far from where
/// the user last pressed it.
struct PaneCollapseButton: View {
    let edge: PaneEdge
    let isCollapsed: Bool
    /// Names the pane in the tooltip — "Hide Inspector", not "Hide".
    let title: LocalizedStringKey
    let titleText: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: edge.chevron(isCollapsed: isCollapsed))
                .font(.system(size: 10, weight: .semibold))
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(ConsoleIconButtonStyle())
        .help(isCollapsed
              ? Text("Show \(titleText)")
              : Text("Hide \(titleText)"))
        .accessibilityLabel(isCollapsed
                            ? Text("Show \(titleText)")
                            : Text("Hide \(titleText)"))
    }
}

/// What is left on screen when a pane is folded away: a thin rail carrying the
/// chevron and the pane's name, so a collapsed pane still says what it is.
/// The whole rail is the hit target — a 28pt chevron is a small thing to have
/// to hit twice a minute.
struct CollapsedPaneRail: View {
    let edge: PaneEdge
    let title: LocalizedStringKey
    let titleText: String
    let thickness: CGFloat
    let expand: () -> Void

    /// The length of the rotated, uppercased and tracked title: what it
    /// takes along the rail.
    private var rotatedLength: CGFloat {
        let word = Bundle.main.localizedString(forKey: titleText, value: nil, table: nil).uppercased()
        let size = (word as NSString).size(withAttributes: Theme.NSFonts.labelAttributes(10))
        return ceil(size.width) + 2
    }

    var body: some View {
        Group {
            if edge.isHorizontal {
                VStack(spacing: 8) {
                    PaneCollapseButton(edge: edge, isCollapsed: true,
                                       title: title, titleText: titleText,
                                       action: expand)
                    Text(title)
                        .consoleLabel(10, color: Theme.text2)
                        .lineLimit(1)
                        .fixedSize()
                        .rotationEffect(.degrees(edge == .leading ? -90 : 90))
                        // A rotationEffect does not change the view's layout
                        // size, so the rotated label would still reserve its
                        // horizontal width and blow the rail out to the width
                        // of the word. Collapsing the frame to the rail's own
                        // width is what keeps the rail thin. And the
                        // height to the word's length, so the rotated word
                        // starts under the chevron instead of over it.
                        .frame(width: thickness, height: rotatedLength)
                        .padding(.top, 2)
                    Spacer(minLength: 0)
                }
                .frame(width: thickness)
                .frame(maxHeight: .infinity)
            } else {
                HStack(spacing: 8) {
                    PaneCollapseButton(edge: edge, isCollapsed: true,
                                       title: title, titleText: titleText,
                                       action: expand)
                    Text(title)
                        .consoleLabel(10, color: Theme.text2)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 6)
                .frame(height: thickness)
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.vertical, edge.isHorizontal ? 6 : 0)
        // The console's header grey, so a folded pane reads as the header
        // it was, with a hairline on the side it faces the window.
        .background { ConsoleRailBackground(edge: edge) }
        .contentShape(Rectangle())
        .onTapGesture(perform: expand)
        .help(Text("Show \(titleText)"))
    }
}

/// Wraps a pane so it can fold into `edge`. Give the *content* its own
/// min/ideal frame — the rail sets its own fixed one, which is what stops a
/// split view from letting the user drag a collapsed pane back open by its
/// divider and leaving a rail that is 300pt wide.
struct CollapsiblePane<Content: View>: View {
    let edge: PaneEdge
    let title: LocalizedStringKey
    let titleText: String
    @Binding var isCollapsed: Bool
    var thickness: CGFloat = 28
    @ViewBuilder var content: Content

    var body: some View {
        if isCollapsed {
            CollapsedPaneRail(edge: edge, title: title, titleText: titleText,
                              thickness: thickness) {
                isCollapsed = false
            }
            .modifier(FixedExtent(edge: edge, extent: thickness))
        } else {
            content
        }
    }
}

/// Pins the rail's size on the axis the split view resizes, and only that
/// axis: min == max is what makes the divider refuse to move.
private struct FixedExtent: ViewModifier {
    let edge: PaneEdge
    let extent: CGFloat

    func body(content: Content) -> some View {
        if edge.isHorizontal {
            content.frame(minWidth: extent, idealWidth: extent, maxWidth: extent,
                          maxHeight: .infinity)
        } else {
            content.frame(maxWidth: .infinity)
                .frame(minHeight: extent, idealHeight: extent, maxHeight: extent)
        }
    }
}

/// A folded pane's rail: the header grey, a 1 px top highlight, and the
/// hairline on the side that faces the rest of the window.
private struct ConsoleRailBackground: View {
    let edge: PaneEdge

    var body: some View {
        Theme.header
            .overlay(alignment: .top) { Theme.highlight.frame(height: 1) }
            .overlay(alignment: hairlineAlignment) {
                if edge.isHorizontal {
                    Theme.hairline.frame(width: Theme.Metrics.hairline)
                } else {
                    Theme.hairline.frame(height: Theme.Metrics.hairline)
                }
            }
    }

    private var hairlineAlignment: Alignment {
        switch edge {
        case .leading:  return .trailing
        case .trailing: return .leading
        case .top:      return .bottom
        case .bottom:   return .top
        }
    }
}
