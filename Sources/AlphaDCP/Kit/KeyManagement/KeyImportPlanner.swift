import Foundation
import AlphaSubDCPWrite

// MARK: - What a CERTS folder becomes
//
// A cinema sends one folder with a subfolder per screen, and that is one site.
// A distributor sends one folder with a subfolder per CINEMA — sometimes four
// hundred of them — and importing that as one site with four hundred
// "devices" named "Cinema X/Salle 1" is what the first version of the address
// book did. Both arrive as "a folder of subfolders of certificates"; what
// tells them apart is the subfolder names. Screens are numbered: "Salle 1",
// "Screen 3", "Aud 12", "2". Cinemas are named.
//
// So the planner proposes, and the import sheet shows the proposal before
// anything is written: one site per subfolder when the subfolders look like
// places, one site when most of them look like screens or equipment, with the
// other grouping a click away whenever there are two subfolders or more. The
// names only choose which reading comes first — a distributor's four hundred
// cinemas include a "Kino 12" and a "Sala 1 Lisboa", and one such name must
// not take the choice away. Each proposal carries its classifier verdict, so a
// lab's mastering station in the same folder lands under Labs and
// distributors.
//
// Folders also arrive dated, because that is how they are filed when they come
// in by mail: "20260429_CXB". The date is not part of the cinema's name; it is
// kept in the site's notes, where it says when the certificates were received.

public struct KeyImportPlan: Equatable, Sendable {

    public enum Grouping: String, CaseIterable, Sendable {
        /// One site per immediate subfolder (a distributor's folder).
        case perSubfolder
        /// One site for the whole folder (a cinema's folder).
        case single
    }

    /// A site the import would create.
    public struct ProposedSite: Equatable, Identifiable, Sendable {
        public var id: UUID
        /// Editable in the sheet; date-stripped from the folder name.
        public var name: String
        /// Editable in the sheet; the verdict's kind, or the planner's default.
        public var kind: KeySite.Kind
        public var verdict: CertificateClassifier.Verdict?
        /// "Certificates received <date>" when the folder name carried one.
        public var notes: String
        /// Recipient certificates found — CAs and duplicate chain files are
        /// not counted, since they will not become devices.
        public var deviceCount: Int
        /// The folder its certificates are imported from. Device names are
        /// the path below it.
        public var folder: URL
        /// False only for the certificates lying loose at the top of a folder
        /// that was split by subfolder: those subfolders are other sites.
        public var recursive: Bool
        /// Unticked in the sheet: not imported.
        public var isIncluded: Bool

        public init(id: UUID = UUID(), name: String, kind: KeySite.Kind,
                    verdict: CertificateClassifier.Verdict?, notes: String = "",
                    deviceCount: Int, folder: URL, recursive: Bool = true,
                    isIncluded: Bool = true) {
            self.id = id
            self.name = name
            self.kind = kind
            self.verdict = verdict
            self.notes = notes
            self.deviceCount = deviceCount
            self.folder = folder
            self.recursive = recursive
            self.isIncluded = isIncluded
        }
    }

    /// One folder the user chose, with both ways of reading it.
    public struct Source: Equatable, Identifiable, Sendable {
        public var folder: URL
        /// The whole folder as one site — always possible.
        public var single: ProposedSite
        /// One site per subfolder, plus one for loose certificates at the
        /// top. Empty when there are fewer than two subfolders with
        /// certificates, the one case where it would mean the same thing.
        public var perSubfolder: [ProposedSite]
        public var grouping: Grouping

        public var id: URL { folder }
        public var canSplit: Bool { !perSubfolder.isEmpty }

        /// The sites this source currently proposes.
        public var sites: [ProposedSite] {
            grouping == .perSubfolder && canSplit ? perSubfolder : [single]
        }
    }

    public var sources: [Source]
    /// The folder the sites are filed in. A site whose kind differs from the
    /// folder's goes to the root of its own category instead: a lab cannot be
    /// filed under Cinemas, wherever the sheet pointed.
    public var destinationFolderID: UUID?

    public init(sources: [Source], destinationFolderID: UUID? = nil) {
        self.sources = sources
        self.destinationFolderID = destinationFolderID
    }

    /// Every site the import would create, in order.
    public var sites: [ProposedSite] { sources.flatMap(\.sites) }

    /// Whether the sheet should offer the per-subfolder / one-site toggle.
    public var canSplit: Bool { sources.contains(where: \.canSplit) }

    /// One toggle for the whole import: what the sheet shows when only one
    /// of the chosen folders can be read two ways. Setting it changes every
    /// source; with several that can be split, each has a toggle of its own
    /// (`setGrouping(_:for:)`), since one wrong guess must be correctable
    /// without undoing a right one.
    public var grouping: Grouping {
        get { sources.contains { $0.canSplit && $0.grouping == .perSubfolder } ? .perSubfolder : .single }
        set { for i in sources.indices { sources[i].grouping = newValue } }
    }

    /// The chosen folders that can be read either way.
    public var splittableSources: [Source] { sources.filter(\.canSplit) }

    /// Reads one chosen folder one way, leaving the others as they are.
    public mutating func setGrouping(_ grouping: Grouping, for folder: URL) {
        for i in sources.indices where sources[i].folder == folder { sources[i].grouping = grouping }
    }

    /// Edits one proposed site wherever it is, by id.
    public mutating func update(_ id: UUID, _ change: (inout ProposedSite) -> Void) {
        for s in sources.indices {
            if sources[s].single.id == id { change(&sources[s].single) }
            for p in sources[s].perSubfolder.indices where sources[s].perSubfolder[p].id == id {
                change(&sources[s].perSubfolder[p])
            }
        }
    }
}

public enum KeyImportPlanner {

    /// One recipient certificate found under a chosen folder.
    public struct Found: Equatable, Sendable {
        /// The immediate subfolder it was found in (at any depth below it),
        /// nil when it lay directly in the chosen folder.
        public var subfolder: String?
        public var certificate: CertificateInfo

        public init(subfolder: String?, certificate: CertificateInfo) {
            self.subfolder = subfolder
            self.certificate = certificate
        }
    }

    // MARK: Reading the folders

    /// Scans the chosen folders and proposes sites. Certificates are resolved
    /// exactly as the import will resolve them — CAs dropped, a chain file
    /// counted once with its leaf — so the counts in the sheet are the
    /// devices that will be created, not the files that were found.
    public static func plan(folders: [URL], defaultKind: KeySite.Kind = .cinema) -> KeyImportPlan {
        KeyImportPlan(sources: folders.map { folder in
            plan(folder: folder, found: scan(folder), defaultKind: defaultKind)
        })
    }

    /// Each immediate subfolder is resolved on its own, in the order the
    /// import creates their sites, then the loose certificates at the top.
    /// A certificate found twice — a flat copy of a cinema's certificate
    /// beside its folder, the same projector in two folders — is counted
    /// where the import will put it: in the first subfolder that holds it,
    /// and loose only when no subfolder does. What the sheet previews is
    /// then what the import does.
    static func scan(_ folder: URL) -> [Found] {
        let fm = FileManager.default
        var out: [Found] = []
        var seen = Set<String>()
        func take(_ url: URL, recursive: Bool, subfolder: String?) {
            let resolution = DCPKDMTargets.resolve(selection: [url], recursive: recursive)
            for target in resolution.targets {
                defer { try? fm.removeItem(at: target.certificate) }
                guard let info = CertificateInfo.read(target.certificate),
                      seen.insert(info.thumbprint).inserted else { continue }
                out.append(Found(subfolder: subfolder, certificate: info))
            }
        }
        let entries = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey],
                                                   options: [.skipsHiddenFiles])) ?? []
        let subfolders = entries
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        for sub in subfolders { take(sub, recursive: true, subfolder: sub.lastPathComponent) }
        take(folder, recursive: false, subfolder: nil)
        return out
    }

    // MARK: Proposing

    /// The proposal for one folder, from what was found in it. Pure, so the
    /// heuristics can be tested without a single certificate on disk.
    public static func plan(folder: URL, found: [Found],
                            defaultKind: KeySite.Kind = .cinema) -> KeyImportPlan.Source {
        let single = proposal(named: folder.lastPathComponent, folder: folder,
                              certificates: found.map(\.certificate), recursive: true,
                              defaultKind: defaultKind)

        var bySubfolder: [String: [CertificateInfo]] = [:]
        var loose: [CertificateInfo] = []
        for f in found {
            if let sub = f.subfolder { bySubfolder[sub, default: []].append(f.certificate) }
            else { loose.append(f.certificate) }
        }

        var perSubfolder: [KeyImportPlan.ProposedSite] = []
        let names = bySubfolder.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        // Half or more named like screens or equipment: a cinema's folder.
        let screenLike = names.filter(looksLikeScreen).count
        let readAsOneSite = screenLike * 2 >= names.count
        if names.count >= 2 {
            if !loose.isEmpty {
                perSubfolder.append(proposal(named: folder.lastPathComponent, folder: folder,
                                             certificates: loose, recursive: false,
                                             defaultKind: defaultKind))
            }
            for name in names {
                perSubfolder.append(proposal(named: name,
                                             folder: folder.appendingPathComponent(name, isDirectory: true),
                                             certificates: bySubfolder[name] ?? [], recursive: true,
                                             defaultKind: defaultKind))
            }
        }
        return KeyImportPlan.Source(folder: folder, single: single, perSubfolder: perSubfolder,
                                    grouping: perSubfolder.isEmpty || readAsOneSite ? .single : .perSubfolder)
    }

    static func proposal(named folderName: String, folder: URL, certificates: [CertificateInfo],
                         recursive: Bool, defaultKind: KeySite.Kind) -> KeyImportPlan.ProposedSite {
        let (name, date) = strippingDate(folderName)
        let verdict = CertificateClassifier.classify(certificates: certificates)
        return KeyImportPlan.ProposedSite(name: name, kind: verdict?.kind ?? defaultKind,
                                          verdict: verdict, notes: date.map(receivedNote) ?? "",
                                          deviceCount: certificates.count, folder: folder,
                                          recursive: recursive)
    }

    // MARK: Names

    /// A screen of one cinema, or one piece of its equipment, rather than a
    /// cinema of its own:
    ///
    /// - a numbered screen — "Salle 1", "Screen 3 — IMAX", "SC02", "Écran 4",
    ///   "Aud 12", "Saal 2", "Sala 5", "Zaal 1", "Kino 3" — or a bare number.
    ///   Between the word and the number may be a space, an underscore or a
    ///   dash, since each is how some booth names its folders;
    /// - a named screen — "Salle Bleue", "Screen Gold", "Grande Salle",
    ///   "Kleiner Saal";
    /// - a device or its make — "Projector", "Serveur", "IMB", "SMS",
    ///   "Barco", "Doremi IMS1000" — which is how a single-screen cinema
    ///   files the two certificates it has.
    ///
    /// It is a guess, used only to choose which reading the import sheet
    /// shows first.
    public static func looksLikeScreen(_ name: String) -> Bool {
        let stripped = strippingDate(name).name.trimmingCharacters(in: .whitespaces)
        func matches(_ pattern: String) -> Bool {
            stripped.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        let screenWord = "salle|screen|écran|ecran|saal|sala|zaal|auditorium"
        return matches(#"^(salle|screen|sc|écran|ecran|aud(itorium)?|saal|sala|zaal|kino)[\s_\-]*\d+"#)
            || matches(#"^\d+$"#)
            || matches("^(\(screenWord))[\\s_\\-]+\\p{L}")
            || matches("^\\p{L}+[\\s_\\-]+(\(screenWord))$")
            || matches("^(\(equipmentNames.joined(separator: "|")))($|[^\\p{L}])")
    }

    /// Folder names a cinema gives its equipment: the device in the
    /// languages the app speaks, the ST 430-2 roles a booth writes on its
    /// folders, and the playback makes `CertificateClassifier` knows.
    static let equipmentNames: [String] = [
        "projector", "projecteur", "projektor", "proyector", "projetor", "proiettore",
        "server", "serveur", "servidor", "imb", "ims", "sms", "tms", "media[\\s_\\-]?block",
        "barco", "doremi", "christie", "nec", "sony", "dolby", "gdc", "qube", "cinionic",
    ]

    /// The folder name without a leading yyyyMMdd date and its separator,
    /// and the date when it is a real one. A name that is nothing but a
    /// date is kept whole — an empty site name helps nobody.
    public static func strippingDate(_ name: String) -> (name: String, date: DateComponents?) {
        guard let match = name.range(of: #"^(19|20)\d{6}[_\- ]+"#, options: .regularExpression)
        else { return (name, nil) }
        let rest = String(name[match.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard !rest.isEmpty else { return (name, nil) }
        let digits = name.prefix(8)
        var components = DateComponents(calendar: Calendar(identifier: .gregorian),
                                        year: Int(digits.prefix(4)),
                                        month: Int(digits.dropFirst(4).prefix(2)),
                                        day: Int(digits.dropFirst(6).prefix(2)))
        components.timeZone = TimeZone(identifier: "UTC")
        return (rest, components.isValidDate ? components : nil)
    }

    /// "Certificates received 2026-04-29" — ISO, so it reads the same in
    /// every language the notes may be read in.
    static func receivedNote(_ date: DateComponents) -> String {
        let dateText = String(format: "%04d-%02d-%02d", date.year ?? 0, date.month ?? 0, date.day ?? 0)
        return String(localized: "Certificates received \(dateText)")
    }
}

// MARK: - Splitting a site imported in one piece

extension KeySite {
    /// One site `splitByFolder` would make.
    public struct SplitGroup: Equatable, Sendable {
        /// The folder the devices came from, before its date is stripped.
        public var name: String
        /// The devices, renamed to the path below that folder.
        public var devices: [KeyDevice]
    }

    /// What "Split by Folder" would make of this site.
    ///
    /// A device named "<cinema>/<screen>" came from a subfolder of a cinema
    /// folder, and goes with the others of the same cinema. A device named
    /// after the folder its certificate lay in, with no "/" — what a
    /// single-screen cinema's folder gives — is a cinema of its own, unless
    /// its name looks like a screen. It is told from a certificate chosen on
    /// its own, which is named after its file, by comparing the two. Such
    /// devices are split off when the site also holds "/" names, or when
    /// there are two of them: a distributor's folder of single-screen
    /// cinemas has not one "/" in it.
    ///
    /// The first components are read the way the import read the folder
    /// (`KeyImportPlanner.plan`): when half or more of them look like screens
    /// or equipment — "Salle 1/Projecteur", "Salle 1/Serveur", "Salle 2/…"
    /// from a cinema with a folder per device — the site is one cinema, and
    /// nothing is offered. A first component every device shares is a
    /// wrapper — the "CERTS" folder inside an unpacked attachment, the
    /// "Cinemas" folder of a distributor's delivery — and is looked through:
    /// the next component decides. A split that would only move every device
    /// into one new site is no split at all, and is not offered either.
    public func splitGroups() -> [SplitGroup] {
        Self.splitGroups(of: devices)
    }

    private static func splitGroups(of devices: [KeyDevice]) -> [SplitGroup] {
        // One folder around everything: look inside it.
        let heads = devices.map { device -> String? in
            device.name.firstIndex(of: "/").map { String(device.name[..<$0]) }
        }
        if let first = heads.first, let head = first, heads.allSatisfy({ $0 == head }) {
            let inner = devices.map { device -> KeyDevice in
                var d = device
                d.name = String(device.name.dropFirst(head.count + 1))
                return d
            }
            guard !inner.contains(where: { $0.name.isEmpty }) else { return [] }
            return splitGroups(of: inner)
        }

        // The first components of the "/" names, read as the import would.
        let distinctHeads = Set(heads.compactMap { $0 })
        if !distinctHeads.isEmpty {
            let screenLike = distinctHeads.filter(KeyImportPlanner.looksLikeScreen).count
            if screenLike * 2 >= distinctHeads.count { return [] }
        }

        func namedAfterItsFolder(_ device: KeyDevice) -> Bool {
            !device.name.contains("/")
                && device.name != (device.originalFilename as NSString).deletingPathExtension
                && !KeyImportPlanner.looksLikeScreen(device.name)
        }
        let loose = devices.filter(namedAfterItsFolder)
        let takeLoose = !distinctHeads.isEmpty || loose.count >= 2
        var groups: [SplitGroup] = []
        func add(_ device: KeyDevice, to head: String) {
            if let i = groups.firstIndex(where: { $0.name == head }) {
                groups[i].devices.append(device)
            } else {
                groups.append(SplitGroup(name: head, devices: [device]))
            }
        }
        for device in devices {
            if let slash = device.name.firstIndex(of: "/") {
                let head = String(device.name[..<slash])
                let rest = String(device.name[device.name.index(after: slash)...])
                var moved = device
                moved.name = rest.isEmpty ? head : rest
                add(moved, to: head)
            } else if takeLoose, namedAfterItsFolder(device) {
                add(device, to: device.name)
            }
        }
        if groups.count == 1, groups[0].devices.count == devices.count { return [] }
        return groups
    }
}
