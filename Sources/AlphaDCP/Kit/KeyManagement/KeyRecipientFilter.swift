import Foundation

// MARK: - Narrowing the recipients of an issue
//
// The issue page lists every screen of every cinema in the address book, and
// a facility that issues for four hundred cinemas ticks six of them for a
// booking. Finding those six is the whole job of this filter: what a booker
// types — the cinema, its town, the circuit's folder, a screen, the serial a
// projectionist read out over the phone — narrows the list to them.
//
// It narrows what is SHOWN. It never changes what is selected: a screen ticked
// before the filter was typed stays ticked and still receives its key, and the
// page says how many of those are out of sight.

/// What the recipient list is narrowed by.
public struct KeyRecipientFilter: Equatable, Sendable {
    /// Words, in any order; every one of them has to be found.
    public var query: String
    /// Only sites filed in this folder or below it. Nil: everywhere.
    public var folderID: UUID?
    /// Only the recipients already ticked.
    public var selectedOnly: Bool

    public init(query: String = "", folderID: UUID? = nil, selectedOnly: Bool = false) {
        self.query = query
        self.folderID = folderID
        self.selectedOnly = selectedOnly
    }

    /// The query as the words it is matched by.
    public var words: [String] {
        query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    /// Whether anything is being narrowed at all.
    public var isActive: Bool {
        !words.isEmpty || folderID != nil || selectedOnly
    }
}

/// One site of the recipient list, with the devices the filter lets through.
public struct KeyRecipientGroup: Identifiable, Equatable, Sendable {
    public var site: KeySite
    /// The site's devices that are shown — all of them without a filter.
    public var devices: [KeyDevice]
    /// The folders the site is filed in, outermost first.
    public var path: [String]

    public var id: UUID { site.id }

    public init(site: KeySite, devices: [KeyDevice], path: [String]) {
        self.site = site
        self.devices = devices
        self.path = path
    }
}

extension KeyLibrary {

    /// The sites of one category that can receive a key — those holding at
    /// least one device — by name, as the issue page lists them.
    public func recipientSites(kind: KeySite.Kind) -> [KeySite] {
        sites.filter { $0.kind == kind && !$0.devices.isEmpty }.sorted(by: Self.byName)
    }

    /// The recipient list, narrowed.
    ///
    /// A word found in what the site says about itself — its name, town,
    /// country, address, or a folder it is filed in — keeps every device of
    /// the site; the words it does not answer keep the devices that answer
    /// them. So "cinema a" lists the circuit's cinemas whole, and "cinema a
    /// salle 3" their screens 3. A site none of whose devices is kept is not
    /// listed.
    public func recipients(kind: KeySite.Kind, filter: KeyRecipientFilter = .init(),
                           selected: Set<UUID> = []) -> [KeyRecipientGroup] {
        let words = filter.words
        let inFolder = filter.folderID.map { siteIDs(inFolderTree: $0) }
        var pathCache: [UUID: [String]] = [:]
        func path(of site: KeySite) -> [String] {
            guard let folderID = effectiveFolderID(of: site) else { return [] }
            if let cached = pathCache[folderID] { return cached }
            let names = folderPath(to: folderID).map(\.name)
            pathCache[folderID] = names
            return names
        }

        var out: [KeyRecipientGroup] = []
        for site in recipientSites(kind: kind) {
            if let inFolder, !inFolder.contains(site.id) { continue }
            let folders = path(of: site)
            let siteText = [site.name, site.city, site.country, site.email] + folders
            // The words the site itself does not answer are left for its
            // devices: a device has to answer all of them, in its name, in
            // its certificate's subject, or in the file it came from.
            let left = words.filter { word in !siteText.contains { Self.found(word, in: $0) } }
            let devices = site.devices.filter { device in
                if filter.selectedOnly, !selected.contains(device.id) { return false }
                guard !left.isEmpty else { return true }
                let deviceText = [device.name, device.certificate.commonName,
                                  device.certificate.organization ?? "", device.originalFilename]
                // In ONE of them: "salle 3" is the screen called Salle 3, not
                // Salle 1 because its serial happens to hold a 3.
                return deviceText.contains { text in left.allSatisfy { Self.found($0, in: text) } }
            }
            if !devices.isEmpty {
                out.append(KeyRecipientGroup(site: site, devices: devices, path: folders))
            }
        }
        return out
    }

    /// Case and accents set aside: a booker types "etangville" for Étangville
    /// and "cinema" for Cinéma.
    static func found(_ word: String, in text: String) -> Bool {
        text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    /// The folders of one category that hold a recipient somewhere below
    /// them, each with its path — what a "filed in" menu offers. A folder of
    /// sites without certificates, or an empty one, would narrow the list to
    /// nothing, so it is not offered.
    public func recipientFolders(kind: KeySite.Kind) -> [(folder: KeyFolder, path: [String])] {
        let holding = Set(recipientSites(kind: kind).compactMap { effectiveFolderID(of: $0) })
        guard !holding.isEmpty else { return [] }
        return folders
            .filter { $0.kind == kind }
            .filter { folder in
                holding.contains(folder.id)
                    || !descendantFolderIDs(of: folder.id).isDisjoint(with: holding)
            }
            .map { (folder: $0, path: folderPath(to: $0.id).map(\.name)) }
            .sorted { a, b in
                let order = a.path.joined(separator: "\u{1}")
                    .localizedStandardCompare(b.path.joined(separator: "\u{1}"))
                return order == .orderedSame ? a.folder.id.uuidString < b.folder.id.uuidString
                                             : order == .orderedAscending
            }
    }
}
