import Foundation
import Combine
import CryptoKit
import AlphaSubCore
import AlphaSubDCPWrite

// MARK: - The address book on disk
//
//   <root>/Sites/, Folders/, DKDMs/, History/   one JSON file per record
//   <root>/Tombstones/                          what was deleted
//   <root>/Certificates/     one PEM per device, named by thumbprint
//   <root>/DKDMs/            the received DKDM files, as received
//
// The layout and its rules are in KeyLibraryFiles. The store is the one
// in-memory copy the views observe, and every change goes through it.
//
// Certificates are copied in rather than referenced: the folder a cinema's
// CERTS arrived in is an email attachment unpacked into Downloads, and an
// address book pointing at it is empty the day Downloads is tidied.

@MainActor
public final class KeyLibraryStore: ObservableObject {

    @Published public private(set) var library = KeyLibrary()
    public let root: URL
    /// What this station stamps on what it changes — so that, with the
    /// library shared between several machines, a sync can tell one
    /// station's versions from another's, and a conflict can say where each
    /// came from. Unique per installation, not just the Mac's name (see
    /// `KeyLibraryStation`).
    public let station: String
    /// The clock the stamps are read from. A test sets it; nothing else.
    public var now: () -> Date = { Date() }

    /// The machine-wide location, beside the content-key store.
    public static var defaultRoot: URL {
        AppPaths.applicationSupportDirectory
            .appendingPathComponent("KeyManagement", isDirectory: true)
    }

    public static let shared = KeyLibraryStore(root: defaultRoot)

    /// - Parameter station: nil, as everywhere but in tests, uses this
    ///   installation's identifier, made once and kept in `root`.
    public init(root: URL, station: String? = nil) {
        self.root = root
        self.station = station ?? KeyLibraryStation.identifier(for: root)
        reload()
    }

    /// The single file 1.3.1 and earlier kept everything in. Read once, by
    /// the migration, then renamed aside.
    var libraryURL: URL { root.appendingPathComponent(KeyLibraryFiles.v1FileName) }
    var certificatesDirectory: URL { root.appendingPathComponent(KeyLibraryFiles.certificatesDirectoryName, isDirectory: true) }
    var dkdmDirectory: URL { root.appendingPathComponent(KeyLibraryRecordType.dkdm.directoryName, isDirectory: true) }

    // A record's file names come from other stations and from backups; one
    // that is not a plain name in its folder is never joined to a path as
    // it is (see `KeyLibraryFiles.isSafeContentFileName`). Loading refuses
    // such a record already; this is the second line.
    public func certificateURL(for device: KeyDevice) -> URL {
        certificatesDirectory.appendingPathComponent(
            Self.containedName(device.certificateFile, in: KeyLibraryFiles.certificatesDirectoryName))
    }

    public func fileURL(for dkdm: ReceivedDKDM) -> URL {
        dkdmDirectory.appendingPathComponent(
            Self.containedName(dkdm.file, in: KeyLibraryRecordType.dkdm.directoryName))
    }

    /// The name itself when it is safe; otherwise one that names nothing.
    private nonisolated static func containedName(_ name: String, in directory: String) -> String {
        KeyLibraryFiles.isSafeContentFileName(name, in: directory) ? name : "invalid-file-name"
    }

    /// Counts the changes made through this store — not reloads. The shared
    /// library sync reads it before and after a pass: if it moved, an edit
    /// was made while the pass ran and is pushed by another one straight
    /// after, rather than waiting for the next timer.
    @Published public private(set) var revision = 0

    /// The files layer's generation for `root` when `library` was last
    /// brought up to date with the disk. Anything else that writes the
    /// folder — a sync pass, a restore — moves the generation on.
    private var loadedGeneration = 0

    // MARK: Persistence

    /// Reads the whole library from disk, migrating a 1.3.1 library first.
    /// Called on open and after a restore.
    public func reload() {
        let root = self.root, station = self.station, date = now()
        let (loaded, generation) = KeyLibraryFiles.withLock(root) { () -> (KeyLibrary, Int) in
            _ = try? KeyLibraryFiles.migrateIfNeeded(root: root, station: station, now: date)
            let generation = KeyLibraryFiles.generation(of: root)
            let library = KeyLibraryFiles.load(root: root, now: date)
            KeyLibraryFiles.removeUnusedFiles(root: root, library: library, now: date)
            return (library, generation)
        }
        loadedGeneration = generation
        if loaded != library { library = loaded }
    }

    /// Whether something other than this store wrote records since it last
    /// read them.
    public var isBehindDisk: Bool { KeyLibraryFiles.generation(of: root) != loadedGeneration }

    /// Brings the library up to what is on disk after another writer — a
    /// sync pass — changed it. Only the records it wrote are read again when
    /// the files layer knows which; a library of years of history is
    /// thousands of files, and reading them all on the main actor after
    /// every pass that pulled one KDM record would stall the window.
    public func catchUp() {
        guard isBehindDisk else { return }
        let root = self.root, current = library, since = loadedGeneration
        let result = KeyLibraryFiles.withLock(root) { () -> (KeyLibrary, Int)? in
            let generation = KeyLibraryFiles.generation(of: root)
            guard let refs = KeyLibraryFiles.changes(in: root, since: since) else { return nil }
            return (KeyLibraryFiles.reading(refs, into: current, root: root), generation)
        }
        guard let (caughtUp, generation) = result else { return reload() }
        loadedGeneration = generation
        if caughtUp != library { library = caughtUp }
    }

    /// Every change goes through here, and every record it changes is
    /// stamped with this station and the time — whichever method made the
    /// change, so no edit can reach the disk unstamped. Only the records that
    /// changed are written, and a tombstone for each one removed.
    ///
    /// The change is made on the library as it is on disk. A sync pass that
    /// pulled a newer version of a record moments ago has already written it
    /// to disk, but the store may not have caught up yet: an edit made on the
    /// copy in memory would stamp the OLD version as new and write it over
    /// the one just pulled — another station's new screen gone, everywhere,
    /// with nothing to show it ever existed. So, under the lock, if anything
    /// else wrote the folder since the store last read it, what it wrote is
    /// read first and `change` runs on that. `change` must therefore act by
    /// id on the library it is given, never write back a copy taken earlier.
    ///
    /// A write that fails partway — a full disk — has still changed some
    /// records on disk. The store does not pretend otherwise: the records
    /// written are noted like any other writer's, and the library is read
    /// back from disk before the error is passed on, so what the operator
    /// sees is what the next sync pass will carry to every station.
    private func mutate(_ change: (inout KeyLibrary) throws -> Void) throws {
        let root = self.root, station = self.station, date = now()
        let since = loadedGeneration
        var base = library
        var failure: Error?, wroteSome = false
        let (updated, generation) = try KeyLibraryFiles.withLock(root) { () throws -> (KeyLibrary, Int) in
            if KeyLibraryFiles.generation(of: root) != since {
                base = KeyLibraryFiles.changes(in: root, since: since)
                    .map { KeyLibraryFiles.reading($0, into: base, root: root) }
                    ?? KeyLibraryFiles.load(root: root, now: date)
            }
            var copy = base
            try change(&copy)
            copy.stampChanges(since: base, at: date, by: station)
            var written = Set<KeyLibraryRecordRef>()
            do {
                try KeyLibraryFiles.writeChanges(from: base, to: copy, root: root, at: date, by: station,
                                                 written: &written)
            } catch {
                failure = error
                wroteSome = !written.isEmpty
                if wroteSome { KeyLibraryFiles.noteChanges(in: root, written) }
                return (base, KeyLibraryFiles.generation(of: root))
            }
            // Noted like any other writer's, so a second store on the same
            // folder — a test's, a preview's — is never left behind either.
            let generation = written.isEmpty ? KeyLibraryFiles.generation(of: root)
                                             : KeyLibraryFiles.noteChanges(in: root, written)
            return (copy, generation)
        }
        if let failure {
            reload()
            // What did reach the disk is a change like any other, for the
            // sync to carry across.
            if wroteSome { revision += 1 }
            throw failure
        }
        loadedGeneration = generation
        library = updated
        revision += 1
    }

    static let encoder: JSONEncoder = KeyLibraryFiles.makeEncoder()

    static let decoder: JSONDecoder = KeyLibraryFiles.makeDecoder()

    /// Removes the certificate and DKDM files nothing refers to and that are
    /// past the grace period (see `KeyLibraryFiles.unusedFileGracePeriod`).
    /// Runs on every reload; callable on its own.
    @discardableResult
    public func removeUnusedFiles() -> [String] {
        let root = self.root, library = self.library, date = now()
        return KeyLibraryFiles.withLock(root) {
            KeyLibraryFiles.removeUnusedFiles(root: root, library: library, now: date)
        }
    }

    // MARK: Sites

    public func upsert(_ site: KeySite) throws {
        try mutate { lib in
            if let i = lib.sites.firstIndex(where: { $0.id == site.id }) {
                lib.sites[i] = site
            } else {
                lib.sites.append(site)
            }
        }
    }

    /// Changes some fields of a site, on the site as it is now. What the
    /// site editor calls on every keystroke: it says which fields the
    /// operator touched, and every other field — the screens above all —
    /// keeps whatever the store holds, including what a sync pass just
    /// brought in from another station.
    public func updateSite(id: UUID, _ change: (inout KeySite) -> Void) throws {
        try mutate { lib in
            guard let i = lib.sites.firstIndex(where: { $0.id == id }) else { return }
            change(&lib.sites[i])
        }
    }

    /// Removes a site and the certificate files only it used. History keeps
    /// its own copy of the names, so what was sent stays on record.
    public func removeSite(id: UUID) throws {
        guard let site = library.site(id: id) else { return }
        try mutate { $0.sites.removeAll { $0.id == id } }
        for device in site.devices { removeCertificateFileIfUnused(device.certificateFile) }
    }

    public func removeDevice(id: UUID, from siteID: UUID) throws {
        guard let device = library.site(id: siteID)?.devices.first(where: { $0.id == id }) else { return }
        try mutate { lib in
            guard let i = lib.sites.firstIndex(where: { $0.id == siteID }) else { return }
            lib.sites[i].devices.removeAll { $0.id == id }
        }
        removeCertificateFileIfUnused(device.certificateFile)
    }

    public func renameDevice(id: UUID, in siteID: UUID, to name: String) throws {
        try mutate { lib in
            guard let s = lib.sites.firstIndex(where: { $0.id == siteID }),
                  let d = lib.sites[s].devices.firstIndex(where: { $0.id == id }) else { return }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { lib.sites[s].devices[d].name = trimmed }
        }
    }

    /// A certificate nothing uses any more goes only once it is old enough:
    /// with a shared library, a record on its way from another station may
    /// still name it. A fresh one is left to `removeUnusedFiles` later.
    private func removeCertificateFileIfUnused(_ file: String) {
        let stillUsed = library.sites.contains { $0.devices.contains { $0.certificateFile == file } }
        if !stillUsed {
            KeyLibraryFiles.removeIfOld(file, in: KeyLibraryFiles.certificatesDirectoryName, root: root, now: now())
        }
    }

    // MARK: Folders

    public enum FolderError: Error, Equatable, LocalizedError {
        case folderNotFound
        case siteNotFound
        /// A folder cannot be moved into itself or anything inside it.
        case wouldContainItself

        public var errorDescription: String? {
            switch self {
            case .folderNotFound: return String(localized: "That folder is no longer in the address book.")
            case .siteNotFound: return String(localized: "That site is no longer in the address book.")
            case .wouldContainItself: return String(localized: "A folder can't be moved into itself or into one of its own folders.")
            }
        }
    }

    /// A new folder. Inside a parent it takes the parent's category, whatever
    /// `kind` says — a folder is always in the same category as its parent.
    @discardableResult
    public func createFolder(name: String, kind: KeySite.Kind, parentID: UUID? = nil) throws -> KeyFolder {
        var folderKind = kind
        if let parentID {
            guard let parent = library.folder(id: parentID) else { throw FolderError.folderNotFound }
            folderKind = parent.kind
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let folder = KeyFolder(kind: folderKind,
                               name: trimmed.isEmpty ? String(localized: "New Folder") : trimmed,
                               parentID: parentID)
        try mutate { $0.folders.append(folder) }
        return library.folder(id: folder.id) ?? folder
    }

    public func renameFolder(id: UUID, to name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard library.folder(id: id) != nil else { throw FolderError.folderNotFound }
        guard !trimmed.isEmpty else { return }
        try mutate { lib in
            guard let i = lib.folders.firstIndex(where: { $0.id == id }) else { return }
            lib.folders[i].name = trimmed
        }
    }

    /// Moves a folder under another one, or to the root of `kind` when
    /// `parent` is nil. Into the other category, it takes everything it holds
    /// along — subfolders and sites change category with it, since a cinema
    /// filed in a lab's folder would be a contradiction.
    public func moveFolder(id: UUID, toParent parent: UUID?, kind: KeySite.Kind) throws {
        guard library.folder(id: id) != nil else { throw FolderError.folderNotFound }
        var newKind = kind
        if let parent {
            guard let p = library.folder(id: parent) else { throw FolderError.folderNotFound }
            if parent == id || library.descendantFolderIDs(of: id).contains(parent) {
                throw FolderError.wouldContainItself
            }
            newKind = p.kind
        }
        // Who is inside is decided before anything moves: whether a site is
        // in a folder depends on the two having the same category.
        let subtree = library.descendantFolderIDs(of: id).union([id])
        let sitesInside = library.siteIDs(inFolderTree: id)
        let oldParent = library.folder(id: id).flatMap { library.effectiveParentID(of: $0) }
        try mutate { lib in
            // Two stations each moving one folder into the other leave both
            // pointing at each other; the tree shows them at the root, so the
            // check above lets this move through. Following the RECORDED
            // parents from the destination finds such a loop, and the link
            // that closes it is cut, to where the moving folder was: the move
            // then gives the tree the operator asked for, and no loop is ever
            // written back.
            if let parent {
                var seen = Set<UUID>()
                var cursor: UUID? = parent
                while let c = cursor, seen.insert(c).inserted,
                      let i = lib.folders.firstIndex(where: { $0.id == c }) {
                    if lib.folders[i].parentID == id {
                        let keep = oldParent.flatMap { p in lib.folders.first { $0.id == p } }
                        lib.folders[i].parentID = keep?.kind == lib.folders[i].kind ? keep?.id : nil
                        break
                    }
                    cursor = lib.folders[i].parentID
                }
            }
            for i in lib.folders.indices where subtree.contains(lib.folders[i].id) {
                lib.folders[i].kind = newKind
                if lib.folders[i].id == id { lib.folders[i].parentID = parent }
            }
            for i in lib.sites.indices where sitesInside.contains(lib.sites[i].id) {
                lib.sites[i].kind = newKind
            }
        }
    }

    /// Removes a folder, never what is in it: its folders and sites move up
    /// to where the folder was. Removing a site is a separate, deliberate act.
    public func deleteFolder(id: UUID) throws {
        try deleteFolders([id])
    }

    /// Removes several folders at once. What each holds moves up to the
    /// nearest folder above it that stays — so deleting a folder and one
    /// inside it empties both into the outer one's parent.
    public func deleteFolders(_ ids: Set<UUID>) throws {
        let doomed = ids.filter { library.folder(id: $0) != nil }
        guard !doomed.isEmpty else { return }
        var destination: [UUID: UUID?] = [:]
        for id in doomed {
            var cursor = library.folder(id: id).flatMap { library.effectiveParentID(of: $0) }
            var seen = Set<UUID>()
            while let c = cursor, doomed.contains(c), seen.insert(c).inserted {
                cursor = library.folder(id: c).flatMap { library.effectiveParentID(of: $0) }
            }
            destination[id] = cursor
        }
        let kinds = Dictionary(uniqueKeysWithValues: doomed.compactMap { id in library.folder(id: id).map { (id, $0.kind) } })
        try mutate { lib in
            for i in lib.folders.indices {
                guard let p = lib.folders[i].parentID, doomed.contains(p) else { continue }
                lib.folders[i].parentID = lib.folders[i].kind == kinds[p] ? destination[p] ?? nil : nil
            }
            for i in lib.sites.indices {
                guard let f = lib.sites[i].folderID, doomed.contains(f) else { continue }
                lib.sites[i].folderID = lib.sites[i].kind == kinds[f] ? destination[f] ?? nil : nil
            }
            lib.folders.removeAll { doomed.contains($0.id) }
        }
    }

    /// Files sites in a folder, or at the root of `kind` when `folder` is nil.
    /// A folder decides the category; `kind` only says which root.
    public func moveSites(_ ids: Set<UUID>, toFolder folder: UUID?, kind: KeySite.Kind) throws {
        var newKind = kind
        if let folder {
            guard let f = library.folder(id: folder) else { throw FolderError.folderNotFound }
            newKind = f.kind
        }
        try mutate { lib in
            for i in lib.sites.indices where ids.contains(lib.sites[i].id) {
                lib.sites[i].folderID = folder
                lib.sites[i].kind = newKind
            }
        }
    }

    // MARK: Regrouping devices

    /// Moves screens from one site to another — two folders the cinema sent
    /// separately are one cinema, or one import held two. The certificate
    /// files stay where they are; only the record of which site owns them
    /// changes.
    public func moveDevices(_ ids: Set<UUID>, from siteID: UUID, to destinationID: UUID) throws {
        guard siteID != destinationID else { return }
        guard library.site(id: siteID) != nil, library.site(id: destinationID) != nil else {
            throw FolderError.siteNotFound
        }
        try mutate { lib in
            guard let s = lib.sites.firstIndex(where: { $0.id == siteID }),
                  let d = lib.sites.firstIndex(where: { $0.id == destinationID }) else { return }
            let moving = lib.sites[s].devices.filter { ids.contains($0.id) }
            lib.sites[s].devices.removeAll { ids.contains($0.id) }
            lib.sites[d].devices += moving
        }
    }

    /// A new site from some of a site's devices, filed beside it: same
    /// category, same folder.
    @discardableResult
    public func newSite(fromDevices ids: Set<UUID>, in siteID: UUID, name: String) throws -> KeySite {
        guard let source = library.site(id: siteID) else { throw FolderError.siteNotFound }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let site = KeySite(kind: source.kind, name: trimmed.isEmpty ? source.name : trimmed,
                           folderID: source.folderID)
        try mutate { lib in
            guard let s = lib.sites.firstIndex(where: { $0.id == siteID }) else { return }
            var created = site
            created.devices = lib.sites[s].devices.filter { ids.contains($0.id) }
            lib.sites[s].devices.removeAll { ids.contains($0.id) }
            lib.sites.append(created)
        }
        return library.site(id: site.id) ?? site
    }

    /// Undoes a distributor's folder imported as one site: every device named
    /// "<cinema>/<screen>" goes to a new site per cinema, named after the
    /// first path component (date-stripped, as an import would) and filed by
    /// the classifier. A single-screen cinema's certificate sat straight in
    /// its cinema folder, so its device is named after that folder with no
    /// "/" at all; it goes to a site of its own too (see `KeySite.splitGroups`).
    /// Other devices stay where they are, and a site left with nothing is
    /// removed. The history is not touched — it records names as they were
    /// when the keys were issued.
    ///
    /// Each new site keeps what the operator had already set on the one it
    /// came from — language, country, city, booking address — since those
    /// were set for the whole delivery; and when the source goes, its notes
    /// go along rather than into a tombstone.
    @discardableResult
    public func splitByFolder(siteID: UUID) throws -> [KeySite] {
        guard let source = library.site(id: siteID) else { throw FolderError.siteNotFound }
        let groups = source.splitGroups()
        guard !groups.isEmpty else { return [] }

        let movedIDs = Set(groups.flatMap { $0.devices.map(\.id) })
        let sourceEmpties = source.devices.allSatisfy { movedIDs.contains($0.id) }
        let sourceFolder = library.effectiveFolderID(of: source)
        let created: [KeySite] = groups.map { group in
            let (name, date) = KeyImportPlanner.strippingDate(group.name)
            let kind = CertificateClassifier.classify(devices: group.devices)?.kind ?? source.kind
            let notes = [date.map(KeyImportPlanner.receivedNote) ?? "", sourceEmpties ? source.notes : ""]
                .filter { !$0.isEmpty }.joined(separator: "\n")
            return KeySite(kind: kind, name: name,
                           city: source.city, country: source.country, email: source.email,
                           languageCode: source.languageCode, notes: notes,
                           devices: group.devices,
                           folderID: kind == source.kind ? sourceFolder : nil)
        }
        try mutate { lib in
            guard let s = lib.sites.firstIndex(where: { $0.id == siteID }) else { return }
            lib.sites[s].devices.removeAll { movedIDs.contains($0.id) }
            if lib.sites[s].devices.isEmpty { lib.sites.remove(at: s) }
            lib.sites += created
        }
        return created.compactMap { library.site(id: $0.id) }
    }

    /// The "Classify Automatically" command: each site whose certificates say
    /// it is in the wrong category moves to the root of the right one. Sites
    /// the classifier agrees with, or has nothing to say about, stay exactly
    /// where they are filed. Returns how many moved.
    @discardableResult
    public func classifyAutomatically(_ ids: Set<UUID>) throws -> Int {
        var moves: [UUID: KeySite.Kind] = [:]
        for site in library.sites where ids.contains(site.id) {
            if let verdict = CertificateClassifier.classify(devices: site.devices),
               verdict.kind != site.kind {
                moves[site.id] = verdict.kind
            }
        }
        guard !moves.isEmpty else { return 0 }
        try mutate { lib in
            for i in lib.sites.indices {
                guard let kind = moves[lib.sites[i].id] else { continue }
                lib.sites[i].kind = kind
                lib.sites[i].folderID = nil
            }
        }
        return moves.count
    }

    // MARK: Importing certificates

    public struct ImportReport: Equatable, Sendable {
        public var added: [String] = []
        /// (file, reason) — every omission named, as the generator's log does.
        public var skipped: [(file: String, reason: String)] = []

        public init() {}

        public static func == (a: ImportReport, b: ImportReport) -> Bool {
            a.added == b.added && a.skipped.map(\.file) == b.skipped.map(\.file)
                && a.skipped.map(\.reason) == b.skipped.map(\.reason)
        }
    }

    /// A cinema's CERTS folder as a new site: one device per certificate,
    /// named after the subfolder it was found in.
    ///
    /// Without a `kind`, the certificates decide: a folder holding a lab's
    /// mastering station lands under Labs and distributors, anything else
    /// under Cinemas. A kind given by the caller is never second-guessed.
    @discardableResult
    public func importSite(fromFolder folder: URL, kind: KeySite.Kind? = nil) throws
    -> (site: KeySite, report: ImportReport) {
        var site = KeySite(kind: kind ?? .cinema, name: folder.lastPathComponent)
        try upsert(site)
        let report = try addCertificates([folder], to: site.id)
        if kind == nil, let added = library.site(id: site.id),
           let verdict = CertificateClassifier.classify(devices: added.devices),
           verdict.kind != added.kind {
            try moveSites([site.id], toFolder: nil, kind: verdict.kind)
        }
        site = library.site(id: site.id) ?? site
        return (site, report)
    }

    /// Adds every projector certificate found in `urls` (files or folders,
    /// searched recursively) to a site.
    ///
    /// The resolution is the generator's own (`DCPKDMTargets.resolve`): a
    /// chain file yields its leaf, a CA found in a folder is not a projector,
    /// and two files holding one certificate are one device. On top of that,
    /// a certificate already somewhere in the address book is not added again
    /// — it says where it already is instead.
    ///
    /// `recursive: false` takes only what lies directly in a chosen folder —
    /// the loose certificates at the top of a folder whose subfolders are
    /// imported as sites of their own.
    @discardableResult
    public func addCertificates(_ urls: [URL], to siteID: UUID, recursive: Bool = true) throws -> ImportReport {
        guard library.site(id: siteID) != nil else { return ImportReport() }
        let read = try Self.readCertificates(urls, recursive: recursive, into: certificatesDirectory)
        var working = library
        let (devices, report) = Self.admit(read, into: &working, siteID: siteID)
        if !devices.isEmpty {
            try mutate { lib in
                guard let i = lib.sites.firstIndex(where: { $0.id == siteID }) else { return }
                lib.sites[i].devices += devices
            }
        }
        return report
    }

    /// Certificates read from disk and their PEMs written into the library,
    /// before anything is decided about them.
    public struct ReadCertificates: Sendable {
        public var devices: [KeyDevice] = []
        /// Files that are not recipient certificates, or could not be read.
        public var skipped: [(file: String, reason: String)] = []
    }

    /// The slow, file-bound half of an import: resolution (`DCPKDMTargets`),
    /// a parse per certificate, and its PEM written under its thumbprint.
    /// Nothing here touches the library, so it runs off the main actor —
    /// a distributor's folder on a server share can take minutes. A PEM
    /// written for a certificate that turns out to be in the address book
    /// already is the file that certificate already has, or one nobody
    /// refers to, which `removeUnusedFiles` clears in time.
    public nonisolated static func readCertificates(_ urls: [URL], recursive: Bool,
                                                    into certificatesDirectory: URL) throws -> ReadCertificates {
        var out = ReadCertificates()
        let resolution = DCPKDMTargets.resolve(selection: urls, recursive: recursive)
        for skip in resolution.skipped {
            out.skipped.append((skip.file.lastPathComponent, skip.reason))
        }
        try FileManager.default.createDirectory(at: certificatesDirectory, withIntermediateDirectories: true)
        for target in resolution.targets {
            defer { try? FileManager.default.removeItem(at: target.certificate) }
            guard let data = try? Data(contentsOf: target.certificate),
                  let cert = CertificateInfo.certificates(in: data).first else {
                out.skipped.append((target.sourceFile.lastPathComponent,
                                    String(localized: "unreadable certificate")))
                continue
            }
            let info = CertificateInfo.inspect(cert)
            if out.devices.contains(where: { $0.certificate.thumbprint == info.thumbprint }) { continue }
            let file = certificateFilename(for: info)
            try Data(CertificateInfo.pem(cert).utf8)
                .write(to: certificatesDirectory.appendingPathComponent(file), options: .atomic)
            out.devices.append(KeyDevice(name: deviceName(for: target, selection: urls), certificateFile: file,
                                         originalFilename: target.sourceFile.lastPathComponent,
                                         certificate: info))
        }
        return out
    }

    /// The fast half: which of the certificates read are new to `library`.
    /// A certificate already somewhere in it says where instead. The new
    /// devices are added to the site in `library` too, so that a second site
    /// of the same import sees them.
    static func admit(_ read: ReadCertificates, into library: inout KeyLibrary,
                      siteID: UUID) -> (devices: [KeyDevice], report: ImportReport) {
        var report = ImportReport()
        report.skipped = read.skipped
        var devices: [KeyDevice] = []
        for device in read.devices {
            if let existing = library.device(withThumbprint: device.certificate.thumbprint) {
                report.skipped.append((device.originalFilename,
                                       String(localized: "already in the address book as \(existing.site.name) — \(existing.device.name)")))
                continue
            }
            devices.append(device)
            report.added.append(device.name)
            if let i = library.sites.firstIndex(where: { $0.id == siteID }) {
                library.sites[i].devices.append(device)
            }
        }
        return (devices, report)
    }

    /// A projector swapped out: same screen, new certificate. The device keeps
    /// its name and place; the history keeps the old thumbprint.
    public func replaceCertificate(of deviceID: UUID, in siteID: UUID, with url: URL) throws -> CertificateInfo {
        let resolution = DCPKDMTargets.resolve(selection: [url], recursive: true)
        guard let target = resolution.targets.first else {
            throw DCPRecipientCertificate.CertError.noCertificateFound
        }
        defer { try? FileManager.default.removeItem(at: target.certificate) }
        guard let data = try? Data(contentsOf: target.certificate),
              let cert = CertificateInfo.certificates(in: data).first else {
            throw DCPRecipientCertificate.CertError.unreadable
        }
        let info = CertificateInfo.inspect(cert)
        let file = Self.certificateFilename(for: info)
        try FileManager.default.createDirectory(at: certificatesDirectory,
                                                withIntermediateDirectories: true)
        try Data(CertificateInfo.pem(cert).utf8)
            .write(to: certificatesDirectory.appendingPathComponent(file), options: .atomic)
        var oldFile: String?
        try mutate { lib in
            guard let s = lib.sites.firstIndex(where: { $0.id == siteID }),
                  let d = lib.sites[s].devices.firstIndex(where: { $0.id == deviceID }) else { return }
            oldFile = lib.sites[s].devices[d].certificateFile
            lib.sites[s].devices[d].certificate = info
            lib.sites[s].devices[d].certificateFile = file
            lib.sites[s].devices[d].originalFilename = target.sourceFile.lastPathComponent
        }
        if let oldFile, oldFile != file { removeCertificateFileIfUnused(oldFile) }
        return info
    }

    /// What importing a plan did.
    public struct PlanImportReport: Equatable, Sendable {
        /// The sites created, as stored — each with at least one device.
        public var sites: [KeySite] = []
        /// Every certificate added and every file skipped, across all sites.
        public var report = ImportReport()
        /// Proposed sites that ended up with nothing new — every certificate
        /// already in the address book — and so were not kept.
        public var notCreated: [String] = []
    }

    /// An import plan with every certificate already read: what the import
    /// sheet hands back to the main actor.
    public struct PreparedImport: Sendable {
        public var plan: KeyImportPlan
        /// Per proposed site, in the order they are created.
        public var sites: [(proposed: KeyImportPlan.ProposedSite, certificates: ReadCertificates)]
    }

    /// Reads every certificate a plan names, off the main actor (see
    /// `readCertificates`). The per-subfolder sites come first and the loose
    /// certificates at the top of a split folder last: the preview counted a
    /// certificate found both loose and in a cinema's subfolder as that
    /// cinema's, and the import must give it to the same site.
    public nonisolated static func prepare(_ plan: KeyImportPlan, root: URL) throws -> PreparedImport {
        let certificates = root.appendingPathComponent(KeyLibraryFiles.certificatesDirectoryName, isDirectory: true)
        let included = plan.sites.filter(\.isIncluded)
        let ordered = included.filter(\.recursive) + included.filter { !$0.recursive }
        var sites: [(proposed: KeyImportPlan.ProposedSite, certificates: ReadCertificates)] = []
        for proposed in ordered {
            sites.append((proposed, try readCertificates([proposed.folder], recursive: proposed.recursive,
                                                         into: certificates)))
        }
        return PreparedImport(plan: plan, sites: sites)
    }

    /// Creates the sites an import sheet settled on, in one change. A
    /// projector already in the address book — or in a site created earlier
    /// in the same import — is skipped and said to be, exactly as in a plain
    /// import, and a proposed site left with nothing new is not created.
    @discardableResult
    public func importPrepared(_ prepared: PreparedImport) throws -> PlanImportReport {
        var out = PlanImportReport()
        let destination = prepared.plan.destinationFolderID.flatMap { library.folder(id: $0) }
        // Reported in the order the sheet listed them, whatever order they
        // were made in.
        let listed = Dictionary(prepared.plan.sites.enumerated().map { ($1.id, $0) },
                                uniquingKeysWith: { first, _ in first })
        var working = library
        var created: [(position: Int, site: KeySite)] = []
        var notCreated: [(position: Int, name: String)] = []
        for (proposed, certificates) in prepared.sites {
            let position = listed[proposed.id] ?? Int.max
            let trimmed = proposed.name.trimmingCharacters(in: .whitespacesAndNewlines)
            var site = KeySite(kind: proposed.kind,
                               name: trimmed.isEmpty ? proposed.folder.lastPathComponent : trimmed,
                               notes: proposed.notes,
                               folderID: destination?.kind == proposed.kind ? destination?.id : nil)
            working.sites.append(site)
            let (devices, report) = Self.admit(certificates, into: &working, siteID: site.id)
            out.report.added += report.added
            out.report.skipped += report.skipped
            if devices.isEmpty {
                working.sites.removeAll { $0.id == site.id }
                notCreated.append((position, site.name))
            } else {
                site.devices = devices
                created.append((position, site))
            }
        }
        if !created.isEmpty {
            let sites = created.map(\.site)
            try mutate { $0.sites += sites }
        }
        out.sites = created.sorted { $0.position < $1.position }.compactMap { library.site(id: $0.site.id) }
        out.notCreated = notCreated.sorted { $0.position < $1.position }.map(\.name)
        return out
    }

    /// `prepare` and `importPrepared` in one go, for a caller that does not
    /// mind waiting on the files.
    @discardableResult
    public func importPlan(_ plan: KeyImportPlan) throws -> PlanImportReport {
        try importPrepared(try Self.prepare(plan, root: root))
    }

    /// Filesystem-safe, unique per certificate: the thumbprint, hex-encoded.
    nonisolated static func certificateFilename(for info: CertificateInfo) -> String {
        let bytes = Data(base64Encoded: info.thumbprint) ?? Data(info.thumbprint.utf8)
        return bytes.map { String(format: "%02x", $0) }.joined() + ".pem"
    }

    /// The device's name: the path from the chosen folder down to the folder
    /// the certificate sat in — "Salle 1" for CERTS/Salle 1/cert.pem — or the
    /// file name without extension when it was chosen on its own.
    nonisolated static func deviceName(for target: DCPKDMTargets.Target, selection: [URL]) -> String {
        let stem = target.sourceFile.deletingPathExtension().lastPathComponent
        guard let folder = target.sourceFolder?.standardizedFileURL else { return stem }
        for chosen in selection.map(\.standardizedFileURL) {
            let base = chosen.path.hasSuffix("/") ? chosen.path : chosen.path + "/"
            if folder.path.hasPrefix(base) {
                return String(folder.path.dropFirst(base.count))
            }
        }
        return stem
    }

    // MARK: Received DKDMs

    /// What a DKDM said about itself — produced by the app's KDM parser, which
    /// needs this installation's signer to read it.
    public struct DKDMSummary: Sendable {
        public var contentTitle: String
        public var cplID: UUID
        public var notBefore: Date
        public var notAfter: Date
        public var keyCount: Int
        public var recipientSubject: String

        public init(contentTitle: String, cplID: UUID, notBefore: Date, notAfter: Date,
                    keyCount: Int, recipientSubject: String) {
            self.contentTitle = contentTitle
            self.cplID = cplID
            self.notBefore = notBefore
            self.notAfter = notAfter
            self.keyCount = keyCount
            self.recipientSubject = recipientSubject
        }
    }

    /// Keeps a received DKDM. `parse` must throw for a file that is not a KDM
    /// addressed to us — the store does not second-guess it. Returns the
    /// record, and whether it was already there.
    @discardableResult
    public func addReceivedDKDM(at url: URL,
                                parse: (URL) throws -> DKDMSummary) throws -> (dkdm: ReceivedDKDM, isNew: Bool) {
        let data = try Data(contentsOf: url)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if let existing = library.receivedDKDMs.first(where: { $0.contentHash == hash }) {
            return (existing, false)
        }
        let summary = try parse(url)
        try FileManager.default.createDirectory(at: dkdmDirectory, withIntermediateDirectories: true)
        let file = "\(hash.prefix(16)).xml"
        try data.write(to: dkdmDirectory.appendingPathComponent(file), options: .atomic)
        let record = ReceivedDKDM(file: file, originalFilename: url.lastPathComponent,
                                  contentTitle: summary.contentTitle, cplID: summary.cplID,
                                  notBefore: summary.notBefore, notAfter: summary.notAfter,
                                  keyCount: summary.keyCount,
                                  recipientSubject: summary.recipientSubject,
                                  contentHash: hash, receivedBy: station)
        try mutate { $0.receivedDKDMs.append(record) }
        return (record, true)
    }

    public func removeReceivedDKDM(id: UUID) throws {
        guard let record = library.receivedDKDMs.first(where: { $0.id == id }) else { return }
        try mutate { $0.receivedDKDMs.removeAll { $0.id == id } }
        // Same rule as a certificate: the file stays until it is old enough
        // that no record still on its way can name it.
        if !library.receivedDKDMs.contains(where: { $0.file == record.file }) {
            KeyLibraryFiles.removeIfOld(record.file, in: KeyLibraryRecordType.dkdm.directoryName, root: root, now: now())
        }
    }

    // MARK: History

    public func record(_ records: [IssuedKeyRecord]) throws {
        guard !records.isEmpty else { return }
        try mutate { $0.history.append(contentsOf: records) }
    }

    public func markEmailed(_ ids: Set<UUID>, at date: Date = Date()) throws {
        guard !ids.isEmpty else { return }
        try mutate { lib in
            for i in lib.history.indices where ids.contains(lib.history[i].id) {
                lib.history[i].emailed = date
            }
        }
    }

    public func removeHistory(_ ids: Set<UUID>) throws {
        try mutate { $0.history.removeAll { ids.contains($0.id) } }
    }

    // MARK: Issuing from the address book

    /// The generator target for an address-book device.
    ///
    /// `DCPKDMTargets.outputURL` names the output from the target's source
    /// folder and file, as the cinema named them. An address-book device has
    /// no such folder any more, so the target is given a NOTIONAL one, named
    /// "<site> — <device>", and the cinema's original file name inside it. Only
    /// the last path components are ever read; nothing is created there.
    public func target(for device: KeyDevice, in site: KeySite) -> DCPKDMTargets.Target {
        let folder = root.appendingPathComponent("Recipients", isDirectory: true)
            .appendingPathComponent(DCPKDMTargets.sanitisedName("\(site.name) — \(device.name)"),
                                    isDirectory: true)
        return DCPKDMTargets.Target(
            sourceFile: folder.appendingPathComponent(device.originalFilename),
            certificate: certificateURL(for: device),
            sourceFolder: folder)
    }
}

extension DCPKDMTargets {
    /// A path component from free text: no separators, no leading dot.
    /// Mirrors the generator's own rule for the names it writes.
    public static func sanitisedName(_ text: String) -> String {
        var out = text.replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while out.hasPrefix(".") { out.removeFirst() }
        return out.isEmpty ? "Recipient" : out
    }
}
