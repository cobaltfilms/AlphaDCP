import Foundation
import AlphaDCPKit

// MARK: - Dragging things around the address book
//
// A drag in the sidebar carries a plain String, because that is what SwiftUI's
// `.draggable` and `.dropDestination` move without a custom transfer type —
// and a custom type would need an exported UTI in the app's Info.plist. The
// String is prefixed so a drop from anywhere else (text dragged out of Mail, a
// file name from Finder) is refused instead of being read as an id.
//
// Every drop has a menu equivalent ("Move to ▸", "Move to Site ▸"), and both
// go through `KeyDrop.perform`, so dragging is only ever a shortcut for a
// command that also exists in a menu.

enum KeyDragPayload: Equatable {
    case sites([UUID])
    case folders([UUID])
    /// Screens of one site, moving to another.
    case devices(site: UUID, ids: [UUID])

    static let sitePrefix = "alphadcp-key-site:"
    static let folderPrefix = "alphadcp-key-folder:"
    static let devicePrefix = "alphadcp-key-device:"

    var string: String {
        switch self {
        case .sites(let ids): return Self.sitePrefix + Self.join(ids)
        case .folders(let ids): return Self.folderPrefix + Self.join(ids)
        case .devices(let site, let ids): return Self.devicePrefix + site.uuidString + "/" + Self.join(ids)
        }
    }

    init?(_ string: String) {
        if let rest = Self.remainder(of: string, after: Self.sitePrefix) {
            guard let ids = Self.ids(rest) else { return nil }
            self = .sites(ids)
        } else if let rest = Self.remainder(of: string, after: Self.folderPrefix) {
            guard let ids = Self.ids(rest) else { return nil }
            self = .folders(ids)
        } else if let rest = Self.remainder(of: string, after: Self.devicePrefix) {
            guard let slash = rest.firstIndex(of: "/"),
                  let site = UUID(uuidString: String(rest[..<slash])),
                  let ids = Self.ids(String(rest[rest.index(after: slash)...])) else { return nil }
            self = .devices(site: site, ids: ids)
        } else {
            return nil
        }
    }

    private static func join(_ ids: [UUID]) -> String {
        ids.map(\.uuidString).joined(separator: ",")
    }

    private static func remainder(of string: String, after prefix: String) -> String? {
        string.hasPrefix(prefix) ? String(string.dropFirst(prefix.count)) : nil
    }

    /// Every part must be an id: a payload half made of something else is not
    /// one of ours, whatever its prefix says.
    private static func ids(_ text: String) -> [UUID]? {
        let parts = text.split(separator: ",", omittingEmptySubsequences: true)
        guard !parts.isEmpty else { return nil }
        var out: [UUID] = []
        for part in parts {
            guard let id = UUID(uuidString: String(part)) else { return nil }
            out.append(id)
        }
        return out
    }
}

/// Where something can be dropped or moved to.
enum KeyDropTarget: Hashable {
    /// The top level of a category.
    case category(KeySite.Kind)
    case folder(UUID)
    /// Only screens go onto a site.
    case site(UUID)
}

@MainActor
enum KeyDrop {

    /// Whether `payload` can go onto `target`. Used to refuse a drop before it
    /// lands, and to leave out of a menu the places a thing cannot go.
    static func accepts(_ payload: KeyDragPayload, on target: KeyDropTarget, in library: KeyLibrary) -> Bool {
        switch (payload, target) {
        case (.sites(let ids), .category):
            return ids.contains { library.site(id: $0) != nil }
        case (.sites(let ids), .folder(let folder)):
            return library.folder(id: folder) != nil && ids.contains { library.site(id: $0) != nil }
        case (.folders(let ids), .category):
            return ids.contains { library.folder(id: $0) != nil }
        case (.folders(let ids), .folder(let folder)):
            guard library.folder(id: folder) != nil else { return false }
            return ids.contains { id in
                library.folder(id: id) != nil && id != folder
                    && !library.descendantFolderIDs(of: id).contains(folder)
            }
        case (.devices(let from, let ids), .site(let to)):
            return from != to && !ids.isEmpty
                && library.site(id: from) != nil && library.site(id: to) != nil
        default:
            return false
        }
    }

    /// Carries out a drop or a "Move to" command. Returns how many things
    /// moved. A folder that cannot go where it was dropped (into itself) is
    /// skipped and the others still move, as Finder does with a mixed drag.
    @discardableResult
    static func perform(_ payload: KeyDragPayload, on target: KeyDropTarget,
                        store: KeyLibraryStore) throws -> Int {
        let library = store.library
        guard accepts(payload, on: target, in: library) else { return 0 }
        switch (payload, target) {
        case (.sites(let ids), .category(let kind)):
            let existing = Set(ids.filter { library.site(id: $0) != nil })
            try store.moveSites(existing, toFolder: nil, kind: kind)
            return existing.count
        case (.sites(let ids), .folder(let folderID)):
            guard let folder = library.folder(id: folderID) else { return 0 }
            let existing = Set(ids.filter { library.site(id: $0) != nil })
            try store.moveSites(existing, toFolder: folderID, kind: folder.kind)
            return existing.count
        case (.folders(let ids), .category(let kind)):
            var moved = 0
            for id in outermost(ids, in: library) {
                try store.moveFolder(id: id, toParent: nil, kind: kind)
                moved += 1
            }
            return moved
        case (.folders(let ids), .folder(let folderID)):
            guard let folder = library.folder(id: folderID) else { return 0 }
            var moved = 0
            for id in outermost(ids, in: library)
            where id != folderID && !store.library.descendantFolderIDs(of: id).contains(folderID) {
                try store.moveFolder(id: id, toParent: folderID, kind: folder.kind)
                moved += 1
            }
            return moved
        case (.devices(let from, let ids), .site(let to)):
            let present = Set(library.site(id: from)?.devices.map(\.id) ?? []).intersection(ids)
            try store.moveDevices(present, from: from, to: to)
            return present.count
        default:
            return 0
        }
    }

    /// The folders of a selection that are not inside another selected
    /// folder. Moving a folder takes its subfolders along; moving them again
    /// on their own would pull them out of it.
    static func outermost(_ ids: [UUID], in library: KeyLibrary) -> [UUID] {
        let chosen = Set(ids.filter { library.folder(id: $0) != nil })
        return ids.filter { id in
            guard chosen.contains(id) else { return false }
            return !library.folderPath(to: id).dropLast().contains { chosen.contains($0.id) }
        }
    }
}

// MARK: - Which folders are open

/// The expanded folders, as one String for `@AppStorage`. Unknown or malformed
/// entries are ignored: a folder removed at another station simply stops
/// being listed.
enum KeySidebarExpansion {
    static func decode(_ text: String) -> Set<UUID> {
        Set(text.split(separator: ",").compactMap { UUID(uuidString: String($0)) })
    }

    static func encode(_ ids: Set<UUID>) -> String {
        ids.map(\.uuidString).sorted().joined(separator: ",")
    }
}

extension KeySite.Kind {
    /// The category's name as the sidebar heads it.
    var categoryTitle: String {
        self == .cinema ? String(localized: "Cinemas") : String(localized: "Labs and distributors")
    }
}
