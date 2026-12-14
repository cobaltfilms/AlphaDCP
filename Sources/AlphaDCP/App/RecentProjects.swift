import Foundation
import Combine

// MARK: - Recent projects
//
// What the Home window lists, what Find Project (⌘⇧K) searches first and what
// Reopen Last Project (⌘⌥⇧K) opens: every project opened or saved, newest
// first, remembered across launches.
//
// Paths, not bookmarks: AlphaDCP is not sandboxed, and a path is what the
// operator recognises. A file that has since moved or gone stays in the list,
// shown as missing, rather than silently disappearing — "where did that
// project go" deserves an answer.

@MainActor
final class RecentProjects: ObservableObject {
    static let shared = RecentProjects()
    static let limit = 30

    struct Entry: Codable, Equatable, Identifiable, Sendable {
        var path: String
        /// The file's name without its extension — what the Finder shows.
        var title: String
        var lastOpened: Date

        var id: String { path }
        var url: URL { URL(fileURLWithPath: path) }
        var exists: Bool { FileManager.default.fileExists(atPath: path) }

        /// The folder it is in, with the home directory as ~.
        var folder: String {
            ((path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath
        }
    }

    @Published private(set) var entries: [Entry] = []
    private let defaults: UserDefaults
    private static let key = "alphadcp.recentProjects"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode([Entry].self, from: data) {
            entries = saved
        }
    }

    /// The project at `url` was just opened or saved: it goes to the top.
    func note(_ url: URL, at date: Date = Date()) {
        let path = url.standardizedFileURL.path
        entries.removeAll { $0.path == path }
        entries.insert(Entry(path: path, title: url.deletingPathExtension().lastPathComponent,
                             lastOpened: date), at: 0)
        if entries.count > Self.limit { entries.removeLast(entries.count - Self.limit) }
        persist()
    }

    func remove(_ entry: Entry) {
        entries.removeAll { $0.path == entry.path }
        persist()
    }

    func clear() {
        entries = []
        persist()
    }

    /// What Reopen Last Project opens: the newest project that still exists
    /// and is not the one already open.
    func mostRecent(excluding open: URL?) -> Entry? {
        let current = open?.standardizedFileURL.path
        return entries.first { $0.path != current && $0.exists }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: Self.key)
        }
    }

    /// The entries matching what was typed. Every word has to appear in the
    /// name or the folder, ignoring case and accents. Names that start with the
    /// first word come first; otherwise the order is kept (newest first).
    nonisolated static func matching(_ entries: [Entry], query: String) -> [Entry] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = words.first else { return entries }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        let found = entries.enumerated().filter { _, entry in
            words.allSatisfy { word in
                entry.title.range(of: word, options: options) != nil
                    || entry.folder.range(of: word, options: options) != nil
            }
        }
        return found.sorted { a, b in
            let aStarts = a.element.title.range(of: first, options: options.union(.anchored)) != nil
            let bStarts = b.element.title.range(of: first, options: options.union(.anchored)) != nil
            if aStarts != bStarts { return aStarts }
            return a.offset < b.offset
        }.map(\.element)
    }
}
