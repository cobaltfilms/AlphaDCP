import Foundation

// MARK: - The two categories as trees
//
// The library on disk is flat — sites and folders, each pointing at its
// parent by id — because that is what survives two stations editing it at
// once: a record can be merged on its own, a nested document cannot. The
// sidebar wants a tree. This builds one, and it is where the library's
// tolerance lives: a folder whose parent vanished, a folder filed under the
// other category, or two folders that ended up inside each other after a merge
// all still show, at the root of their category. Nothing in the library is
// ever unreachable from the sidebar, whatever state another station left it
// in.

/// One row of a category's tree: a folder with what it contains, or a site.
public struct KeyTreeNode: Identifiable, Equatable, Sendable {
    public enum Content: Equatable, Sendable {
        case folder(KeyFolder)
        case site(KeySite)
    }

    public var content: Content
    /// What a folder contains — folders first, then sites, each by name.
    /// Nil on a site, which is how an outline knows it is a leaf.
    public var children: [KeyTreeNode]?
    /// Sites inside a folder, counting every subfolder. 1 on a site.
    public var siteCount: Int
    /// The names of the folders above this row, outermost first. Empty at the
    /// category root. A search result shows it, since it is listed flat.
    public var path: [String]

    public var id: UUID {
        switch content {
        case .folder(let f): return f.id
        case .site(let s): return s.id
        }
    }

    public var site: KeySite? {
        if case .site(let s) = content { return s }
        return nil
    }

    public var folder: KeyFolder? {
        if case .folder(let f) = content { return f }
        return nil
    }
}

extension KeyLibrary {

    // MARK: Where things really are

    /// The folder's parent as the tree shows it: its recorded parent, unless
    /// that parent is missing, belongs to the other category, or leads back
    /// round to this folder — in each case the folder is at its category root.
    public func effectiveParentID(of folder: KeyFolder) -> UUID? {
        effectiveParents()[folder.id] ?? nil
    }

    /// The folder a site shows in: its recorded folder, unless that folder is
    /// missing or in the other category.
    public func effectiveFolderID(of site: KeySite) -> UUID? {
        guard let id = site.folderID, let folder = folder(id: id), folder.kind == site.kind
        else { return nil }
        return id
    }

    /// Every folder's effective parent, computed once for the whole library.
    func effectiveParents() -> [UUID: UUID?] {
        let byID = Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func plausibleParent(_ f: KeyFolder) -> UUID? {
            guard let p = f.parentID, p != f.id, let parent = byID[p], parent.kind == f.kind
            else { return nil }
            return p
        }
        var out: [UUID: UUID?] = [:]
        for f in folders {
            // Walk up; a folder that meets itself on the way is in a cycle,
            // and every member of a cycle goes to the root. A folder merely
            // hanging below a cycle keeps its parent.
            var seen: Set<UUID> = [f.id]
            var cursor = plausibleParent(f)
            var cyclic = false
            while let c = cursor {
                if c == f.id { cyclic = true; break }
                guard seen.insert(c).inserted, let next = byID[c] else { break }
                cursor = plausibleParent(next)
            }
            out[f.id] = cyclic ? nil : plausibleParent(f)
        }
        return out
    }

    /// The folders from the category root down to `folderID`, inclusive.
    /// Empty for nil or a folder that does not exist.
    public func folderPath(to folderID: UUID?) -> [KeyFolder] {
        let parents = effectiveParents()
        var out: [KeyFolder] = []
        var seen = Set<UUID>()
        var cursor = folderID
        while let id = cursor, seen.insert(id).inserted, let f = folder(id: id) {
            out.insert(f, at: 0)
            cursor = parents[id] ?? nil
        }
        return out
    }

    /// Every folder inside `folderID`, at any depth, not including it.
    public func descendantFolderIDs(of folderID: UUID) -> Set<UUID> {
        let parents = effectiveParents()
        var children: [UUID: [UUID]] = [:]
        for (id, parent) in parents { if let parent { children[parent, default: []].append(id) } }
        var out = Set<UUID>()
        var queue = children[folderID] ?? []
        while let next = queue.popLast() {
            if out.insert(next).inserted { queue += children[next] ?? [] }
        }
        return out
    }

    /// The sites shown inside `folderID` or any folder below it.
    public func siteIDs(inFolderTree folderID: UUID) -> Set<UUID> {
        let folders = descendantFolderIDs(of: folderID).union([folderID])
        return Set(sites.filter { effectiveFolderID(of: $0).map(folders.contains) ?? false }.map(\.id))
    }

    // MARK: The tree

    /// One category as the sidebar shows it.
    ///
    /// With an empty query, the folder tree: folders first, then sites, each
    /// sorted by name. With a query, the matching sites only, flat and sorted,
    /// each carrying the path of folders it is filed in — a search across
    /// four hundred cinemas should not make anyone open folders to see the
    /// result.
    public func tree(kind: KeySite.Kind, query: String = "") -> [KeyTreeNode] {
        let parents = effectiveParents()
        let kindFolders = folders.filter { $0.kind == kind }
        let kindSites = sites.filter { $0.kind == kind }
        var pathCache: [UUID: [String]] = [:]
        func path(to folderID: UUID?) -> [String] {
            guard let folderID else { return [] }
            if let cached = pathCache[folderID] { return cached }
            let names = folderPath(to: folderID).map(\.name)
            pathCache[folderID] = names
            return names
        }

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return kindSites
                .filter { $0.matches(trimmed) }
                .sorted(by: Self.byName)
                .map { KeyTreeNode(content: .site($0), children: nil, siteCount: 1,
                                   path: path(to: effectiveFolderID(of: $0))) }
        }

        var childFolders: [UUID?: [KeyFolder]] = [:]
        for f in kindFolders { childFolders[parents[f.id] ?? nil, default: []].append(f) }
        var childSites: [UUID?: [KeySite]] = [:]
        for s in kindSites { childSites[effectiveFolderID(of: s), default: []].append(s) }

        func nodes(under parent: UUID?, path: [String]) -> [KeyTreeNode] {
            let folderNodes = (childFolders[parent] ?? [])
                .sorted(by: Self.byName)
                .map { folder -> KeyTreeNode in
                    let children = nodes(under: folder.id, path: path + [folder.name])
                    return KeyTreeNode(content: .folder(folder), children: children,
                                       siteCount: children.reduce(0) { $0 + $1.siteCount },
                                       path: path)
                }
            let siteNodes = (childSites[parent] ?? [])
                .sorted(by: Self.byName)
                .map { KeyTreeNode(content: .site($0), children: nil, siteCount: 1, path: path) }
            return folderNodes + siteNodes
        }
        return nodes(under: nil, path: [])
    }

    // Name first, as Finder sorts ("Salle 2" before "Salle 10"); the id only
    // to make two of the same name come out in the same order every time.
    static func byName(_ a: KeyFolder, _ b: KeyFolder) -> Bool {
        let order = a.name.localizedStandardCompare(b.name)
        return order == .orderedSame ? a.id.uuidString < b.id.uuidString : order == .orderedAscending
    }

    static func byName(_ a: KeySite, _ b: KeySite) -> Bool {
        let order = a.name.localizedStandardCompare(b.name)
        return order == .orderedSame ? a.id.uuidString < b.id.uuidString : order == .orderedAscending
    }
}

extension KeySite {
    /// What the sidebar search looks at: the names a booker types — the
    /// site, its town, a screen, or the make and serial a projectionist reads
    /// off a certificate.
    public func matches(_ query: String) -> Bool {
        name.localizedCaseInsensitiveContains(query)
            || city.localizedCaseInsensitiveContains(query)
            || devices.contains { $0.name.localizedCaseInsensitiveContains(query)
                || $0.certificate.commonName.localizedCaseInsensitiveContains(query) }
    }
}
