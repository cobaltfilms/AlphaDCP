import SwiftUI
import AppKit

// The console look's chrome, from AlphaSUB's UI/Console/ConsoleChrome.swift
// (itself from the Alpha Console prototype's PanelHeader, Controls and
// ConsoleShell): hairlines between panels, the 28 pt header with its accent
// underline, the raised console button, recessed wells and readouts.
// Restyle only: every pane, tab, control and menu of AlphaDCP stays where it
// is; these change how they look.

// MARK: - Hairline

/// A 1 px separator between panels.
struct Hairline: View {
    enum Axis { case horizontal, vertical }
    var axis: Axis = .horizontal
    var color: Color = Theme.hairline

    var body: some View {
        switch axis {
        case .horizontal: color.frame(height: Theme.Metrics.hairline)
        case .vertical: color.frame(width: Theme.Metrics.hairline)
        }
    }
}

// MARK: - Panel header

/// A header's fill: the header grey, the 1 px top highlight and the bottom
/// hairline, behind the content (so an active tab's underline sits on the
/// hairline instead of being cut by it).
struct ConsoleHeaderBackground: View {
    var body: some View {
        ZStack {
            Theme.header
            VStack(spacing: 0) {
                Theme.highlight.frame(height: 1)
                Spacer(minLength: 0)
                Theme.hairline.frame(height: Theme.Metrics.hairline)
            }
        }
    }
}

/// An uppercase, tracked tab or panel title with the 2 pt accent underline
/// when it is the active one.
struct ConsoleTabLabel: View {
    @Environment(\.consoleAccent) private var accent
    let title: Text
    var isActive: Bool
    var isDisabled = false

    var body: some View {
        title
            .consoleLabel(10, color: isActive ? Theme.text1 : Theme.text3)
            .lineLimit(1)
            // Not fixed-size: in a narrow pane a long translated tab
            // truncates, as the old chips did, instead of pushing the
            // pane's own buttons off its edge.
            .opacity(isDisabled ? 0.45 : 1)
            .frame(height: Theme.Metrics.panelHeaderHeight)
            .contentShape(Rectangle())
            .overlay(alignment: .bottom) {
                if isActive { accent.color.frame(height: Theme.Metrics.tabUnderline) }
            }
    }
}

// MARK: - Buttons

/// The console button: a raised control with a two-stop gradient, a 1 pt top
/// highlight and a dark outline; `.primary` is the accent, `.toggled` an
/// option that is on.
struct ConsoleButtonStyle: ButtonStyle {
    enum Kind { case standard, primary, toggled }
    var kind: Kind = .standard
    var height: CGFloat = 22
    var square = false

    func makeBody(configuration: Configuration) -> some View {
        ConsoleButtonBody(configuration: configuration, kind: kind, height: height, isSquare: square)
    }
}

extension ButtonStyle where Self == ConsoleButtonStyle {
    static var console: ConsoleButtonStyle { ConsoleButtonStyle() }
    static func console(_ kind: ConsoleButtonStyle.Kind = .standard, height: CGFloat = 22,
                        square: Bool = false) -> ConsoleButtonStyle {
        ConsoleButtonStyle(kind: kind, height: height, square: square)
    }
}

private struct ConsoleButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let kind: ConsoleButtonStyle.Kind
    let height: CGFloat
    let isSquare: Bool

    @Environment(\.consoleAccent) private var accent
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        configuration.label
            .font(Theme.ui(height < 24 ? 11 : 11.5, weight: kind == .standard ? .regular : .semibold))
            .foregroundStyle(foreground)
            .lineLimit(1)
            .padding(.horizontal, isSquare ? 0 : (height < 24 ? 8 : 11))
            .frame(minWidth: isSquare ? (height * 28 / 26).rounded() : nil, minHeight: height, maxHeight: height)
            .consoleRaised(fill, cornerRadius: 4, highlight: kind == .primary ? 0.35 : 0.07)
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape(Rectangle())
    }

    private var foreground: Color {
        switch kind {
        case .standard: return Theme.text1
        case .primary: return accent.ink
        case .toggled: return accent.color
        }
    }

    private var fill: AnyShapeStyle {
        let pressed = configuration.isPressed
        switch kind {
        case .standard:
            let top = pressed ? Theme.Tokens.buttonPressedTop : Theme.Tokens.buttonTop
            let bottom = pressed ? Theme.Tokens.buttonPressedBottom : Theme.Tokens.buttonBottom
            return AnyShapeStyle(LinearGradient(colors: [top.color, bottom.color], startPoint: .top, endPoint: .bottom))
        case .primary:
            let token = pressed ? accent.token.mixed(0.88, over: ThemeColor(hex: 0x000000)) : accent.token
            return AnyShapeStyle(token.color)
        case .toggled:
            return AnyShapeStyle(accent.tint(pressed ? 0.30 : 0.22, over: Theme.Tokens.control).color)
        }
    }
}

// MARK: - Readout

/// A small labelled value (`.k-rd`): an uppercase 9 pt caption over a
/// monospaced value. "REEL 1 / 5", "SPEED ▶ 2×".
struct ConsoleReadout<Value: View>: View {
    let label: LocalizedStringKey
    let value: Value

    init(label: LocalizedStringKey, @ViewBuilder value: () -> Value) {
        self.label = label
        self.value = value()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .consoleLabel(9)
                .lineLimit(1)
                .fixedSize()
            value
                .font(Theme.mono(11.5, weight: .medium))
                .lineLimit(1)
                .fixedSize()
        }
    }
}

extension ConsoleReadout where Value == AnyView {
    init(label: LocalizedStringKey, value: String, valueColor: Color = Theme.text1) {
        self.init(label: label) {
            AnyView(Text(verbatim: value).foregroundStyle(valueColor))
        }
    }
}

// MARK: - Transport keys

/// A joined group of transport keys (`.k-tb`): the buttons inside take
/// `ConsoleKeyStyle`, and sit edge to edge with 1 px between them.
struct ConsoleKeyGroup<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 1) { content }
            .background(Theme.controlOutline)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .background { RoundedRectangle(cornerRadius: 7).fill(Theme.controlOutline).padding(-1) }
    }
}

/// One key of a `ConsoleKeyGroup`, lit while `isOn`.
///
/// `isChoice` is for a group that is one setting with several values — the
/// timeline's tool, the waveform gain: the chosen key is lit in the accent,
/// as a segmented control's is. These groups stand in for
/// `Picker(...).pickerStyle(.segmented)` in the main window on purpose. A
/// system segmented control re-set during a window update asks AppKit for
/// the accessibility focus; with a file dialog still starting up, AppKit
/// waits on the dialog and pumps the display loop while it does, SwiftUI is
/// re-entered mid-update, and the app spins for good. Importing one thing and
/// opening + ▸ Import… again within three seconds did it, in 1.5.2 as well
/// (2026-11-23, sampled: `SystemSegmentedControl.updateNSView` →
/// `NSRemoteView accessibilityFocusedUIElement` → `AG::Graph::print_cycle`).
struct ConsoleKeyStyle: ButtonStyle {
    var isOn = false
    var width: CGFloat = 30
    var height: CGFloat = 24
    var fontSize: CGFloat = 11
    var isChoice = false

    func makeBody(configuration: Configuration) -> some View {
        Key(configuration: configuration, isOn: isOn, width: width, height: height,
            fontSize: fontSize, isChoice: isChoice)
    }

    private struct Key: View {
        let configuration: ButtonStyleConfiguration
        let isOn: Bool
        let width: CGFloat
        let height: CGFloat
        let fontSize: CGFloat
        let isChoice: Bool
        @Environment(\.consoleAccent) private var accent
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.system(size: fontSize, weight: isChoice && isOn ? .semibold : .regular))
                // Lit transport keys are white on a lighter key, not the
                // accent: the reel-local time beside them is in the reel's
                // colour, and reel 1 is cyan. A chosen value is the accent.
                .foregroundStyle(isOn ? (isChoice ? accent.ink : Color.white) : Theme.text1)
                .frame(width: width, height: height)
                .background(fill)
                .overlay(alignment: .top) { Theme.highlight.frame(height: 1) }
                .opacity(isEnabled ? 1 : 0.4)
                .contentShape(Rectangle())
        }

        private var fill: AnyShapeStyle {
            if isOn, isChoice {
                return AnyShapeStyle(accent.color.opacity(configuration.isPressed ? 0.85 : 1))
            }
            if isOn {
                return AnyShapeStyle(Color.white.opacity(configuration.isPressed ? 0.30 : 0.22))
            }
            let top = configuration.isPressed ? Theme.Tokens.buttonPressedTop : Theme.Tokens.buttonTop
            let bottom = configuration.isPressed ? Theme.Tokens.buttonPressedBottom : Theme.Tokens.buttonBottom
            return AnyShapeStyle(LinearGradient(colors: [top.color, bottom.color], startPoint: .top, endPoint: .bottom))
        }
    }
}

// MARK: - Icon buttons

/// A borderless icon in a header or a bar: text-2, text-1 under the pointer.
struct ConsoleIconButtonStyle: ButtonStyle {
    var isOn = false

    func makeBody(configuration: Configuration) -> some View {
        IconBody(configuration: configuration, isOn: isOn)
    }

    private struct IconBody: View {
        let configuration: ButtonStyleConfiguration
        let isOn: Bool
        @Environment(\.consoleAccent) private var accent
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            configuration.label
                .foregroundStyle(isOn ? accent.color : (hovering || configuration.isPressed ? Theme.text1 : Theme.text2))
                .opacity(isEnabled ? 1 : 0.4)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}
