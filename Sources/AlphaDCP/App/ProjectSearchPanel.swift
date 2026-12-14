import SwiftUI
import AppKit
import Combine

// MARK: - Find Project (⌘⇧K)
//
// A Spotlight-style bar over everything: type part of a project's name or its
// folder, arrow to it, Return to open it. Recent projects come first; below
// them, every other .alphadcp Spotlight knows about on this Mac, so a project
// opened once last month — or never on this machine — is a few keystrokes away
// instead of a trip through Finder. Esc, or clicking anywhere else, closes it.

@MainActor
final class ProjectSearchPanel {
    static let shared = ProjectSearchPanel()
    private var panel: SearchPanelWindow?

    func show(model: AlphaDCPModel) {
        // A fresh bar each time: an empty field and results gathered now.
        panel?.close()
        let panel = SearchPanelWindow()
        panel.contentViewController = NSHostingController(
            rootView: ProjectSearchView(model: model, close: { [weak panel] in panel?.close() }))
        panel.setContentSize(NSSize(width: 640, height: 420))
        if let screen = NSApp.keyWindow?.screen ?? NSScreen.main {
            let frame = screen.visibleFrame
            panel.setFrameTopLeftPoint(NSPoint(x: frame.midX - 320, y: frame.maxY - frame.height * 0.18))
        }
        self.panel = panel
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// Borderless and floating, and able to take the keyboard — which a borderless
/// window refuses by default. Losing the keyboard closes it, like Spotlight.
private final class SearchPanelWindow: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .fullSizeContentView],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
    }

    override var canBecomeKey: Bool { true }

    override func resignKey() {
        super.resignKey()
        close()
    }
}

// MARK: - The bar

private struct ProjectSearchView: View {
    @ObservedObject var model: AlphaDCPModel
    let close: () -> Void

    @ObservedObject private var recents = RecentProjects.shared
    @StateObject private var spotlight = ProjectSpotlight()
    @State private var query = ""
    @State private var selection = 0
    @FocusState private var fieldFocused: Bool

    private struct Row: Identifiable {
        let entry: RecentProjects.Entry
        let isRecent: Bool
        var id: String { entry.path }
    }

    private var rows: [Row] {
        let recent = RecentProjects.matching(recents.entries, query: query)
        let known = Set(recents.entries.map(\.path))
        let elsewhere = spotlight.entries.filter { !known.contains($0.path) }
        return recent.map { Row(entry: $0, isRecent: true) }
            + RecentProjects.matching(elsewhere, query: query).prefix(50).map { Row(entry: $0, isRecent: false) }
    }

    var body: some View {
        let rows = rows
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 20))
                    .foregroundStyle(.secondary)
                TextField("Find a project", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 22, weight: .light))
                    .focused($fieldFocused)
                    .onSubmit { open(rows) }
                    .onKeyPress(.downArrow) { move(1, in: rows); return .handled }
                    .onKeyPress(.upArrow) { move(-1, in: rows); return .handled }
                    .onExitCommand(perform: close)
                Text(verbatim: "⌘⇧K")
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)

            if rows.isEmpty {
                Divider()
                Text(query.isEmpty
                     ? String(localized: "Projects you open or save appear here.")
                     : String(localized: "No project matches “\(query)”."))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(22)
            } else {
                Divider()
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                                if index == 0 || rows[index - 1].isRecent != row.isRecent {
                                    Text(row.isRecent ? "Recent" : "On this Mac")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 12)
                                        .padding(.top, index == 0 ? 4 : 10)
                                }
                                resultRow(row, selected: index == selection)
                                    .id(index)
                                    .onTapGesture { selection = index; open(rows) }
                            }
                        }
                        .padding(8)
                    }
                    .frame(maxHeight: 330)
                    .onChange(of: selection) { _, index in proxy.scrollTo(index) }
                }
            }
        }
        .frame(width: 640)
        .fixedSize(horizontal: false, vertical: true)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.14)))
        .onAppear {
            fieldFocused = true
            spotlight.start()
        }
        .onDisappear { spotlight.stop() }
        .onChange(of: query) { _, _ in selection = 0 }
    }

    private func resultRow(_ row: Row, selected: Bool) -> some View {
        HStack(spacing: 12) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: row.entry.path))
                .resizable()
                .frame(width: 28, height: 28)
                .opacity(row.entry.exists ? 1 : 0.4)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: row.entry.title)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Text(verbatim: row.entry.folder)
                    .font(.caption)
                    .foregroundStyle(selected ? .white.opacity(0.8) : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if !row.entry.exists {
                Text("Missing").font(.caption).foregroundStyle(.secondary)
            } else if row.isRecent {
                Text(row.entry.lastOpened, format: .relative(presentation: .named))
                    .font(.caption)
                    .foregroundStyle(selected ? .white.opacity(0.8) : .secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .foregroundStyle(selected ? .white : .primary)
        .background(RoundedRectangle(cornerRadius: 8).fill(selected ? Color.accentColor : .clear))
        .contentShape(Rectangle())
    }

    private func move(_ step: Int, in rows: [Row]) {
        guard !rows.isEmpty else { return }
        selection = min(max(selection + step, 0), rows.count - 1)
    }

    private func open(_ rows: [Row]) {
        guard rows.indices.contains(selection) else { return }
        let url = rows[selection].entry.url
        close()
        model.openRecent(url)
    }
}

// MARK: - Spotlight

/// Every .alphadcp Spotlight has indexed on this Mac, gathered once when the
/// bar opens. A volume Spotlight does not index (a NAS, often) is simply not
/// in here; the recent list still covers what was opened from it.
@MainActor
private final class ProjectSpotlight: ObservableObject {
    @Published private(set) var entries: [RecentProjects.Entry] = []
    private var query: NSMetadataQuery?
    private var observer: NSObjectProtocol?

    func start() {
        let query = NSMetadataQuery()
        query.predicate = NSPredicate(format: "%K LIKE[c] %@", NSMetadataItemFSNameKey, "*.alphadcp")
        query.searchScopes = [NSMetadataQueryLocalComputerScope]
        observer = NotificationCenter.default.addObserver(
            forName: .NSMetadataQueryDidFinishGathering, object: query, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.collect() }
            }
        self.query = query
        query.start()
    }

    private func collect() {
        guard let query else { return }
        query.disableUpdates()
        defer { query.enableUpdates() }
        entries = (0..<min(query.resultCount, 500)).compactMap { index -> RecentProjects.Entry? in
            guard let item = query.result(at: index) as? NSMetadataItem,
                  let path = item.value(forAttribute: NSMetadataItemPathKey) as? String else { return nil }
            let url = URL(fileURLWithPath: path)
            let date = item.value(forAttribute: NSMetadataItemFSContentChangeDateKey) as? Date ?? .distantPast
            return RecentProjects.Entry(path: url.standardizedFileURL.path,
                                        title: url.deletingPathExtension().lastPathComponent,
                                        lastOpened: date)
        }
        .sorted { $0.lastOpened > $1.lastOpened }
    }

    func stop() {
        query?.stop()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        query = nil
        observer = nil
    }
}
