import SwiftUI
import UniformTypeIdentifiers
import AppKit

// MARK: - Welcome and Home
//
// The first thing anyone sees of the app. A projection booth rather than a
// dialog: a soft beam falls from above onto the ways in, with dust drifting
// through it, and a film edge runs along the bottom.
//
// The beam and the dust are one Canvas at 30 fps drawing a few dozen dots.
// They stop entirely with Reduce Motion, which leaves the same picture, still.
//
// Corners are small on purpose — 3 to 5 points. Big round cards read as a
// consumer app; this is a tool (Paul, 2026-09-11).
//
// Importing an AlphaSUB project is a smaller line that says what it does. It is
// a one-time migration for people coming from AlphaSUB, not a way anyone starts
// a day's work, and as a fourth equal button it read as one more thing nobody
// explained.

// MARK: - Theme

/// The booth's colours. Drawn from Paul's two palettes, "Shades of purple" and
/// "Shades of Mars" (2026-09-11). `current` is the look; the others stay so a
/// change of mind is one line.
struct HomeTheme: Equatable {
    var name: String
    /// Top to bottom.
    var backdrop: [Color]
    /// The beam's light.
    var lamp: Color
    /// New Project, icons, the checkbox — and the start of the main card's edge.
    var accent: Color
    /// Where the main card's edge fades to.
    var accentEnd: Color
    var link: Color
    /// The recent-projects panel.
    var panel: Color

    /// Near-neutral, so the picture is the colour: raspberry into coral.
    static let graphite = HomeTheme(
        name: "Graphite", backdrop: [.hex(0x1D1C21), .hex(0x0A0A0C)], lamp: .hex(0xFFF1E0),
        accent: .hex(0xC42778), accentEnd: .hex(0xD36A4D), link: .hex(0xDC77B5),
        panel: .black.opacity(0.32))
    /// Shades of purple: aubergine, orchid, lilac light.
    static let aubergine = HomeTheme(
        name: "Aubergine", backdrop: [.hex(0x321745), .hex(0x1A0B22), .hex(0x0C050F)], lamp: .hex(0xE8A3D6),
        accent: .hex(0xD74FB6), accentEnd: .hex(0x863C94), link: .hex(0xE8A3D6),
        panel: .hex(0x47124F).opacity(0.3))
    /// Shades of Mars: oxblood, terracotta, peach light, sand.
    static let mars = HomeTheme(
        name: "Mars", backdrop: [.hex(0x45172E), .hex(0x250B14), .hex(0x0E0405)], lamp: .hex(0xE8AEA3),
        accent: .hex(0xD7654F), accentEnd: .hex(0xC46627), link: .hex(0xDC9677),
        panel: .hex(0x4F121F).opacity(0.3))
    /// Both: plum into maroon, a warm beam, coral into magenta.
    static let dusk = HomeTheme(
        name: "Dusk", backdrop: [.hex(0x321745), .hex(0x2A0F22), .hex(0x150608)], lamp: .hex(0xDC9677),
        accent: .hex(0xD36A4D), accentEnd: .hex(0xC42778), link: .hex(0xE8A3D6),
        panel: .black.opacity(0.3))

    /// Graphite's neutral dark with its highlights from "Shades of bleu"
    /// (2026-09-11): azure into jade, a cool beam.
    static let graphiteBlue = HomeTheme(
        name: "Graphite · Blue", backdrop: [.hex(0x1D1C21), .hex(0x0A0A0C)], lamp: .hex(0xD5EEF4),
        accent: .hex(0x2784C2), accentEnd: .hex(0x3C927F), link: .hex(0x62A1D4),
        panel: .black.opacity(0.32))

    static let all: [HomeTheme] = [.graphite, .graphiteBlue, .aubergine, .mars, .dusk]

    /// The one the app uses. Paul is trying them in the app (2026-09-11):
    /// Mars, then Graphite, now Graphite with blue highlights.
    static let current: HomeTheme = .graphiteBlue
}

private struct HomeThemeKey: EnvironmentKey {
    static let defaultValue = HomeTheme.current
}

extension EnvironmentValues {
    var homeTheme: HomeTheme {
        get { self[HomeThemeKey.self] }
        set { self[HomeThemeKey.self] = newValue }
    }
}

/// Square enough to read as a tool, round enough not to cut.
private enum HomeCorner {
    static let panel: CGFloat = 5
    static let card: CGFloat = 4
    static let row: CGFloat = 3
    static let chip: CGFloat = 2
}

private extension Color {
    static func hex(_ value: UInt32) -> Color {
        Color(red: Double((value >> 16) & 0xFF) / 255,
              green: Double((value >> 8) & 0xFF) / 255,
              blue: Double(value & 0xFF) / 255)
    }
}

// MARK: - Welcome (the main window with no project)

struct WelcomeView: View {
    @ObservedObject var model: AlphaDCPModel
    /// Nil is the app's own icon. A preview rendered outside the app passes
    /// the real one, or it shows the test runner's.
    var icon: NSImage? = nil
    var version: String = AlphaDCPModel.appVersion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dropTargeted = false

    var body: some View {
        ZStack {
            WelcomeBackdrop(animated: !reduceMotion)
            VStack(spacing: 0) {
                Spacer(minLength: 20)
                header
                Spacer().frame(height: 34)
                HStack(alignment: .top, spacing: 14) {
                    WelcomeCard(symbol: "plus.rectangle.on.rectangle",
                                title: "New Project",
                                detail: "Choose the DCP profile, a title and the frame rate.",
                                shortcut: "⌘N", prominent: true, action: model.newProject)
                    WelcomeCard(symbol: "folder",
                                title: "Open…",
                                detail: "Carry on with a saved AlphaDCP project.",
                                shortcut: "⌘O", action: model.openProject)
                    WelcomeCard(symbol: "shippingbox",
                                title: "Import DCP…",
                                detail: "Open a package you received, to version, check or play it.",
                                shortcut: "⌘I", action: model.importDCPPackage)
                }
                // As tall as the tallest card's text, and all three the same.
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 780)
                Spacer().frame(height: 30)
                alphaSUBLine
                Spacer(minLength: 20)
                footer
                    .padding(.bottom, 30)
            }
            .padding(.horizontal, 32)
            LandingDropHighlight(targeted: dropTargeted)
        }
        .environment(\.colorScheme, .dark)
        // A DCP folder, a project, or loose media dragged in from the Finder.
        // The welcome screen was the one window that refused a drop — the
        // gesture everybody tries first on an empty app.
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            LandingDrop.load(providers) { model.handleLandingDrop($0) }
        }
    }

    private var versionText: String { version }

    private var header: some View {
        VStack(spacing: 10) {
            Image(nsImage: icon ?? NSApplication.shared.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 116, height: 116)
                // Lit from above, like everything else under the beam.
                .shadow(color: .white.opacity(0.18), radius: 30)
                .accessibilityHidden(true)
            Text(verbatim: "AlphaDCP")
                .font(.system(size: 42, weight: .semibold))
                .tracking(-0.3)
                .foregroundStyle(.white)
            Text("Build, check and play Digital Cinema Packages.")
                .font(.title3)
                .foregroundStyle(.white.opacity(0.62))
        }
    }

    /// What the import is and why anyone would use it, instead of a fourth
    /// button that said neither.
    private var alphaSUBLine: some View {
        VStack(spacing: 5) {
            HStack(spacing: 6) {
                Text("Coming from AlphaSUB?")
                    .foregroundStyle(.white.opacity(0.55))
                WelcomeLink(title: "Import an AlphaSUB project…", action: model.importLegacyProject)
            }
            Text("Brings an .alphasub project's subtitles and DCP settings into a new AlphaDCP project. The .alphasub file itself is not changed.")
                .foregroundStyle(.white.opacity(0.38))
        }
        .font(.callout)
        .multilineTextAlignment(.center)
        .frame(maxWidth: 560)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Text("Version \(versionText)")
            Text(verbatim: "·")
            WelcomeLink(title: "User Guide") { DCPUserGuideWindowController.shared.show() }
        }
        .font(.caption)
        .foregroundStyle(.white.opacity(0.42))
    }
}

// MARK: - Home

/// The Home window (at launch unless turned off, and Window ▸ Home): the ways
/// in and the recent projects, floating over the app itself. Choosing anything
/// closes it and brings the app forward first, so a sheet or a panel opens on
/// the main window rather than behind Home.
struct HomeView: View {
    static let windowID = "home"
    static let showAtLaunchKey = "alphadcp.showHomeAtLaunch"

    @ObservedObject var model: AlphaDCPModel
    @ObservedObject var recents: RecentProjects
    var icon: NSImage?
    var version: String

    @AppStorage(HomeView.showAtLaunchKey) private var showAtLaunch = true
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.homeTheme) private var theme
    @State private var dropTargeted = false

    init(model: AlphaDCPModel, recents: RecentProjects? = nil,
         icon: NSImage? = nil, version: String = AlphaDCPModel.appVersion) {
        self.model = model
        self._recents = ObservedObject(wrappedValue: recents ?? .shared)
        self.icon = icon
        self.version = version
    }

    var body: some View {
        ZStack {
            WelcomeBackdrop(animated: !reduceMotion)
            HStack(alignment: .top, spacing: 26) {
                VStack(alignment: .leading, spacing: 0) {
                    identity
                    Spacer().frame(height: 26)
                    VStack(spacing: 8) {
                        HomeAction(symbol: "plus.rectangle.on.rectangle", title: "New Project",
                                   detail: "Choose the DCP profile, a title and the frame rate.",
                                   shortcut: "⌘N", prominent: true) { go(model.newProject) }
                        HomeAction(symbol: "folder", title: "Open…",
                                   detail: "Carry on with a saved AlphaDCP project.",
                                   shortcut: "⌘O") { go(model.openProject) }
                        HomeAction(symbol: "shippingbox", title: "Import DCP…",
                                   detail: "Open a package you received, to version, check or play it.",
                                   shortcut: "⌘I") { go(model.importDCPPackage) }
                    }
                    Spacer(minLength: 18)
                    alphaSUBLine
                }
                .frame(width: 330)
                recentColumn
            }
            .padding(.horizontal, 28)
            .padding(.top, 34)
            .padding(.bottom, 44)
            LandingDropHighlight(targeted: dropTargeted)
        }
        .frame(width: 920, height: 580)
        .environment(\.colorScheme, .dark)
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            // Home closes and the main window comes forward first, so the
            // question — and the New Project sheet after it — opens there
            // rather than behind Home.
            LandingDrop.load(providers) { urls in go { model.handleLandingDrop(urls) } }
        }
    }

    private var versionText: String { version }

    private var identity: some View {
        HStack(spacing: 14) {
            Image(nsImage: icon ?? NSApplication.shared.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 70, height: 70)
                .shadow(color: .white.opacity(0.18), radius: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: "AlphaDCP")
                    .font(.system(size: 30, weight: .semibold))
                    .tracking(-0.2)
                    .foregroundStyle(.white)
                Text("Build, check and play Digital Cinema Packages.")
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.6))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var alphaSUBLine: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Text("Coming from AlphaSUB?")
                    .foregroundStyle(.white.opacity(0.55))
                WelcomeLink(title: "Import an AlphaSUB project…") { go(model.importLegacyProject) }
            }
            Text("Brings an .alphasub project's subtitles and DCP settings into a new AlphaDCP project. The .alphasub file itself is not changed.")
                .foregroundStyle(.white.opacity(0.38))
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
    }

    private var recentColumn: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Recent Projects")
                    .font(.headline)
                    .foregroundStyle(.white)
                Spacer()
                Button {
                    go { ProjectSearchPanel.shared.show(model: model) }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                        Text("Find")
                        Text(verbatim: "⌘⇧K").font(.caption.monospaced()).opacity(0.7)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: HomeCorner.chip))
                    .overlay(RoundedRectangle(cornerRadius: HomeCorner.chip).strokeBorder(.white.opacity(0.1)))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white.opacity(0.75))
            }
            if recents.entries.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "film.stack")
                        .font(.system(size: 34))
                        .foregroundStyle(.white.opacity(0.25))
                    Text("Projects you open or save appear here.")
                        .foregroundStyle(.white.opacity(0.45))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if recents.entries.count <= 8 {
                // A short list needs no scroll view: nothing to scroll, and
                // no scroller drawn over it.
                VStack(spacing: 1) { recentRows }
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) { recentRows }
                }
            }
            HStack {
                HomeCheckbox(title: "Show Home when AlphaDCP starts", isOn: $showAtLaunch)
                Spacer()
                Text("Version \(versionText)")
                Text(verbatim: "·")
                WelcomeLink(title: "User Guide") { DCPUserGuideWindowController.shared.show() }
            }
            .font(.caption)
            .foregroundStyle(.white.opacity(0.45))
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: HomeCorner.panel).fill(theme.panel))
        .overlay(RoundedRectangle(cornerRadius: HomeCorner.panel).strokeBorder(.white.opacity(0.09)))
    }

    private var recentRows: some View {
        ForEach(recents.entries) { entry in
            HomeRecentRow(entry: entry,
                          open: { go { model.openRecent(entry.url) } },
                          remove: { recents.remove(entry) })
        }
    }

    /// Close Home and bring the app forward, then act.
    private func go(_ action: @escaping () -> Void) {
        dismissWindow(id: Self.windowID)
        openWindow(id: "main")
        DispatchQueue.main.async(execute: action)
    }
}

// MARK: - Ways in

/// The edge every card shares: lit along the top, fading down; in the accent
/// for the main one.
private func cardEdge(_ theme: HomeTheme, prominent: Bool, hovering: Bool) -> LinearGradient {
    LinearGradient(colors: prominent
                   ? [theme.accent.opacity(hovering ? 1 : 0.9), theme.accentEnd.opacity(hovering ? 0.7 : 0.45)]
                   : [.white.opacity(hovering ? 0.36 : 0.2), .white.opacity(hovering ? 0.12 : 0.05)],
                   startPoint: .top, endPoint: .bottom)
}

/// The main card's mark: a thin bar down its left edge, accent into accentEnd.
private struct AccentBar: View {
    let theme: HomeTheme
    var body: some View {
        LinearGradient(colors: [theme.accent, theme.accentEnd], startPoint: .top, endPoint: .bottom)
            .frame(width: 3)
            .frame(maxHeight: .infinity)
    }
}

/// One way in, as a wide row: the Home window's card.
private struct HomeAction: View {
    let symbol: String
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    let shortcut: String
    var prominent = false
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.homeTheme) private var theme

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 19))
                    .foregroundStyle(prominent ? theme.accent : .white.opacity(0.85))
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline).foregroundStyle(.white)
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.6))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 6)
                ShortcutChip(shortcut)
            }
            .padding(.vertical, 13)
            .padding(.leading, 15)
            .padding(.trailing, 13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(alignment: .leading) {
                ZStack(alignment: .leading) {
                    Rectangle().fill(.white.opacity(hovering ? 0.09 : 0.05))
                    if prominent { AccentBar(theme: theme) }
                }
                .clipShape(RoundedRectangle(cornerRadius: HomeCorner.card))
            }
            .overlay(RoundedRectangle(cornerRadius: HomeCorner.card)
                .strokeBorder(cardEdge(theme, prominent: prominent, hovering: hovering), lineWidth: 1))
            .shadow(color: .black.opacity(0.35), radius: hovering ? 10 : 5, y: hovering ? 5 : 3)
            .offset(y: hovering ? -1 : 0)
            .contentShape(RoundedRectangle(cornerRadius: HomeCorner.card))
        }
        .buttonStyle(.plain)
        .onHover { inside in withAnimation(.easeOut(duration: 0.15)) { hovering = inside } }
        .accessibilityHint(Text(detail))
    }
}

/// One way in, as a card: the welcome page's version.
private struct WelcomeCard: View {
    let symbol: String
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    let shortcut: String
    var prominent = false
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.homeTheme) private var theme

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: symbol)
                        .font(.system(size: 22))
                        .foregroundStyle(prominent ? theme.accent : .white.opacity(0.85))
                    Spacer()
                    ShortcutChip(shortcut)
                }
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.white)
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.6))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(alignment: .leading) {
                ZStack(alignment: .leading) {
                    Rectangle().fill(.white.opacity(hovering ? 0.09 : 0.05))
                    if prominent { AccentBar(theme: theme) }
                }
                .clipShape(RoundedRectangle(cornerRadius: HomeCorner.card))
            }
            .overlay(RoundedRectangle(cornerRadius: HomeCorner.card)
                .strokeBorder(cardEdge(theme, prominent: prominent, hovering: hovering), lineWidth: 1))
            .shadow(color: .black.opacity(0.35), radius: hovering ? 12 : 6, y: hovering ? 6 : 3)
            .offset(y: hovering ? -1 : 0)
            .contentShape(RoundedRectangle(cornerRadius: HomeCorner.card))
        }
        .buttonStyle(.plain)
        .onHover { inside in withAnimation(.easeOut(duration: 0.15)) { hovering = inside } }
        .accessibilityHint(Text(detail))
    }
}

/// The keyboard shortcut a card's menu command carries. Shown, not bound.
private struct ShortcutChip: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(verbatim: text)
            .font(.caption.monospaced())
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: HomeCorner.chip))
            .overlay(RoundedRectangle(cornerRadius: HomeCorner.chip).strokeBorder(.white.opacity(0.1)))
            .foregroundStyle(.white.opacity(0.55))
    }
}

/// A recent project: its name, its folder, when it was last used. A file that
/// has gone is shown as missing; hovering offers to take it off the list.
private struct HomeRecentRow: View {
    let entry: RecentProjects.Entry
    let open: () -> Void
    let remove: () -> Void
    @State private var hovering = false
    @Environment(\.homeTheme) private var theme

    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                Image(systemName: entry.exists ? "film.stack" : "questionmark.folder")
                    .font(.system(size: 16))
                    .foregroundStyle(entry.exists ? theme.accent : .white.opacity(0.35))
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: entry.title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.white.opacity(entry.exists ? 0.92 : 0.45))
                        .lineLimit(1)
                    Text(verbatim: entry.folder)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.42))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                if entry.exists {
                    Text(entry.lastOpened, format: .relative(presentation: .named))
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.45))
                } else {
                    Text("Missing").font(.caption).foregroundStyle(.white.opacity(0.45))
                }
                Button(action: remove) {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white.opacity(0.4))
                .opacity(hovering ? 1 : 0)
                .help(Text("Remove from the list"))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: HomeCorner.row).fill(.white.opacity(hovering ? 0.07 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// A checkbox that draws the same in the app and in a rendered preview.
private struct HomeCheckbox: View {
    let title: LocalizedStringKey
    @Binding var isOn: Bool
    @Environment(\.homeTheme) private var theme

    var body: some View {
        Button { isOn.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: isOn ? "checkmark.square.fill" : "square")
                    .foregroundStyle(isOn ? theme.accent : .white.opacity(0.45))
                Text(title)
            }
        }
        .buttonStyle(.plain)
    }
}

// MARK: - A small link

/// A text link that draws the same everywhere, including in a rendered
/// preview, where AppKit's link button cannot be drawn.
private struct WelcomeLink: View {
    let title: LocalizedStringKey
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.homeTheme) private var theme

    var body: some View {
        Button(action: action) {
            Text(title)
                .foregroundStyle(theme.link.opacity(hovering ? 1 : 0.88))
                .underline(hovering)
        }
        .buttonStyle(.plain)
        .onHover { inside in
            hovering = inside
            if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
    }
}

// MARK: - The booth

private struct WelcomeBackdrop: View {
    let animated: Bool
    @Environment(\.homeTheme) private var theme
    /// The beam drifts only in the window in front. Behind another window,
    /// or with the app in the background, it held a blurred redraw at 30 fps
    /// for as long as the window stayed open (2026-11-13). Paused, the
    /// timeline keeps its last frame, so returning to it does not jump.
    @Environment(\.controlActiveState) private var activeState

    var body: some View {
        ZStack {
            LinearGradient(colors: theme.backdrop, startPoint: .top, endPoint: .bottom)
            if animated {
                TimelineView(.animation(minimumInterval: 1.0 / 30,
                                        paused: activeState != .key)) { context in
                    ProjectorBeam(time: context.date.timeIntervalSinceReferenceDate, lamp: theme.lamp)
                }
            } else {
                ProjectorBeam(time: 0, lamp: theme.lamp)
            }
            FilmEdge()
                .frame(height: 20)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .opacity(0.5)
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

/// A soft cone from a lens above the top edge, breathing very slightly, with
/// dust drifting through it. `time` drives both; at 0 it is a still.
private struct ProjectorBeam: View {
    let time: TimeInterval
    let lamp: Color

    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            let lens = CGPoint(x: w * 0.5, y: -h * 0.28)
            var cone = Path()
            cone.move(to: CGPoint(x: lens.x - w * 0.025, y: lens.y))
            cone.addLine(to: CGPoint(x: lens.x + w * 0.025, y: lens.y))
            cone.addLine(to: CGPoint(x: w * 0.94, y: h))
            cone.addLine(to: CGPoint(x: w * 0.06, y: h))
            cone.closeSubpath()

            // Steady, but not dead: a slow breath of a few percent.
            let breath = 1 + 0.04 * sin(time * 2 * .pi / 7)
            context.drawLayer { layer in
                layer.addFilter(.blur(radius: 46))
                layer.fill(cone, with: .linearGradient(
                    Gradient(colors: [lamp.opacity(0.22 * breath), lamp.opacity(0.055 * breath), .clear]),
                    startPoint: CGPoint(x: w / 2, y: 0), endPoint: CGPoint(x: w / 2, y: h * 0.95)))
            }

            // Dust: the same motes every time (seeded, not random per frame),
            // each on its own slow drift and sway, seen only inside the beam
            // and brighter nearer the lens.
            context.clip(to: cone)
            for index in 0..<56 {
                var rng = SeededRandom(seed: UInt64(index + 1))
                let x0 = rng.unit(), y0 = rng.unit()
                let rise = 0.004 + rng.unit() * 0.010
                let phase = rng.unit() * 2 * .pi
                let radius = 0.6 + rng.unit() * 1.5
                let glow = 0.12 + rng.unit() * 0.38
                var y = (y0 - time * rise).truncatingRemainder(dividingBy: 1)
                if y < 0 { y += 1 }
                let x = x0 + 0.018 * sin(time * 0.25 + phase)
                let alpha = glow * max(0, 1.15 - y)
                let dot = CGRect(x: x * w - radius, y: y * h - radius, width: radius * 2, height: radius * 2)
                context.fill(Path(ellipseIn: dot), with: .color(.white.opacity(alpha)))
            }
        }
    }
}

/// The perforated edge of a film strip.
private struct FilmEdge: View {
    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black.opacity(0.55)))
            let hole = CGSize(width: 10, height: size.height * 0.36)
            var x: CGFloat = 7
            while x < size.width {
                let rect = CGRect(x: x, y: (size.height - hole.height) / 2, width: hole.width, height: hole.height)
                context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(.white.opacity(0.16)))
                x += 20
            }
        }
    }
}

/// SplitMix64: the dust has to be the same dust on every frame.
private struct SeededRandom {
    private var state: UInt64
    init(seed: UInt64) { state = seed &* 0x9E3779B97F4A7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func unit() -> Double { Double(next() >> 11) / Double(UInt64(1) << 53) }
}

// MARK: - Dropping on the welcome screen

/// Collects the file URLs of a drop and hands them over once, together.
///
/// Item providers answer one at a time and on their own queues; acting on each
/// as it arrives would ask "what would you like to do?" once per file.
enum LandingDrop {
    static func load(_ providers: [NSItemProvider], then handle: @escaping ([URL]) -> Void) -> Bool {
        let fileProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        guard !fileProviders.isEmpty else { return false }
        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []
        for provider in fileProviders {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url {
                    lock.lock(); urls.append(url); lock.unlock()
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            handle(urls.sorted { $0.path < $1.path })
        }
        return true
    }
}

/// The ring and the line that say a drop will be accepted here.
struct LandingDropHighlight: View {
    let targeted: Bool

    var body: some View {
        if targeted {
            ZStack {
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color.accentColor.opacity(0.14))
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                VStack(spacing: 8) {
                    Image(systemName: "square.and.arrow.down.on.square")
                        .font(.system(size: 34, weight: .medium))
                    Text("Drop a DCP, a project or media files")
                        .font(.title3.weight(.semibold))
                    Text("A project opens. For a DCP or media you choose: open it, or start a new project with it as assets.")
                        .font(.callout)
                        .foregroundStyle(.white.opacity(0.7))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                }
                .foregroundStyle(.white)
                .padding(24)
                .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
            }
            .padding(10)
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }
}
